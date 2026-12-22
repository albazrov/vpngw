"""Format the Telegram report from timestamped observations."""
from datetime import datetime
import json
from pathlib import Path
import sys
import time

RUNTIME = Path("/run/vpngw-failover")
DAY = 24 * 3600


def rows(directory, name, start, end):
    for hour in range(start // 3600, end // 3600 + 1):
        try:
            contents = (directory / f"report-{name}.{hour}").read_text()
        except FileNotFoundError:
            continue
        for line in contents.splitlines():
            fields = line.split()
            if fields and fields[0].isdigit() and start <= int(fields[0]) < end:
                yield int(fields[0]), fields[1:]


def summarize(stats, start, end):
    checks = passed = reconnects = 0
    for _, fields in rows(stats, "adguard", start, end):
        if len(fields) == 2 and all(value in {"0", "1"} for value in fields):
            checks += 1
            passed += int(fields[0])
            reconnects += int(fields[1])

    transitions = {"AdGuard": 0, "Mihomo": 0}
    previous = None
    for timestamp, fields in rows(RUNTIME, "route", start - 7 * DAY, end):
        if len(fields) != 1 or fields[0] not in transitions:
            continue
        route = fields[0]
        if timestamp >= start and previous and previous != route:
            transitions[route] += 1
        previous = route

    samples = {}
    for timestamp, fields in rows(stats, "proxy", start, end):
        if len(fields) == 2 and fields[0] in {"0", "1"}:
            samples[timestamp // 60] = (timestamp, fields[0] == "1", fields[1])
    speeds = [
        float(speed) for _, ok, speed in samples.values()
        if ok and speed.replace(".", "", 1).isdigit()
    ]
    latest = max(samples.values(), default=None, key=lambda sample: sample[0])
    return passed, checks, reconnects, transitions, samples, speeds, latest


def watchdog(now):
    try:
        health = json.loads((RUNTIME / "report-health").read_text())
        if (type(health["forced"]) is bool and type(health["checked_at"]) is int
                and 0 <= now - health["checked_at"] <= 45 and health["state"] in {
            "AdGuard", "AdGuard (checking)", "Mihomo", "blocked", "waiting-link",
        }):
            return health
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def clock(timestamp, fmt="%H:%M:%S"):
    return datetime.fromtimestamp(timestamp).strftime(fmt)


def plural(number, singular, few, many):
    if 11 <= number % 100 <= 14:
        return many
    return {1: singular, 2: few, 3: few, 4: few}.get(number % 10, many)


def render(stats, now, interval, system, ip, country, auth, cpu, ram, ram_pct, disk,
           disk_pct, ipset, cache_count="н/д"):
    end = now // 60 * 60
    start = end - interval * 60
    passed, checks, reconnects, transitions, samples, speeds, latest = summarize(stats, start, end)
    health = watchdog(int(time.time()))
    route_labels = {"AdGuard": "AdGuard", "AdGuard (checking)": "AdGuard (проверяется)",
                    "Mihomo": "Mihomo", "blocked": "заблокирован", "waiting-link": "ожидание интерфейса"}
    route = route_labels[health["state"]] if health else "нет свежих данных"
    forced = health and health["forced"]
    active_proxy = health and health["state"] == "Mihomo"
    proxy_role = ("роль неизвестна" if not health else "выбран" if active_proxy
                  else "основной" if forced else "резервный")
    mode = ("принудительный прокси" if forced else "автоматический режим") if health else "нет свежих данных"
    checked = clock(health["checked_at"]) if health else "нет свежих данных"
    proxy_ok = sum(ok for _, ok, _ in samples.values())
    if latest:
        timestamp, ok, _ = latest
        status = "✅ Доступен" if ok else "❌ Недоступен"
        if now - timestamp > 90:
            status = "Последний результат устарел"
        proxy_status = f"{status} · проверка в {clock(timestamp)}"
    else:
        proxy_status = "Нет замеров за период"
    mean = f"{sum(speeds) / len(speeds):.1f}".replace(".", ",") if speeds else None
    speed = f"{mean} Мбит/с по {len(speeds)} {'замеру' if len(speeds) == 1 else 'замерам'}" if mean else "нет пригодных замеров"
    uptime = int(float(Path("/proc/uptime").read_text().split()[0])) // 60
    disk = disk.removesuffix("G") + " ГБ" if disk.endswith("G") else disk
    first = clock(start, "%H:%M" if clock(start, "%F") == clock(end, "%F") else "%d.%m %H:%M")
    ip_line = f"✅ IP · {ip} ({country})" if ip != "unknown" else "IP · нет данных"
    to_proxy, to_tunnel = transitions["Mihomo"], transitions["AdGuard"]
    switches = (f"{to_proxy} {plural(to_proxy, 'переход', 'перехода', 'переходов')} на Mihomo, "
                f"{to_tunnel} {plural(to_tunnel, 'возврат', 'возврата', 'возвратов')} на AdGuard")
    return (
        f"🖥 {system} {first}–{clock(end, '%H:%M %Z')}\n"
        f"🌐 AdGuard · {'туннель в фоне' if forced else 'основной туннель'}\n"
        f"{ip_line}\n"
        f"{passed} из {checks} успешных проверок\n"
        f"{reconnects} - Переподключений\n\n"
        f"🛡 Сторож · {mode}\n"
        f"Маршрут клиентов IPv4 · {route}\n"
        f"Последняя проверка туннеля · {checked}\n"
        f"{switches}\n\n"
        f"🔁 Прокси(Mihomo) · {proxy_role}\n"
        f"{proxy_status}\n"
        f"Проверено · {len(samples)} из {interval} минут, HTTPS успешен в {proxy_ok}\n"
        f"Средняя скорость загрузки · {speed}\n\n"
        f"⚙️ Шлюз\n"
        f"Аккаунт AdGuard · {auth} · CPU · {cpu} °C\n"
        f"RAM доступно · {ram} МБ ({ram_pct}%)\n"
        f"Диск логов свободен · {disk} ({disk_pct}%)\n"
        f"База RU-IP · подсетей в работе {ipset} · в кэше {cache_count}\nАптайм · {uptime // 60} ч {uptime % 60:02d} мин"
    )


def prune(stats, now, interval):
    cutoff = (now - max(7 * DAY, interval * 60)) // 3600 - 1
    for path in (*stats.glob("report-adguard.*"), *stats.glob("report-proxy.*"),
                 *RUNTIME.glob("report-route.*")):
        suffix = path.suffix[1:]
        if suffix.isdigit() and int(suffix) < cutoff:
            path.unlink(missing_ok=True)

def main():
    if sys.argv[1] == "--prune":
        directory, now, interval = sys.argv[2:]
        prune(Path(directory), int(now), int(interval))
    else:
        directory, now, interval, *fields = sys.argv[1:]
        print(render(Path(directory), int(now), int(interval), *fields))


if __name__ == "__main__":
    main()
