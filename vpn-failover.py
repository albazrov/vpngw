#!/usr/bin/python3
"""Switch forwarded IPv4 TCP/UDP between AdGuard and a local Mihomo TPROXY."""
import argparse
import fcntl
from concurrent.futures import ThreadPoolExecutor
import ipaddress
import pwd
import json
import math
import logging
import os
from pathlib import Path
import re
import signal
import subprocess
import threading
import time

TABLE = "vpngw_failover"
LOCAL_TABLE = 17897
WAN_MARK = "0x56504701"
PROXY_MARK = "0x56504702"
RULES = (
    ("110", "fwmark", WAN_MARK, "lookup", "100"),
    ("111", "fwmark", WAN_MARK, "unreachable"),
    ("112", "fwmark", PROXY_MARK, "lookup", str(LOCAL_TABLE)),
)
TPROXY_PORT = 17897
CGROUP = "system.slice/mihomo-cli.service"
RUNTIME = Path("/run/vpngw-failover")
OWNED = RUNTIME / "routing-owned"
LISTENER_OWNED = RUNTIME / "listener-owned"
DEFAULT_DNS_UPSTREAMS = ("8.8.8.8", "8.8.4.4")
DEFAULT_TARGETS = ("1.1.1.1", "8.8.8.8")
DEFAULT_SPEED_URL = "https://speed.cloudflare.com/__down?bytes=1048576"
SLOW_SPEED_RECHECK_SEC = 30


def gateway_targets():
    # The starter sources this same root-managed Bash configuration.
    result = run("bash", "-c", 'source /etc/vpn-gw.conf || exit 1; '
                 'printf "%s\n" "${CHECK_TARGETS[@]}"')
    return result.stdout.split() or DEFAULT_TARGETS


CURL = ("curl", "-q", "--fail", "--silent", "--show-error", "--ipv4", "--noproxy", "",
        "--connect-timeout", "2", "--max-time", "3")


def run(*args, data=None, check=True):
    env = dict(os.environ, LC_ALL="C", PATH="/usr/sbin:/usr/bin:/sbin:/bin")
    result = subprocess.run(args, input=data, text=True, capture_output=True,
                            timeout=5, env=env)
    if check and result.returncode:
        raise RuntimeError(f"{args[0]}: {result.stderr.strip()}")
    return result


def probe(pool, targets, *options):
    futures = [
        pool.submit(run, *CURL, *options, "--output", "/dev/null", f"https://{target}", check=False)
        for target in targets
    ]
    healthy = False
    for future in futures:
        try:
            if future.result().returncode == 0:
                healthy = True
        except subprocess.TimeoutExpired:
            continue
    return healthy


def lan_link_ready(interface):
    try:
        return (Path("/sys/class/net") / interface / "carrier").read_text().strip() == "1"
    except OSError:
        return False


def ensure_wan_route(interface):
    show = ("ip", "-4", "route", "show", "table", "100", "default")
    if run(*show, check=False).stdout.strip():
        return True

    config = run("bash", "-c",
                 'source /etc/vpn-gw.conf || exit 1; printf "%s\\n" "${NET_IF:-}" "${GATEWAY:-}"',
                 check=False)
    if config.returncode:
        return False
    fields = config.stdout.splitlines()
    if len(fields) != 2 or fields[0] != interface:
        return False
    try:
        gateway = str(ipaddress.IPv4Address(fields[1]))
    except ValueError:
        return False

    # A concurrent bypass update can restore the same route first.
    result = run("ip", "-4", "route", "add", "default", "via", gateway,
                 "dev", interface, "table", "100", check=False)
    if result.returncode == 0:
        logging.info("Restored WAN table 100 default via %s dev %s", gateway, interface)
        return True
    return bool(run(*show, check=False).stdout.strip())


def mihomo_config(socket, **patch):
    args = ()
    if patch:
        args = ("-X", "PATCH", "-H", "Content-Type: application/json",
                "--data", json.dumps(patch))
    return run("curl", "-q", "-fsS", "--max-time", "3", "--proxy", "",
               "--unix-socket", socket, *args,
               "http://localhost/configs").stdout


def transparent_ready(socket):
    config = json.loads(mihomo_config(socket))
    if config["allow-lan"] or config["bind-address"] != "127.0.0.1":
        raise RuntimeError("Mihomo must be configured for localhost only")
    if config["tproxy-port"] not in (0, TPROXY_PORT):
        raise RuntimeError("Mihomo already uses a different TPROXY port")
    if config["tproxy-port"] == 0:
        LISTENER_OWNED.touch()
        mihomo_config(socket, **{"tproxy-port": TPROXY_PORT})
    listener = f"127.0.0.1:{TPROXY_PORT}"
    return all(listener in run("ss", flag, f"sport = :{TPROXY_PORT}").stdout
               for flag in ("-Hln4t", "-Hln4u"))


def transport_rules(uid, port):
    # Select WAN during the first route lookup, before a UDP socket selects
    # a source address or any OUTPUT filter sees the outgoing interface.
    selector = ("iif", "lo", "uidrange", f"{uid}-{uid}", "ipproto", "udp",
                "dport", str(port))
    return (("108", *selector, "lookup", "100"), ("109", *selector, "unreachable"))


def dns_rules(uid, upstreams=DEFAULT_DNS_UPSTREAMS):
    return [
        (str(104 + i * 2 + j), "iif", "lo", "uidrange", f"{uid}-{uid}",
         "to", resolver, "ipproto", protocol, "dport", "53", "lookup", "100")
        for i, resolver in enumerate(upstreams)
        for j, protocol in enumerate(("udp", "tcp"))
    ]


class Routing:
    def __init__(self, lan, clients, bypass_mark, dns_uid, tun="tun0",
                 dns_upstreams=DEFAULT_DNS_UPSTREAMS):
        self.tun = tun
        self.lan = lan
        self.clients = clients
        self.bypass_mark = bypass_mark
        self.dns_uid = dns_uid
        self.dns_upstreams = dns_upstreams
        self.applied = None

    def setup(self, transport=None):
        rules = (*transport_rules(*transport), *RULES) if transport else RULES
        for priority, *_ in (*dns_rules(self.dns_uid, self.dns_upstreams), *rules):
            if run("ip", "-4", "rule", "show", "pref", priority).stdout.strip():
                raise RuntimeError(f"IPv4 rule priority {priority} is already in use")
        route = run("ip", "-4", "route", "show", "table", str(LOCAL_TABLE),
                    check=False)
        if route.stdout.strip() or (route.returncode and
                                    "FIB table does not exist" not in route.stderr):
            raise RuntimeError(f"IPv4 route table {LOCAL_TABLE} is unavailable")
        if not run("ip", "-4", "route", "show", "table", "100", "default").stdout.strip():
            raise RuntimeError("WAN table 100 has no default route")
        if run("nft", "list", "table", "ip", TABLE, check=False).returncode == 0:
            raise RuntimeError(f"nftables table {TABLE} already exists")

        snapshot = OWNED.with_suffix(".tmp")
        try:
            snapshot.write_text(json.dumps({
                "transport": transport,
                "dns_uid": self.dns_uid,
                "dns_upstreams": self.dns_upstreams,
            }))
            snapshot.replace(OWNED)
        finally:
            snapshot.unlink(missing_ok=True)
        run("ip", "-4", "route", "add", "local", "default", "dev", "lo",
            "table", str(LOCAL_TABLE))
        for priority, *selector in rules:
            run("ip", "-4", "rule", "add", "pref", priority, *selector)

    def apply(self, dns_wan, fallback, forced=False):
        # nft resolves socket cgroupv2 when loading the rule. Reapply on recreation.
        group = Path("/sys/fs/cgroup") / CGROUP
        try:
            inode = group.stat().st_ino
        except FileNotFoundError:
            inode = None
        state = (dns_wan, fallback, inode, forced)
        if self.applied == state:
            return

        # Marking in OUTPUT is too late for filters matching the original oif.
        was_dns_wan = self.applied is not None and self.applied[0]
        if dns_wan and not was_dns_wan:
            for priority, *selector in dns_rules(self.dns_uid, self.dns_upstreams):
                run("ip", "-4", "rule", "add", "pref", priority, *selector)

        output = []
        if inode is not None:
            output.append(f'socket cgroupv2 level 2 "{CGROUP}" '
                          f'fib daddr type != local counter meta mark set {WAN_MARK}')
        if dns_wan:
            upstreams = ", ".join(self.dns_upstreams)
            output.append(f"meta skuid {self.dns_uid} ip daddr {{ {upstreams} }} "
                          f"meta l4proto {{ tcp, udp }} th dport 53 meta mark set {WAN_MARK}")

        clients = ", ".join(map(str, self.clients))
        protected = [
            f'iifname != "{self.lan}" return',
            f"ip saddr != {{ {clients} }} return",
            "meta mark 0x56504703 return",  # Explicit WAN host, including forced proxy mode.
            "fib daddr type local return",
            "ip daddr { 0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, "
            "172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } return",
        ]
        if not forced:
            protected.insert(2, f"meta mark {self.bypass_mark} return")
        forward = protected + [
            f'oifname != "{self.tun}" meta l4proto {{ tcp, udp }} counter drop'
        ]
        prerouting = []
        if dns_wan:
            prerouting = protected.copy()
            if fallback:
                prerouting += [
                    # Keep intercepted TCP sessions on their transparent socket.
                    f"meta l4proto tcp socket transparent 1 meta mark set {PROXY_MARK} accept",
                    # Start translating TCP only at SYN. UDP has no handshake.
                    f"tcp flags & (fin | syn | rst | ack) == syn "
                    f"tproxy to 127.0.0.1:{TPROXY_PORT} meta mark set {PROXY_MARK} accept",
                    f"meta l4proto udp tproxy to 127.0.0.1:{TPROXY_PORT} "
                    f"meta mark set {PROXY_MARK} accept",
                ]
            prerouting.append("meta l4proto { tcp, udp } drop")

        # A local socket may already have selected tun0's source address before
        # the output hook reroutes it. Use the physical egress address on WAN.
        postrouting = [
            f'meta mark {WAN_MARK} ip daddr != {{ 10.0.0.0/8, 172.16.0.0/12, '
            '192.168.0.0/16 } masquerade'
        ]

        if self.applied is None:
            batch = ""
        else:
            batch = f"delete table ip {TABLE}\n"
        batch += f"table ip {TABLE} {{\n"
        for name, hook, rules in (
            ("forward", "type filter hook forward priority -10", forward),
            ("output", "type route hook output priority -140", output),
            ("prerouting", "type filter hook prerouting priority -140", prerouting),
            ("postrouting", "type nat hook postrouting priority 99", postrouting),
        ):
            batch += f"chain {name} {{ {hook}; policy accept;\n"
            batch += "\n".join(rules) + "\n}\n"
        run("nft", "-f", "-", data=batch + "}\n")
        if was_dns_wan and not dns_wan:
            for priority, *selector in dns_rules(self.dns_uid, self.dns_upstreams):
                run("ip", "-4", "rule", "del", "pref", priority, *selector)
        self.applied = state


def cleanup(socket):
    if OWNED.exists():
        record = json.loads(OWNED.read_text() or "null")
        # Previous installations recorded the transport tuple alone.
        transport = record.get("transport") if isinstance(record, dict) else record
        rules = (*transport_rules(*transport), *RULES) if transport else RULES
        if isinstance(record, dict):
            upstreams = record.get("dns_upstreams", DEFAULT_DNS_UPSTREAMS)
            rules = (*dns_rules(record["dns_uid"], upstreams), *rules)
        for priority, *selector in reversed(rules):
            if run("ip", "-4", "rule", "show", "pref", priority).stdout.strip():
                run("ip", "-4", "rule", "del", "pref", priority, *selector)
        route = run("ip", "-4", "route", "show", "table", str(LOCAL_TABLE), check=False)
        if route.returncode and "FIB table does not exist" not in route.stderr:
            raise RuntimeError(route.stderr.strip())
        if route.stdout.strip():
            run("ip", "-4", "route", "del", "local", "default", "dev", "lo",
                "table", str(LOCAL_TABLE))
        run("nft", "-f", "-", data=f"destroy table ip {TABLE}\n")
        OWNED.unlink()
    (RUNTIME / "status").unlink(missing_ok=True)
    (RUNTIME / "checks").unlink(missing_ok=True)
    (RUNTIME / "report-health").unlink(missing_ok=True)
    (RUNTIME / "scope").unlink(missing_ok=True)
    if LISTENER_OWNED.exists():
        try:
            if json.loads(mihomo_config(socket)).get("tproxy-port") == TPROXY_PORT:
                mihomo_config(socket, **{"tproxy-port": 0})
        except (RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
            logging.warning("Could not close the local TPROXY listener: %s", exc)
        else:
            LISTENER_OWNED.unlink()


class Health:
    def __init__(self, fail_after, recover_after):
        self.fail_after = fail_after
        self.recover_after = recover_after
        self.failed_since = None
        self.healthy_since = None
        self.outage = False

    def select_backup(self, healthy, ready):
        if healthy and not ready:
            self.outage = False
        return self.outage and ready

    def update(self, healthy, now, started):
        if healthy:
            self.failed_since = None
            if self.healthy_since is None:
                self.healthy_since = now
            if now - self.healthy_since >= self.recover_after:
                self.outage = False
        else:
            self.healthy_since = None
            if self.failed_since is None:
                self.failed_since = started
            if now - self.failed_since >= self.fail_after:
                self.outage = True
        return self.outage


class Throughput:
    def __init__(self, minimum):
        self.minimum = minimum
        self.tunnel = None
        self.proxy = None
        self.streak = 0
        self.low = False

    def update(self, tunnel, proxy):
        self.tunnel, self.proxy = tunnel, proxy
        direction = 0 if tunnel is None else (-1 if tunnel < self.minimum else 1)
        if direction * self.streak > 0:
            self.streak += direction
        else:
            self.streak = direction
        if abs(self.streak) >= 2:
            self.low = self.streak < 0

    def backup_ready(self):
        return self.low and self.proxy is not None and self.proxy >= self.minimum

    def next_interval(self, normal_interval):
        if self.tunnel is not None and self.tunnel < self.minimum:
            return min(normal_interval, SLOW_SPEED_RECHECK_SEC)
        return normal_interval

    def status(self):
        def display(speed):
            return "нет замера" if speed is None else f"{speed:.2f} Мбит/с"
        return (f"Скорость со шлюза (порог {self.minimum:g} Мбит/с): "
                f"AdGuard — {display(self.tunnel)}, Mihomo — {display(self.proxy)}")


def sample_throughput(tun, url, minimum, verify_backup):
    def measure(route):
        try:
            result = run("bash", "-c",
                         'source "$1" && VPNGW_MEASURE_ROUTE="$2" get_vpn_download_speed "$3" "" "$4" 2 4',
                         "speed-check", str(Path(__file__).with_name("vpn-functions.sh")), route, tun, url,
                         check=False)
            speed = float(result.stdout.strip()) if result.returncode == 0 else None
            return speed if speed is not None and math.isfinite(speed) and speed > 0 else None
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None

    tunnel = measure("AdGuard")
    proxy = measure("Mihomo") if verify_backup or (tunnel is not None and tunnel < minimum) else None
    return tunnel, proxy


def notify_route_change(previous, current, forced, *, speed=False, previous_speed=False, slow=False):
    if forced or previous == current:
        return
    if current == "Mihomo":
        reason = "Скорость AdGuard ниже порога." if speed else "Туннель AdGuard недоступен."
        message = f"⚠️ {reason} Клиенты IPv4 переключены на Mihomo."
    elif current == "blocked":
        message = "⚠️ Туннель AdGuard недоступен. Переключиться на резерв Mihomo не удалось."
    elif current == "AdGuard" and previous in {"Mihomo", "blocked"}:
        if previous_speed and slow:
            message = "⚠️ Резерв Mihomo больше не проходит проверку. Клиенты IPv4 возвращены на AdGuard."
        else:
            reason = "Скорость AdGuard восстановилась." if previous_speed else "Туннель AdGuard восстановлен."
            message = f"✅ {reason} Клиенты IPv4 переключены обратно на AdGuard."
    else:
        return
    sender = Path(__file__).resolve().with_name("vpn-tg-send.sh")
    try:
        run(str(sender), "--queue-only", message)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
        logging.warning("Could not queue route notification: %s", exc)


def record_route(state, now):
    with (RUNTIME / f"report-route.{now // 3600}").open("a") as history:
        history.write(f"{now} {state}\n")


def publish_route_status(state):
    snapshot = RUNTIME / "status.tmp"
    snapshot.write_text(f"{state} | {time.strftime('%Y-%m-%d %H:%M:%S %z')}\n")
    snapshot.chmod(0o644)
    snapshot.replace(RUNTIME / "status")


def publish_checks(state, healthy, proxy_ok, proxy_checked_at, forced=False, tunnel_checked_at=None,
                   throughput=None, waiting_for=None):
    modes = {"AdGuard": "туннель AdGuard", "AdGuard (checking)": "туннель AdGuard (проверяется)",
             "Mihomo": "прокси Mihomo", "blocked": "заблокирован"}
    tunnel_role = "выбран" if state.startswith("AdGuard") else ("ожидает возврата" if healthy else "ожидает восстановления")
    if forced:
        tunnel_role = "проверяется в фоне"
    proxy_role = "выбран" if state == "Mihomo" else ("основной" if forced else "резерв")
    mode = "принудительный прокси" if forced else "автоматический"
    def connectivity(ok):
        return "есть соединение" if ok else "нет ответа HTTPS"

    if tunnel_checked_at is None:
        tunnel_checked_at = int(time.time())
    snapshot = RUNTIME / "checks.tmp"
    text = (
        f"Режим маршрутизации: {mode}\n"
        f"Ожидание восстановления сети: {waiting_for}\n"
        "Проверки AdGuard и Mihomo приостановлены.\n"
    ) if waiting_for else (
        f"Режим маршрутизации: {mode}\n"
        f"Выбранный маршрут клиентов IPv4: {modes[state]}\n"
        f"HTTPS со шлюза: туннель — {tunnel_role}, {connectivity(healthy)} ({time.strftime('%H:%M:%S %Z', time.localtime(tunnel_checked_at))})\n"
        f"HTTPS со шлюза: прокси — {proxy_role}, {connectivity(proxy_ok)} ({proxy_checked_at})\n"
        + ("Прозрачное проксирование недоступно\n" if state == "blocked" and proxy_ok else "")
        + (throughput.status() + "\n" if throughput else "")
    )
    snapshot.write_text(text)
    snapshot.chmod(0o644)
    snapshot.replace(RUNTIME / "checks")
    try:
        snapshot.write_text(json.dumps({
            "state": state, "forced": forced, "checked_at": tunnel_checked_at,
        }))
        snapshot.chmod(0o644)
        snapshot.replace(RUNTIME / "report-health")
    except OSError as exc:
        logging.warning("Could not save report health snapshot: %s", exc)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    operation = parser.add_mutually_exclusive_group()
    operation.add_argument("--apply", action="store_true", help="enable live routing changes")
    operation.add_argument("--cleanup", action="store_true", help=argparse.SUPPRESS)
    operation.add_argument("--set-mode", choices=("proxy", "auto"), help="set live routing mode")
    parser.add_argument("--tun", default=os.environ.get("FAILOVER_TUN", "tun0"))
    parser.add_argument("--lan", default=os.environ.get("FAILOVER_LAN", "eth0"))
    parser.add_argument("--clients", default=os.environ.get("FAILOVER_CLIENTS", "192.168.3.0/24"))
    parser.add_argument("--socket", default="/home/pi/.local/share/mihomo-cli/mihomo.sock")
    parser.add_argument("--transport-port", type=int, default=os.environ.get("FAILOVER_TRANSPORT_PORT", "27015"))
    parser.add_argument("--dns-uid", type=int)
    parser.add_argument("--dns-upstreams", default=os.environ.get(
        "FAILOVER_DNS_UPSTREAMS", ",".join(DEFAULT_DNS_UPSTREAMS)))
    parser.add_argument("--fail-after", type=int, default=10)
    parser.add_argument("--recover-after", type=int, default=25)
    parser.add_argument("--min-speed", type=float, default=os.environ.get("FAILOVER_MIN_MBPS", "5"))
    parser.add_argument("--speed-interval", type=int, default=os.environ.get("FAILOVER_SPEED_INTERVAL", "60"))
    parser.add_argument("--speed-url", default=os.environ.get("FAILOVER_SPEED_URL", DEFAULT_SPEED_URL))
    args = parser.parse_args()
    if not all(re.fullmatch(r"[a-zA-Z0-9_.-]{1,15}", name) for name in (args.tun, args.lan)):
        parser.error("invalid LAN interface")
    try:
        args.clients = [ipaddress.IPv4Network(item) for item in args.clients.split(",")]
    except ValueError as exc:
        parser.error(str(exc))
    try:
        args.dns_upstreams = tuple(str(ipaddress.IPv4Address(item.strip()))
                                   for item in args.dns_upstreams.split(","))
    except ValueError as exc:
        parser.error(str(exc))
    if len(args.dns_upstreams) > 2 or len(set(args.dns_upstreams)) != len(args.dns_upstreams):
        parser.error("expected one or two distinct IPv4 DNS upstreams")
    if not 1 <= args.transport_port <= 65535:
        parser.error("invalid transport UDP port")
    if args.fail_after < 1 or args.recover_after < 1:
        parser.error("health intervals must be positive")
    if not math.isfinite(args.min_speed) or args.min_speed < 0:
        parser.error("minimum speed must be finite and nonnegative")
    if args.speed_interval < 10 or not args.speed_url.startswith("https://"):
        parser.error("speed checks require an HTTPS URL and an interval of at least 10 seconds")
    return args


def main():
    args = parse_args()
    mode_file = RUNTIME / "force-proxy"
    if args.set_mode:
        if (os.geteuid() != 0 or not RUNTIME.is_dir() or
                run("systemctl", "is-active", "--quiet", "vpngw-failover.service",
                    check=False).returncode):
            raise SystemExit("Требуется запущенная служба vpngw-failover.service")
        if args.set_mode == "proxy":
            mode_file.touch()
        else:
            mode_file.unlink(missing_ok=True)
        return
    if args.apply or args.cleanup:
        if os.geteuid() != 0 or not RUNTIME.is_dir():
            raise SystemExit("Run via the vpngw-failover systemd unit")
        # Serialize startup, routing changes and cleanup across processes.
        lock = (RUNTIME / "watchdog.lock").open("a")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if args.cleanup:
        cleanup(args.socket)
        return
    dns_uid = args.dns_uid
    if args.apply and dns_uid is None:
        dns_uid = pwd.getpwnam("dnsmasq").pw_uid
    targets = gateway_targets() if args.apply else DEFAULT_TARGETS
    routing = Routing(args.lan, args.clients, "0x371", dns_uid, args.tun, args.dns_upstreams)
    health = Health(args.fail_after, args.recover_after)
    stop = threading.Event()
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: stop.set())

    next_proxy_probe = 0.0
    proxy_ok = False
    proxy_checked_at = ""
    state = None
    notification_route = None
    notification_speed = False
    recorded_route = None
    active = False
    configured = False
    throughput = Throughput(args.min_speed) if args.apply and args.min_speed else None
    speed_job = None
    speed_probe_started = 0.0
    next_speed_probe = 0.0
    speed_checked_at = float("-inf")
    try:
        if args.apply:
            if OWNED.exists() or LISTENER_OWNED.exists():
                cleanup(args.socket)
        with ThreadPoolExecutor(max_workers=2) as pool, ThreadPoolExecutor(max_workers=1) as speed_pool:
            while not stop.is_set():
                started = time.monotonic()
                forced = args.apply and mode_file.exists()
                if args.apply:
                    waiting_for = None
                    if not lan_link_ready(args.lan):
                        waiting_for = args.lan
                    elif not ensure_wan_route(args.lan):
                        waiting_for = "маршрут WAN в таблице 100"
                    if waiting_for:
                        if state != "waiting-link":
                            publish_route_status("waiting-link")
                            logging.info("Waiting for network: %s", waiting_for)
                        state = "waiting-link"
                        publish_checks(state, False, False, "", forced, waiting_for=waiting_for)
                        stop.wait(2)
                        continue
                    if state == "waiting-link":
                        logging.info("Network restored: %s", args.lan)
                        health = Health(args.fail_after, args.recover_after)
                        throughput = Throughput(args.min_speed) if args.min_speed else None
                        if speed_job is not None:
                            speed_job.cancel()
                        speed_job = None
                        next_speed_probe = next_proxy_probe = 0.0
                        speed_checked_at = float("-inf")
                        notification_route, notification_speed = None, False
                        active = proxy_ok = False
                        proxy_checked_at = ""
                    if not configured:
                        configured = True
                        service_user = run("systemctl", "show", "mihomo-cli.service", "-p", "User",
                                           "--value").stdout.strip() or "root"
                        routing.setup((pwd.getpwnam(service_user).pw_uid, args.transport_port))
                        routing.apply(forced, False, forced)
                        scope = RUNTIME / "scope"
                        scope.write_text(json.dumps({"lan": args.lan, "clients": list(map(str, args.clients))}))
                healthy = probe(pool, targets, "--proxy", "", "--interface", f"if!{args.tun}")
                if args.apply and not lan_link_ready(args.lan):
                    continue
                tunnel_checked_at = int(time.time())
                outage = health.update(healthy, time.monotonic(), started)
                forced = args.apply and mode_file.exists()
                if throughput:
                    if speed_job is not None and speed_job.done():
                        throughput.update(*speed_job.result())
                        speed_checked_at = started
                        next_speed_probe = speed_probe_started + throughput.next_interval(args.speed_interval)
                        logging.info("%s", throughput.status())
                        speed_job = None
                    if speed_job is None and healthy and not forced and started >= next_speed_probe:
                        speed_probe_started = started
                        speed_job = speed_pool.submit(sample_throughput, args.tun, args.speed_url,
                                                      throughput.minimum, throughput.low)
                speed_backup = bool(healthy and throughput and throughput.backup_ready()
                                    and started - speed_checked_at <= 2 * args.speed_interval)
                if (forced or outage) and args.apply:
                    routing.apply(True, active, forced)
                if forced or outage or speed_backup or (args.apply and started >= next_proxy_probe):
                    proxy_ok = probe(pool, targets, "--proxy", "socks5://127.0.0.1:7897")
                    proxy_checked_at = time.strftime("%H:%M:%S %Z")
                    next_proxy_probe = time.monotonic() + 60
                if args.apply and not lan_link_ready(args.lan):
                    continue
                if forced or outage or speed_backup:
                    ready = proxy_ok
                    try:
                        if ready and args.apply:
                            ready = transparent_ready(args.socket)
                    except (RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired) as exc:
                        logging.warning("Mihomo unavailable: %s", exc)
                        ready = False
                    auto_backup = health.select_backup(healthy, ready)
                    active = ready if forced else auto_backup or (speed_backup and ready)
                    outage = health.outage
                    new_state = "Mihomo" if active else ("blocked" if forced or outage else "AdGuard")
                else:
                    active = False
                    new_state = "AdGuard" if healthy else "AdGuard (checking)"
                if args.apply:
                    routing.apply(forced or outage or active, active, forced)
                if new_state != state:
                    if args.apply:
                        publish_route_status(new_state)
                    logging.info("%s (%s)", new_state, "apply" if args.apply else "observe")
                    state = new_state
                if args.apply:
                    now = int(time.time())
                    route_bucket = (new_state, now // 3600)
                    if new_state in {"AdGuard", "Mihomo"} and route_bucket != recorded_route:
                        try:
                            record_route(new_state, now)
                            recorded_route = route_bucket
                        except OSError as exc:
                            logging.warning("Could not save report route history: %s", exc)
                    publish_checks(new_state, healthy, proxy_ok, proxy_checked_at,
                                   forced, tunnel_checked_at, throughput)
                    if new_state != "AdGuard (checking)":
                        using_speed = active and speed_backup and not outage and not forced
                        notify_route_change(notification_route, new_state, forced, speed=using_speed,
                                            previous_speed=notification_speed,
                                            slow=bool(throughput and throughput.low))
                        notification_route = new_state if not forced else None
                        notification_speed = using_speed
                stop.wait(max(0, 2 - (time.monotonic() - started)))
    finally:
        if configured:
            cleanup(args.socket)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    main()
