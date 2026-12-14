"""Production-oriented Telegram bot service for vpngw.

The bot validates user/chat access and delegates only a fixed set of operations to
SafeAdapter, which in turn invokes a small, approved bash adapter. Secrets are
read from the environment, never printed, and never embedded in argv.
"""

from __future__ import annotations

import asyncio
import logging
import sqlite3

import httpx
from telegram.request import HTTPXRequest

from telegram import BotCommand, BotCommandScopeChat, InlineKeyboardButton, InlineKeyboardMarkup, Update
from telegram.error import TelegramError
from telegram.ext import ApplicationBuilder, CallbackQueryHandler, CommandHandler, ContextTypes

from .adapter import AdapterError, SafeAdapter, FAILOVER_STATUS
from .bot import BotPolicy
from .config import BotConfig
from .queue import JobQueue
from .state import BotState

LOGGER = logging.getLogger(__name__)


class TelegramTransport(httpx.AsyncBaseTransport):
    """Select the gateway route for each new Bot API request."""

    def __init__(self):
        self.direct = httpx.AsyncHTTPTransport(local_address="0.0.0.0")
        self.mihomo = httpx.AsyncHTTPTransport(proxy="http://127.0.0.1:7897")

    async def handle_async_request(self, request):
        try:
            state = FAILOVER_STATUS.read_text().partition("|")[0].strip()
        except OSError:
            state = ""
        transport = self.mihomo if state in {"Mihomo", "blocked", "AdGuard (checking)"} else self.direct
        return await transport.handle_async_request(request)

    async def aclose(self):
        await self.direct.aclose()
        await self.mihomo.aclose()


def telegram_request():
    return HTTPXRequest(httpx_kwargs={"transport": TelegramTransport(), "trust_env": False})


class VpnBotService:
    """Thin wrapper around the bot handlers and adapter."""

    def __init__(self, config: BotConfig):
        self.config = config
        self.policy = BotPolicy(set(config.allowed_chat_ids))
        self.admin_chat_ids = set(config.admin_chat_ids)
        self.adapter = SafeAdapter(
            config_path=config.config_path,
            functions_path=config.functions_path,
        )
        self.state = BotState(config.state_db)
        self.queue = JobQueue(config.queue_db)

    def build_application(self):
        app = (ApplicationBuilder().token(self.config.token)
               .request(telegram_request())
               .get_updates_request(telegram_request())
               .post_init(self._set_commands)
               .build())
        app.add_handler(CommandHandler("start", self._start))
        app.add_handler(CommandHandler("menu", self._start))
        app.add_handler(CommandHandler("status", self._status))
        app.add_handler(CommandHandler("proxy", self._force_proxy))
        app.add_handler(CommandHandler("auto", self._auto_route))
        app.add_handler(CommandHandler("speed", self._speed_menu))
        app.add_handler(CommandHandler("speedadd", self._speed_add))
        app.add_handler(CallbackQueryHandler(self._callback))
        return app

    async def _set_commands(self, app) -> None:
        commands = [
            BotCommand("start", "Открыть меню VPN"),
            BotCommand("status", "Проверить VPN и скорость"),
            BotCommand("speed", "Выбрать сервис замера скорости"),
            BotCommand("speedadd", "Добавить сервис замера (администратор)"),
        ]
        routing_commands = [
            BotCommand("proxy", "Принудительно включить Mihomo"),
            BotCommand("auto", "Вернуть AdGuard с резервом Mihomo"),
        ]
        await self._publish_commands(app, commands)
        for chat_id in sorted(self.admin_chat_ids):
            scope = BotCommandScopeChat(chat_id)
            for language in (None, "ru"):
                await self._publish_commands(
                    app, commands + routing_commands, scope=scope, language_code=language,
                )

    @staticmethod
    async def _publish_commands(app, commands, **options) -> None:
        try:
            if await app.bot.set_my_commands(commands, **options):
                LOGGER.info("Telegram command menu updated (%s)", options)
            else:
                LOGGER.warning("Telegram did not update the command menu (%s)", options)
        except TelegramError as exc:
            LOGGER.warning("Telegram command menu update failed (%s): %s", options, type(exc).__name__)

    async def _start(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        if not self.policy.is_allowed_chat(update.effective_chat.id):
            await update.message.reply_text("Access denied")
            return

        keyboard = [
            [InlineKeyboardButton("🇷🇴 RO", callback_data="set_RO"), InlineKeyboardButton("🇩🇪 DE", callback_data="set_DE")],
            [InlineKeyboardButton("🇫🇮 FI", callback_data="set_FI"), InlineKeyboardButton("📊 Status", callback_data="status")],
            [InlineKeyboardButton("Измерить скорость", callback_data="speed_menu")],
        ]
        if update.effective_chat.id in self.admin_chat_ids:
            keyboard.append([
                InlineKeyboardButton("Включить прокси", callback_data="route_proxy"),
                InlineKeyboardButton("Режим Авто", callback_data="route_auto"),
            ])
        await update.message.reply_text(
            "Управление VPN-шлюзом",
            reply_markup=InlineKeyboardMarkup(keyboard),
        )

    async def _status(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        if not self.policy.is_allowed_chat(update.effective_chat.id):
            await update.message.reply_text("Access denied")
            return

        await self._run_with_progress(
            update.message.reply_text,
            "⏳ Проверяю сторож, туннель и прокси. Измеряю скорость каждого канала...",
            "status",
            {},
            "",
            "Status error",
        )

    async def _force_proxy(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        await self._set_route(update, "proxy")

    async def _auto_route(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        await self._set_route(update, "auto")

    async def _set_route(self, update: Update, mode: str) -> None:
        reply_text = update.effective_message.reply_text
        chat_id = update.effective_chat.id
        if not self.policy.is_allowed_chat(chat_id):
            await reply_text("Access denied")
            return
        if chat_id not in self.admin_chat_ids:
            await reply_text("Менять режим маршрутизации может только администратор.")
            return

        await self._run_with_progress(
            reply_text,
            "Передаю сторожу команду переключения...",
            "route",
            {"mode": mode},
        )

    async def _run_with_progress(
        self,
        reply_text,
        progress_text: str,
        action: str,
        payload: dict,
        result_prefix: str = "",
        error_prefix: str = "Ошибка",
    ) -> None:
        progress_message = await reply_text(progress_text)
        try:
            result = await asyncio.to_thread(self.adapter.execute, action, payload)
        except AdapterError as exc:
            await progress_message.edit_text(f"{error_prefix}: {exc}")
            return
        await progress_message.edit_text(f"{result_prefix}{result['result']}")

    async def _speed_menu(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        if not self.policy.is_allowed_chat(update.effective_chat.id):
            await update.message.reply_text("Access denied")
            return
        await self._send_speed_menu(update.message.reply_text)

    async def _speed_add(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        chat_id = update.effective_chat.id
        if not self.policy.is_allowed_chat(chat_id):
            await update.message.reply_text("Access denied")
            return
        if chat_id not in self.admin_chat_ids:
            await update.message.reply_text("Добавлять сервисы проверки скорости может только администратор.")
            return

        args = context.args or []
        if len(args) != 5:
            await update.message.reply_text(
                "Формат: /speedadd <id> <название> <https-url> <connect-timeout> <max-time>\n"
                "Пример: /speedadd fast FastTest https://speed.example/file.bin 8 30"
            )
            return

        profile_id, name, url, connect_timeout_raw, max_time_raw = args
        try:
            profile = self.adapter.validate_custom_speed_profile(
                profile_id,
                name,
                url,
                connect_timeout_raw,
                max_time_raw,
            )
            await asyncio.to_thread(self.adapter.verify_custom_speed_endpoint, profile["url"])
            existing_ids = {item["id"] for item in self.adapter.speed_options()}
            existing_ids.update(item["id"] for item in self.state.list_speed_profiles())
            if profile["id"] in existing_ids:
                raise ValueError("Профиль с таким id уже существует.")
            await asyncio.to_thread(
                self.state.add_speed_profile,
                profile["id"],
                profile["name"],
                profile["url"],
                profile["connect_timeout"],
                profile["max_time"],
                update.effective_user.id,
            )
        except (AdapterError, ValueError) as exc:
            await update.message.reply_text(f"Не удалось добавить профиль: {exc}")
            return
        except sqlite3.IntegrityError:
            await update.message.reply_text("Профиль с таким id уже существует.")
            return
        except sqlite3.OperationalError:
            LOGGER.exception("Unable to save speed profile")
            await update.message.reply_text("Профиль не сохранён из-за ошибки базы данных.")
            return

        await update.message.reply_text(
            f"Добавлен сервис «{profile['name']}». Он доступен в меню /speed."
        )

    async def _send_speed_menu(self, reply_text) -> None:
        try:
            profiles = await asyncio.to_thread(self.adapter.speed_options)
            custom_profiles = await asyncio.to_thread(self.state.list_speed_profiles)
        except AdapterError as exc:
            await reply_text(f"Speed test config error: {exc}")
            return
        for profile in profiles:
            profile["source"] = "static"
        for profile in custom_profiles:
            profile["source"] = "custom"
        profiles.extend(custom_profiles)
        keyboard = [
            [InlineKeyboardButton(
                profile["name"],
                callback_data=f"speed_{profile['source']}_{profile['id']}",
            )]
            for profile in profiles
            if len(profile["id"]) <= 32
        ]
        if not keyboard:
            await reply_text("Нет доступных профилей проверки скорости.")
            return
        await reply_text("Выберите проверку скорости:", reply_markup=InlineKeyboardMarkup(keyboard))

    async def _callback(self, update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
        if not self.policy.is_allowed_chat(update.effective_chat.id):
            await update.callback_query.answer("Access denied")
            return

        data = update.callback_query.data or ""

        if data in {"route_proxy", "route_auto"}:
            await update.callback_query.answer()
            await self._set_route(update, data.removeprefix("route_"))
            return

        if data in {"speed_menu", "/speed"}:
            await update.callback_query.answer()
            await self._send_speed_menu(update.callback_query.message.reply_text)
            return

        if data.startswith("speed_"):
            profile = data.removeprefix("speed_")
            source, _, qualified_profile = profile.partition("_")
            if source in {"static", "custom"} and qualified_profile:
                profile = qualified_profile
            else:
                source = "legacy"
            await update.callback_query.answer("Замер запущен")
            payload = {"profile": profile}
            if source in {"custom", "legacy"}:
                custom_profile = await asyncio.to_thread(self.state.get_speed_profile, profile)
                if custom_profile:
                    payload.update(custom_profile)
                elif source == "custom":
                    await update.callback_query.message.reply_text("Профиль скорости больше не существует.")
                    return
            await self._run_with_progress(
                update.callback_query.message.reply_text,
                f"⏳ Замер скорости запущен через профиль «{profile}». Проверяю сервер и измеряю скорость загрузки через выбранный канал...",
                "speed",
                payload,
                error_prefix="Ошибка замера скорости",
            )
            return

        if data in {"status", "/status"}:
            await update.callback_query.answer("Проверка запущена")
            await self._run_with_progress(
                update.callback_query.message.reply_text,
                "⏳ Проверяю сторож, туннель и прокси. Измеряю скорость каждого канала...",
                "status",
                {},
                "",
                "Status error",
            )
            return

        if data.startswith("set_") or data.startswith("/set_"):
            loc = data.removeprefix("/").removeprefix("set_").upper()
            await update.callback_query.answer(f"Переключаю на {loc}")
            await self._run_with_progress(
                update.callback_query.message.reply_text,
                f"⏳ Выполняю переключение VPN на {loc}...",
                "connect",
                {"loc": loc},
                "Переключение: ",
                "Ошибка переключения",
            )
            return

        await update.callback_query.answer("Unsupported action")


def main() -> None:
    config = BotConfig.from_env()
    service = VpnBotService(config)
    service.build_application().run_polling()


if __name__ == "__main__":
    main()
