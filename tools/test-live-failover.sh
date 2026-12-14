#!/usr/bin/env bash
# Run on the gateway as root. --promote enables the unit only after the live test.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
case "${1:-}" in
    --help|-h) echo "Usage: sudo $0 [--promote USER@PILOT_IPV4]"; exit 0 ;;
    --promote) (( $# == 2 )) || { echo "Provide USER@PILOT_IPV4 for --promote" >&2; exit 2; } ;;
    '') (( $# == 0 )) || exit 2 ;;
    *) echo "Usage: sudo $0 [--promote USER@PILOT_IPV4]" >&2; exit 2 ;;
esac
(( EUID == 0 )) || { echo "Run as root" >&2; exit 2; }
promote=${1:-}
pilot_ssh=${2:-}
if [[ $promote ]]; then
    [[ $pilot_ssh =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[0-9.]+$ ]] || exit 2
    pilot_ip=${pilot_ssh##*@}
    python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$pilot_ip"
fi
unit=vpngw-failover.service
runtime=/run/vpngw-failover
starter=/usr/local/bin/vpngw/adguardvpn-starter.sh
program=/usr/local/bin/vpngw/vpn-failover.py
unitfile=/etc/systemd/system/$unit
subnet=10.253.254.0/30
gateway=10.253.254.1
client=10.253.254.2
tun=$(bash -c 'source /etc/vpn-gw.conf && printf "%s" "$VPN_IF"')
log=$(bash -c 'source /etc/vpn-gw.conf && printf "%s" "$LOG_RAM"')
[[ $tun =~ ^[[:alnum:]_.-]{1,15}$ && -x $starter && -f $log ]]
ns="vpngw-test-$$"
lan="vgwt$$"
setname="vgwt_$$"
endpoint=https://1.1.1.1/cdn-cgi/trace
# Use a numeric HTTPS endpoint so gateway DNS cannot mask a routing failure.
curl_args=(-q -4fsS --noproxy '*' --connect-timeout 4 --max-time 8)
die() { echo "FAIL: $*" >&2; exit 1; }
exec 9>/run/vpngw-live-test.lock
flock -n 9 || die "another live test is running"
systemctl is-active --quiet "$unit" && die "the system watchdog is already active"
systemctl is-enabled --quiet "$unit" && die "the system watchdog is already enabled"
[[ ! -e $runtime/status && ! -e $runtime/routing-owned ]] || die "existing watchdog state"
if [[ $promote ]]; then
    for target in "$program" "$unitfile"; do
        case "$target" in
            "$program") source_file=$repo/vpn-failover.py ;;
            *) source_file=$repo/deploy/$unit ;;
        esac
        [[ ! -e $target ]] || cmp -s "$target" "$source_file" || die "existing $target differs"
    done
fi
ip -j -4 route show table all | python3 -c '
import ipaddress, json, sys
net = ipaddress.ip_network(sys.argv[1])
for route in json.load(sys.stdin):
    dst = route.get("dst", "default")
    if dst != "default" and net.overlaps(ipaddress.ip_network(dst, strict=False)):
        sys.exit(f"test subnet overlaps {dst}")
' "$subnet"
[[ -z $(ip -4 rule show pref 23) ]] || die "test priority 23 is occupied"
[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || die "IPv4 forwarding is disabled"
work=$(mktemp -d /var/tmp/vpngw-live.XXXXXXXX)
echo "Live-test logs: $work"
exec > >(tee -a "$work/test.log") 2>&1
wan=$(ip -j -4 route show default table 100 | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["dev"])')
port=${FAILOVER_TRANSPORT_PORT:-27015}
command -v tcpdump >/dev/null || die "tcpdump required"
capture=''
watchdog='' follower='' starter_unit='' own_ns=0 own_link=0 own_rule=0 own_set=0
allow=0 allow_reply=0 fault_out=0 fault_fwd=0 promotion_pending=0
ipt() { iptables -w 5 "$@"; }
out=(-o "$tun" -m set --match-set "$setname" dst -j REJECT)
fwd=(-i "$lan" -s "$client" "${out[@]}")
permit=(-i "$lan" -s "$client" -o "$tun" -m comment --comment "$ns" -j ACCEPT)
reply=(-i "$tun" -o "$lan" -d "$client" -m conntrack --ctstate "ESTABLISHED,RELATED" -m comment --comment "$ns" -j ACCEPT)
unblock() {
    if (( fault_out )); then ipt -D OUTPUT "${out[@]}" && fault_out=0; fi
    if (( fault_fwd )); then ipt -D FORWARD "${fwd[@]}" && fault_fwd=0; fi
    (( !fault_out && !fault_fwd ))
}
teardown() {
    local failed=0
    unblock || failed=1
    if [[ $starter_unit ]]; then
        if systemctl is-active --quiet "$starter_unit"; then
            systemctl stop "$starter_unit" || {
                if systemctl is-active --quiet "$starter_unit"; then failed=1; fi
            }
        fi
        starter_unit=''
    fi
    if [[ $capture ]]; then kill "$capture" 2>/dev/null || :; wait "$capture" 2>/dev/null || :; capture=''; fi
    if [[ $watchdog ]]; then
        kill -TERM "$watchdog" 2>/dev/null || :
        wait "$watchdog" || failed=1
        watchdog=''
    fi
    if [[ $follower ]]; then kill "$follower" 2>/dev/null || :; wait "$follower" 2>/dev/null || :; follower=''; fi
    if (( allow )); then ipt -D FORWARD "${permit[@]}" && allow=0 || failed=1; fi
    if (( allow_reply )); then ipt -D FORWARD "${reply[@]}" && allow_reply=0 || failed=1; fi
    if (( own_set )); then ipset destroy "$setname" && own_set=0 || failed=1; fi
    if (( own_rule )); then ip -4 rule del pref 23 to "$subnet" lookup main && own_rule=0 || failed=1; fi
    if (( own_link )); then ip link del "$lan" && own_link=0 || failed=1; fi
    if (( own_ns )); then ip netns del "$ns" && own_ns=0 || failed=1; fi
    return "$failed"
}
on_exit() {
    local code=$?
    trap - EXIT
    set +e
    if (( code )) && [[ $watchdog ]]; then
        ip -4 rule show
        nft list table ip vpngw_failover || :
        cat "$runtime/status" 2>/dev/null || :
    fi
    teardown || code=1
    if (( promotion_pending )); then systemctl disable --now "$unit" || code=1; fi
    exit "$code"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

trace_ip() {
    "$@" | python3 -c 'import ipaddress,sys
for line in sys.stdin:
    if line.startswith("ip="):
        print(ipaddress.IPv4Address(line.strip()[3:])); break
else:
    sys.exit("missing exit IP")'
}
primary_ip() { trace_ip curl "${curl_args[@]}" --interface "if!$tun" "$endpoint"; }
proxy_ip() { trace_ip curl "${curl_args[@]}" --noproxy '' --proxy socks5://127.0.0.1:7897 "$endpoint"; }
client_ip() { trace_ip ip netns exec "$ns" curl "${curl_args[@]}" --proxy '' "$endpoint"; }
pilot_exit_ip() {
    trace_ip timeout 20s ssh -4 -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 -- "$pilot_ssh" \
        "curl -q -4fsS --noproxy '*' --interface 'host!$pilot_ip' --max-time 8 '$endpoint'"
}
state_is() { [[ -f $runtime/status && $(cut -d'|' -f1 "$runtime/status") == "$1 " ]]; }
wait_for() {
    local until=$((SECONDS + $1))
    shift
    until "$@"; do
        [[ ! $watchdog ]] || kill -0 "$watchdog" || die "local watchdog exited"
        (( SECONDS < until )) || die "timeout waiting for $*"
        sleep 1
    done
}
same_exit() {
    local actual expected
    expected=$("$1") && actual=$(client_ip) && [[ $actual == "$expected" ]] || return 1
    echo "$2: test client exit $actual"
}

install -d -m 0755 "$runtime"
ip netns add "$ns"; own_ns=1
ip link add "$lan" type veth peer name eth0 netns "$ns"; own_link=1
ip addr add "$gateway/30" dev "$lan"
ip link set "$lan" up
ip -n "$ns" addr add "$client/30" dev eth0
ip -n "$ns" link set eth0 up
ip -n "$ns" link set lo up
ip -n "$ns" route add default via "$gateway"
ip rule add pref 23 to "$subnet" lookup main; own_rule=1
ipt -I FORWARD 1 "${permit[@]}"; allow=1
ipt -I FORWARD 1 "${reply[@]}"; allow_reply=1
setpriv --pdeathsig TERM python3 "$repo/vpn-failover.py" --apply --tun "$tun" --lan "$lan" --clients "$client/32" >"$work/watchdog.log" 2>&1 9>&- &
watchdog=$!
wait_for 25 state_is AdGuard
same_exit primary_ip baseline || die "test client did not exit via AdGuard"
primary=$(primary_ip)
if [[ $promote && $(pilot_exit_ip) != "$primary" ]]; then
    die "pilot client did not exit via AdGuard before the test"
fi
backup=$(proxy_ip)
[[ $primary != "$backup" ]] || die "identical exit IPs cannot distinguish the paths"

# Kernel timeouts neutralize both blocking rules even if the script is killed.
ipset create "$setname" hash:net timeout 180; own_set=1
ipset add "$setname" 0.0.0.0/1
ipset add "$setname" 128.0.0.0/1
tail -n0 -F --sleep-interval=0.2 "$log" >"$work/starter.log" 9>&- &
follower=$!
ipt -I FORWARD 1 "${fwd[@]}"; fault_fwd=1
ipt -I OUTPUT 1 "${out[@]}"; fault_out=1
if primary_ip >/dev/null 2>&1; then die "fault did not block AdGuard"; fi
tcpdump -nn -l -Q out -i "$wan" -c 1 "ip and udp and dst port $port" >"$work/wan-transport.log" 2>"$work/capture.log" 9>&- &
capture=$!
# Only the transient unit belongs to the test. A cron starter keeps its own lock and lifecycle.
starter_unit="$ns-starter.service"
systemd-run --quiet --collect --unit "$starter_unit" --service-type=exec \
    --property=KillMode=control-group --property=TimeoutStopSec=5s --property=RuntimeMaxSec=240s \
    --property="StandardOutput=append:$work/starter-command.log" \
    --property=StandardError=inherit -- "$starter" 9>&-
wait_for 45 state_is Mihomo
same_exit proxy_ip fallback || die "proxied client exit mismatch"
# A random subdomain avoids an answer from the gateway resolver's cache.
dns_answer=$(dig @127.0.0.1 "vpngw-${BASHPID}-${RANDOM}.example.com" A +tries=1 +time=5)
grep -Eq 'status: (NXDOMAIN|NOERROR),' <<< "$dns_answer" || die "gateway DNS failed on backup"
echo "Gateway dnsmasq received an upstream response during the fault"
wait_for 8 test -s "$work/wan-transport.log"
wait "$capture" || die "WAN capture failed"
capture=''
echo "UDP transport observed on $wan while $tun blocked:"
cat "$work/wan-transport.log"
nft list chain ip vpngw_failover output
wait_for 90 grep -Eq 'RECOVERY id=[0-9]+:[0-9]+:[A-Z]{2} phase=connecting' "$work/starter.log"
ipset test "$setname" 1.1.1.1 >/dev/null 2>&1 || die "fault expired before recovery was observed"
unblock || die "could not remove fault"
starter_recovered() {
    awk '
        match($0, /RECOVERY id=[0-9]+:[0-9]+:[A-Z][A-Z] phase=(connecting|recovered)/) {
            split(substr($0, RSTART, RLENGTH), fields, " ")
            if (fields[3] == "phase=connecting") attempts[fields[2]] = 1
            if (fields[3] == "phase=recovered" && fields[2] in attempts) success = 1
        }
        END { exit !success }
    ' "$work/starter.log"
}
wait_for 180 starter_recovered
wait_for 90 state_is AdGuard
same_exit primary_ip recovered || die "client did not return to AdGuard"
teardown || die "incomplete cleanup"
[[ ! -e $runtime/routing-owned ]] || die "local watchdog left routing state"
echo "Local live test passed"

if [[ $promote ]]; then
    install -o root -g root -m 0755 "$repo/vpn-failover.py" "$program"
    install -o root -g root -m 0644 "$repo/deploy/$unit" "$unitfile"
    systemd-analyze verify "$unitfile"
    systemctl daemon-reload
    promotion_pending=1
    systemctl start "$unit"
    wait_for 30 state_is AdGuard
    systemctl is-active --quiet "$unit"
    pilot_lan=$(ip -j -4 route get "$pilot_ip" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["dev"])')
    python3 - "$runtime/scope" "$pilot_ip" "$pilot_lan" <<'PYTHON'
import ipaddress
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    scope = json.load(file)
pilot = ipaddress.IPv4Address(sys.argv[2])
if scope["lan"] != sys.argv[3] or not any(pilot in ipaddress.IPv4Network(net) for net in scope["clients"]):
    sys.exit("installed watchdog scope excludes the pilot client")
PYTHON
    pilot_exit=$(pilot_exit_ip)
    [[ $pilot_exit == "$(primary_ip)" ]] || die "installed watchdog pilot did not exit via AdGuard"
    systemctl enable "$unit"
    systemctl is-enabled --quiet "$unit"
    promotion_pending=0
    echo "$unit active and enabled"
fi
