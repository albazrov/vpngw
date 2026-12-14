import asyncio
from unittest.mock import AsyncMock

import httpx
import vpngw_bot.service as service


def test_transport_follows_live_route(tmp_path, monkeypatch):
    state = tmp_path / "status"
    monkeypatch.setattr(service, "FAILOVER_STATUS", state)
    direct, proxy = AsyncMock(), AsyncMock()
    monkeypatch.setattr(httpx, "AsyncHTTPTransport", lambda **kw: proxy if "proxy" in kw else direct)

    async def exercise():
        transport = service.TelegramTransport()
        request = httpx.Request("POST", "https://api.telegram.org/")
        for route, expected in (("AdGuard", direct), ("AdGuard (checking)", proxy),
                                ("Mihomo", proxy), ("blocked", proxy), ("AdGuard", direct)):
            state.write_text(f"{route} | time\n")
            response = await transport.handle_async_request(request)
            assert response is expected.handle_async_request.return_value
        assert direct.handle_async_request.await_count == 2
        assert proxy.handle_async_request.await_count == 3
        await transport.aclose()
        direct.aclose.assert_awaited_once()
        proxy.aclose.assert_awaited_once()

    asyncio.run(exercise())


def test_command_menu_is_published_for_admin_chat_and_russian_language():
    bot = AsyncMock()
    instance = object.__new__(service.VpnBotService)
    instance.admin_chat_ids = {123}
    app = type("App", (), {"bot": bot})()

    asyncio.run(instance._set_commands(app))

    default, admin, russian_admin = bot.set_my_commands.await_args_list
    assert {command.command for command in default.args[0]} == {"start", "status", "speed", "speedadd"}
    for call, language in ((admin, None), (russian_admin, "ru")):
        assert {"proxy", "auto"} <= {command.command for command in call.args[0]}
        assert call.kwargs["scope"].chat_id == 123
        assert call.kwargs["language_code"] == language
