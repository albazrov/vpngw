import importlib.util
import subprocess
import tempfile
import socket
import time
from pathlib import Path
spec=importlib.util.spec_from_file_location('failover','vpn-failover.py')
m=importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

def ip(*a):
    return m.run('ip',*a)

client_code = """
import socket, sys
input()
addr=('198.51.100.10', 443)
for socktype in (socket.SOCK_STREAM,socket.SOCK_DGRAM):
 s=socket.socket(type=socktype)
 s.settimeout(4)
 s.connect(addr)
 s.send(b'via-transparent-proxy')
 assert s.recv(64)==b'ok'
"""

with tempfile.TemporaryDirectory() as work:
    m.RUNTIME=Path(work)
    m.OWNED=Path(work)/'owned'
    m.LISTENER_OWNED=Path(work)/'listener'
    client=subprocess.Popen(['unshare','--net','python3','-c',client_code],stdin=subprocess.PIPE)
    r=m.Routing('eth0',[m.ipaddress.IPv4Network('192.168.3.0/24')],'0x371',0)
    try:
        # Wait until unshare has actually entered its child netns.
        for _ in range(100):
            if Path(f'/proc/{client.pid}/ns/net').readlink()!=Path('/proc/self/ns/net').readlink():
                break
            time.sleep(.02)
        ip('link','add','eth0','type','veth','peer','name','client0','netns',str(client.pid))
        ip('link','set','lo','up')
        ip('addr','add','192.168.3.2/24','dev','eth0')
        ip('link','set','eth0','up')
        m.run('nsenter','-t',str(client.pid),'-n','sh','-ec',
              'ip addr add 192.168.3.10/24 dev client0; ip link set client0 up; ip route add default via 192.168.3.2')
        ip('-4','route','add','default','dev','lo','table','100')
        r.setup((0, 27015))
        transport_destination = "203.0.113.1"
        ip("-4", "route", "add", f"{transport_destination}/32", "dev", "lo")
        lookup = ("ip", "-N", "-4", "route", "get", transport_destination,
                  "uid", "0", "ipproto", "udp", "dport")
        assert "table 100" in m.run(*lookup, "27015").stdout
        ip("-4", "route", "del", "default", "dev", "lo", "table", "100")
        unavailable = m.run(*lookup, "27015", check=False)
        assert unavailable.returncode and "unreachable" in unavailable.stderr
        assert "table 100" not in m.run(*lookup, "27016").stdout
        ip("-4", "route", "add", "default", "dev", "lo", "table", "100")
        # Observe the actual outgoing frame on the peer, including during detection.
        m.run("sysctl", "-qw", "net.ipv4.ip_forward=1")
        def egress_pair(device, peer, metric):
            ip("link", "add", device, "type", "veth", "peer", "name", peer)
            for name in (device, peer):
                ip("link", "set", name, "up")
            ip("route", "add", "198.51.100.10/32", "dev", device, "metric", str(metric))
            mac = m.run("ip", "-j", "link", "show", peer)
            ip("neigh", "replace", "198.51.100.10", "lladdr",
               m.json.loads(mac.stdout)[0]["address"], "nud", "permanent", "dev", device)

        def emits_probe(peer):
            with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0800)) as capture:
                capture.bind((peer, 0))
                capture.settimeout(1)
                m.run("nsenter", "-t", str(client.pid), "-n", "python3", "-c",
                      "import socket; socket.socket(type=socket.SOCK_DGRAM).sendto("
                      "b'failover-route-check', ('198.51.100.10',443))")
                try:
                    while True:
                        if b"failover-route-check" in capture.recv(2048):
                            return True
                except TimeoutError:
                    return False

        egress_pair("wan0", "wanpeer", 100)
        egress_pair("tun0", "tunpeer", 10)
        r.apply(False, False)
        assert emits_probe("tunpeer"), "healthy traffic must pass through AdGuard"
        # The named WAN exception must also survive manual proxy and blocked mode.
        m.run("nft", "-f", "deploy/vpngw-direct-host.nft")
        ip("addr", "add", "198.51.100.2/32", "dev", "wan0")
        ip("route", "add", "198.51.100.10/32", "dev", "wan0", "table", "100")
        ip("rule", "add", "pref", "98", "fwmark", "0x56504703", "lookup", "100")
        m.run("nft", "add", "element", "inet", "vpngw_direct_host", "direct4", "{ 198.51.100.10 }")
        for dns_wan, fallback, forced in [(False, False, False), (True, True, True), (True, False, True)]:
            r.apply(dns_wan, fallback, forced)
            assert emits_probe("wanpeer"), "direct host failed to reach WAN"
        m.run("nft", "delete", "table", "inet", "vpngw_direct_host")
        ip("route", "del", "198.51.100.10/32", "dev", "wan0", "table", "100")
        r.apply(False, False)
        ip("link", "del", "tun0")
        assert not emits_probe("wanpeer"), "traffic escaped before failover detection"
        r.apply(True, False)
        for protocol in ("udp", "tcp"):
            result = ip("-N", "route", "get", "8.8.8.8", "uid", "0", "ipproto", protocol,
                        "dport", "53")
            assert "table 100" in result.stdout, result.stdout
        assert not emits_probe("wanpeer"), "traffic escaped while both paths were down"
        egress_pair("tun0", "tunpeer", 10)
        health = m.Health(10, 25)
        health.update(False, 10, 0)
        health.update(True, 11, 10)
        backup = health.select_backup(healthy=True, ready=False)
        r.apply(health.outage, backup)
        for priority, *_ in m.dns_rules(0):
            assert not ip("rule", "show", "pref", priority).stdout
        assert emits_probe("tunpeer"), "usable primary must resume immediately"
        r.apply(True,True)
        with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
            for s in (tcp,udp):
                s.setsockopt(socket.SOL_IP,19,1) # IP_TRANSPARENT
                s.settimeout(5)
                s.bind(('127.0.0.1',m.TPROXY_PORT))
            tcp.listen()
            client.stdin.write(b'\n')
            client.stdin.flush()
            conn,_=tcp.accept()
            with conn:
                assert conn.recv(64)==b'via-transparent-proxy'
                conn.sendall(b'ok')
            body,peer=udp.recvfrom(64)
            assert body==b'via-transparent-proxy'
            with socket.socket(type=socket.SOCK_DGRAM) as reply:
                reply.setsockopt(socket.SOL_IP,19,1)
                reply.bind(('198.51.100.10',443))
                reply.sendto(b'ok',peer)
        assert client.wait(timeout=5)==0
        print('TCP and UDP traffic reached transparent listeners from an isolated LAN client')
    finally:
        if client.poll() is None:
            client.kill()
            client.wait()
        m.cleanup('/nonexistent')
