"""Install V2Fly's compiled category-ru as a dnsmasq IPv4 bypass list."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

RELEASE = "https://github.com/v2fly/domain-list-community/releases/latest/download"
ASSET = "dlc.dat_plain.yml"
CONFIG = Path("/etc/dnsmasq.d/vpngw-v2fly-ru.conf")
LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")


def render(feed, ipset):
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,31}", ipset):
        raise ValueError("invalid ipset name")
    # Read only the published category block. The upstream exporter emits one
    # quoted scalar per rule and an explicit length for each compiled list.
    block = re.search(r'^  - name: "category-ru"\n(.*?)(?=^  - name: |\Z)',
                      feed, re.MULTILINE | re.DOTALL)
    if not block:
        raise ValueError("missing V2Fly category-ru")
    header, rules, *records = block[1].strip("\n").splitlines()
    count = re.fullmatch(r"    length: ([1-9][0-9]*)", header)
    if not count or rules != "    rules:" or len(records) != int(count[1]):
        raise ValueError("incomplete V2Fly category-ru")
    names = set()
    for record in records:
        if not record.startswith('      - "'):
            raise ValueError("invalid rule entry")
        kind, host, *attrs = json.loads(record[8:]).split(":")
        if kind not in {"domain", "full"} or any(not a.startswith("@") for a in attrs):
            raise ValueError(f"unsupported V2Fly rule: {record}")
        host = host.encode("idna").decode("ascii").lower()
        if len(host) > 253 or not all(LABEL.fullmatch(label) for label in host.split(".")):
            raise ValueError(f"invalid DNS name: {host}")
        names.add(host)
    return "".join(f"ipset=/{host}/{ipset}\n" for host in sorted(names)).encode()


def fetch(directory, interface):
    for name in (ASSET + ".sha256sum", ASSET):
        subprocess.run(["curl", "-q", "-4fsSL", "--proto", "=https", "--proto-redir", "=https",
                        "--proxy", "", "--interface", f"if!{interface}", "--connect-timeout", "6",
                        "--max-time", "75", "--max-filesize", str(16 << 20),
                        "-o", directory / name, f"{RELEASE}/{name}"], check=True)
    data = (directory / ASSET).read_bytes()
    checksum = (directory / (ASSET + ".sha256sum")).read_text().split()
    if checksum != [hashlib.sha256(data).hexdigest(), ASSET]:
        raise ValueError("V2Fly release checksum mismatch")
    return data.decode("utf-8")


def publish(config, content, run=subprocess.run):
    previous = config.read_bytes() if config.exists() else None
    if previous == content:
        return
    # dnsmasq ignores hidden directories. Keep staging on the target filesystem.
    with tempfile.TemporaryDirectory(prefix=".vpngw-", dir=config.parent) as temp:
        candidate = Path(temp) / "candidate"
        candidate.write_bytes(content)
        candidate.chmod(0o644)
        run(["dnsmasq", "--test", f"--conf-file={candidate}"], check=True)
        backup = Path(temp) / "previous"
        if previous is not None:
            os.link(config, backup)
        candidate.replace(config)
        try:
            run(["systemctl", "restart", "dnsmasq.service"], check=True)
        except (OSError, subprocess.CalledProcessError):
            if previous is None:
                config.unlink()
            else:
                backup.replace(config)
            run(["systemctl", "restart", "dnsmasq.service"], check=True)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("interface")
    parser.add_argument("ipset")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        content = render(fetch(Path(work), args.interface), args.ipset)
    publish(CONFIG, content)
    print(f"V2Fly category-ru: {len(content.splitlines())} DNS rules")
