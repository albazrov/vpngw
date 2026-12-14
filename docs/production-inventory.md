# Production inventory: Raspberry Pi 4B VPN gateway

## Scope and sensitivity

This inventory records production parameters supplied by the operator and implementation details found in repository scripts. It is not a live-system audit: OS version, permissions, running processes, routes, firewall state, Docker installation and mount status still require verification on the Raspberry Pi.

The network addresses below reveal internal topology. Confirm repository access/classification before publishing. No tokens, passwords, VPN credentials or device authorization URLs belong in this document. Do not copy the contents of `/etc/vpn-gw.conf` or `/etc/msmtprc` into Git, issues or logs.

Status labels: **Provided** means supplied but not independently verified; **Code-confirmed** means referenced by tracked source; **Verify on host** means inspect the live Pi.

## Current Python bot deployment (verified 2026-11-01)

The following bot/runtime values were checked on the Pi after the Python release deploy. Older collector snapshots and shell-bot observations below are historical and do not describe the current bot process.

| Item | Current observation |
| --- | --- |
| Unit | `vpngw-bot.service`, enabled and active |
| Entry point | `/home/pi/.venv/bin/python -m vpngw_bot` |
| Service user/group | `vpngw-bot:vpngw-bot` |
| Secret env | `/etc/vpngw-bot.env`, `root:vpngw-bot 0640` |
| Safe config | `/etc/vpngw-bot.conf`, `root:vpngw-bot 0640` |
| Speed config | `/etc/vpngw-speed-tests.conf`, `root:vpngw-bot 0640` |
| State databases | `/var/lib/vpngw/bot_state.db`, `/var/lib/vpngw/bot_queue.db`, `vpngw-bot:vpngw-bot 0640` |
| Stats runtime directory | `/dev/shm/vpn_stats`, `root:root 0700`; tmpfiles rule installed |
| Privileged switch | `/usr/local/sbin/vpngw-root-switch`; sudoers allows only `RO`, `DE`, and `FI` |
| VPN | AdGuard CLI reports `BUCHAREST` on `tun0`; bot reports `Bucharest (RO)` at 2026-11-01 20:41 MSK |
| Speed test | Cloudflare profile verified through the active tunnel; the 20:41 status check returned `14.86 Mbps` |

The Python process is the Telegram runtime; Bash remains for VPN, routing, recovery, and notification helpers.

## Host and deployment

| Item | Value | Status / note |
| --- | --- | --- |
| Hardware | Raspberry Pi 4B | Provided |
| OS/release/codename | Debian GNU/Linux 13 (`trixie`) | Collected 2026-10-31 21:55 MSK |
| Kernel and architecture | `Linux 6.12.75+rpt-rpi-v8 aarch64 GNU/Linux`, `arm64` | Collected 2026-10-31 |
| Production scripts directory (`MAIN_SH_DIR`) | `/usr/local/bin/vpngw` | Provided; used by root crontab |
| Production repository HEAD | `1f5eec1` | Historical collector snapshot from 2026-10-31; not the Python release SHA |
| Active bot/functions SHA-256 | Not captured | Exact installed/source hash comparison was not performed |
| Production config | `/etc/vpn-gw.conf` | Code-confirmed; sourced as Bash by scripts |
| AdGuard CLI (`ADG_BIN`) | `/opt/adguardvpn_cli/adguardvpn-cli` | Provided; starter also hardcodes this path in recovery |
| SMTP config path | `/etc/msmtprc` | Provided; script assigns this path after sourcing config |
| Test deployment directory | Not configured | Proposed separately as `/srv/vpngw-test/`; verify free space/ownership |
| Production release/rollback layout | Not documented by operator | Current active revision and backup method must be recorded before deployment |
| Docker Engine/Compose | Engine `29.4.3`, Compose `5.1.3` | Already installed and running Gitea; Docker is an active production workload |
| Existing Docker container | `gitea` (`gitea/gitea:latest`), running | Snapshot showed it running for about 38 hours; do not restart/prune Docker or alter daemon/network settings during test setup |
| External storage mount | `/dev/sda1`, ext4, `/mnt/external_data` | Snapshot showed about 54 GB available |
| Bot supervisor | `vpngw-bot.service` | Verified active 2026-11-01 |
| Bot unit file | `/etc/systemd/system/vpngw-bot.service` | Current Python service |
| Unit description/type | `VPN Gateway Python Telegram Bot` / `simple` | Current unit |
| Unit ordering | `After=network-online.target` | Current unit |
| ExecStart | `/home/pi/.venv/bin/python -m vpngw_bot` | Current Python entry point |
| Service user | `vpngw-bot` | Current unprivileged service account |
| Service group | `vpngw-bot` | Current unit |
| Restart policy | `on-failure`, `RestartSec=10` | Current unit |
| Effective start limit | Not checked for current unit | Inspect systemd properties if required |
| Enabled at boot | Yes | Provided (`enabled`; preset enabled) |
| Install target | `multi-user.target` | Current unit |

## Configuration inventory

### Paths and logs

| Setting | Value | Note |
| --- | --- | --- |
| `SYSTEM_NAME` | `RPi4` | Provided |
| `MAIN_SH_DIR` | `/usr/local/bin/vpngw` | Production scripts |
| `ADG_BIN` | `/opt/adguardvpn_cli/adguardvpn-cli` | CLI executable path |
| `LOG_RAM` | `/dev/shm/vpn_stats/vpn-live.log` | Volatile RAM log |
| `LOG_DISK` | `/mnt/external_data/vpn-gateway.log` | Persistent log target |
| `STATS_DIR` | `/dev/shm/vpn_stats` | Volatile counters/state |
| `IPSET_CACHE` | `/mnt/external_data/ru-zones.cache` | Persistent RU ranges cache |
| `LOC_CACHE_DISK` | `/mnt/external_data/adguard_locs.db` | Persistent location cache |
| `CACHE_FILE` | `/dev/shm/adguard_locs.cache` | RAM location cache |
| `MSMTP_CONF` | `/etc/msmtprc` | Listed twice in supplied config; see discrepancies |
| `MSMTP_ACC` | `default` | Account name, not a credential |
| `AUTH_TMP` | `/dev/shm/adguard_auth.tmp` | Volatile auth session output; do not copy to reports |
| `AUTH_FLAG` | `/dev/shm/vpn_stats/waiting_auth` | Auth wait marker |
| `LAST_URL_FILE` | `/dev/shm/last_auth_url.txt` | Sensitive short-lived device URL; never include contents in logs/backups |
| `LAST_SEND_TIME` | `/dev/shm/last_auth_time.txt` | Provided; no tracked consumer found |
| `TG_LAST_SEND_FILE` | `/dev/shm/vpn_stats/tg_last_report.txt` | Report timestamp state |
| `EM_LAST_SEND_FILE` | `/dev/shm/vpn_stats/em_last_report.txt` | Report timestamp state |
| `QUEUE_DIR` | `/dev/shm/tg_queue` | Telegram send queue |
| `OFFSET_FILE` | `/dev/shm/vpn_stats/tg_bot_offset.txt` | Telegram polling offset; volatile across reboot |

All `/dev/shm` files are volatile and may disappear on reboot. Historical collector snapshots found `/dev/shm/vpn_stats` at mode `777`; after the Python release deploy it is `root:root 0700`, with `/etc/tmpfiles.d/vpngw.conf` installed to recreate it on boot. A cold-boot verification is still pending.

### Collected file permissions

| Path | Owner:group | Mode | Status |
| --- | --- | --- | --- |
| `/etc/vpn-gw.conf` | `root:root` | `600` | Collected 2026-10-31 |
| `/etc/msmtprc` | `root:root` | `600` | Collected 2026-10-31 |
| `/usr/local/bin/vpngw/vpn-functions.sh` | `root:root` | `755` | Latest collector snapshot 2026-10-31 23:42; earlier snapshot was `pi:pi 755` |

### Network and routing

These internal addresses are operator-provided and not independently verified.

| Setting | Value | Purpose |
| --- | --- | --- |
| `NET_IF` | `eth0` | ISP/WAN interface |
| `VPN_IF` | `tun0` | VPN tunnel interface |
| `GATEWAY` | `192.168.3.1` | ISP-side gateway |
| `NET_IF_IP` | `192.168.3.2` | Provided host address; no tracked script consumer found |
| `LOCAL_NET` | `192.168.3.0/24` | Local network routing rules |
| `HOME_NET` | `192.168.1.0/24` | Home subnet exemption |
| `TABLE` | `no-vpn-ru` | Policy routing table |
| `MARK` | `0x371` | Firewall packet mark |
| `IPSET_NAME` | `updateru` | dnsmasq IPv4 set used by bypass rules |
| `RU_FEED_SET` | `vpngw_ru_feed` (default) | Dedicated IPdeny IPv4 prefix set, restored from cache on first run after boot and replaced on feed refresh |
| `IPSET_TIMEOUT` | `172800` seconds | Two days |
| `SOURCE_URL` | `https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone` | IP range feed |
| `CHECK_TARGETS` | `1.1.1.1`, `8.8.8.8`, `google.com`, `cloudflare.com` | Connectivity targets |
| Docker test subnet | Not allocated | Must be checked against all IPv4/IPv6/VPN routes before use |
| IPv6 routing/firewall policy | Not supplied | Verify on host; do not assume IPv4 policy covers IPv6 |

### VPN policy and monitoring

| Setting | Value | Note |
| --- | --- | --- |
| `TEMP_LIMIT` | `75` °C | CPU temperature threshold |
| `CHECK_PRIORITY` | `false` | Starter priority check flag |
| `ENABLE_SPEED_TEST` | `true` | No tracked script consumer found |
| `MIN_SPEED_KBPS` | `1500` | No tracked script consumer found |
| `PRIORITY_LOCS` | `LT`, `FI`, `PL`, `DE`, `NL` | Recovery order supplied |
| `EXCLUDE_LOCS` | `BR`, `RU`, `CN`, `IR`, `TR` | Excluded recovery locations |
| `LOC_CACHE_TTL` | `86400` seconds | One day |
| `AUTH_POLL_INTERVAL` / `AUTH_POLL_COUNT` | `5` seconds / `5` polls | Supplied values |
| `URL_TIME_VALID` | `1800` seconds | Auth link validity |

The supplied comment says auth monitoring performs 10 polls × 10 seconds. The supplied values are 5 polls × 5 seconds; the tracked helper sleeps between polls, giving about 20 seconds of sleep plus command overhead per invocation. Update the comment or values only after confirming intended behavior.

### Reports and credentials

| Setting | Value | Note |
| --- | --- | --- |
| `REPORT_TO_TG` / `REPORT_TG_INTERVAL` | `true` / `60` minutes | Hourly cron aligns with this interval |
| `REPORT_TO_EMAIL` / `REPORT_EMAIL_INTERVAL` | `true` / `30` minutes | Cron invokes report hourly, so effective scheduled cadence is at most once per hour |
| AdGuard CLI update notice | Checked during each sent Telegram hourly report | Available-version output is sent as a separate Telegram message; up-to-date/no-update output is ignored |
| `TG_TOKEN` | Not recorded | Secret; verify presence/permission without printing |
| `TG_CHAT_ID` | Not recorded | Access-control identifier; verify securely |
| SMTP password/credentials | Not recorded | Secret; inspect only metadata and service access |
| Email sender/recipients | Not copied here | `vpn-email-send.sh` supplies recipient arguments in source; compare with operational requirements |

## Root crontab

The following was supplied as output of `sudo crontab -l`; `MAILTO=""` disables cron mail. These entries therefore run as root unless the crontab is later changed.

| Schedule | Command | Purpose / note |
| --- | --- | --- |
| Every minute | `/usr/local/bin/vpngw/adguardvpn-starter.sh \| systemd-cat -t STARTER` | VPN check/recovery; starter uses nonblocking lock. Overlapping cron launches exit rather than wait. |
| Every 10 minutes | `/usr/local/bin/vpngw/vpn-log-sync.sh \| systemd-cat -t LOG-SYNC` | Append RAM log to persistent storage |
| Every hour, minute 0 | `/usr/local/bin/vpngw/vpn-hourly-report.sh \| systemd-cat -t HOURLY-REPORT` | Reports; email interval config is 30 minutes but schedule is hourly |
| Every 15 minutes | `/usr/local/bin/vpngw/vpn-bypass-update.sh \| systemd-cat -t BYPASS-UPDATE` | Routing/IP set infrastructure check; script has nonblocking lock |
| At reboot, after 45 seconds | `sleep 45 && /usr/local/bin/vpngw/adguardvpn-starter.sh reboot_event \| systemd-cat -t STARTER` | Recovery after boot |
| Daily at 03:00 | `/usr/local/bin/vpngw/vpn-loc-update.sh \| systemd-cat -t LOC-UPDATE` | Refresh location cache |
| Daily at 02:00 | `/usr/local/bin/vpngw/vpn-bypass-update.sh force \| systemd-cat -t BYPASS-UPDATE` | Force IP feed refresh; waits for an active bypass update to finish |

The Telegram bot is not listed in this crontab; it is supervised by `vpngw-bot.service`. Manual bot reconnects and minute-by-minute starter recovery share `/dev/shm/vpn_stats/vpn-switch.lock`; the competing operation fails explicitly while a switch is in progress.

## Operational concurrency controls

| Control | Purpose | Current state |
| --- | --- | --- |
| VPN switch contention | Manual bot switch and starter recovery could call `connect` concurrently | Current deployment uses one shared nonblocking lock |
| Log transfer contention | Log sync and hourly report both copied/truncated the RAM log | Only `vpn-log-sync.sh` drains the log; writers and drainer use `vpn-log.lock` |

The Python release reads `TG_TOKEN` from `/etc/vpngw-bot.env`. Never copy token values into this inventory, logs, PRs or support messages.

Avoid `systemctl status <pid>` and `ps ... args` until token rotation and deployed argv-safe code are verified. Use explicitly selected non-secret unit properties; inspect unit contents locally and redact any `Environment`, URL or credential values before sharing.

## Implementation findings and discrepancies

- Tracked scripts source `/etc/vpn-gw.conf`; it is executable shell code, so ownership and write permissions are code-integrity controls as well as secret protection.
- Collector measured `/etc/vpn-gw.conf` and `/etc/msmtprc` as `root:root 600`; this limits direct reads but does not prove credentials were not previously exposed through process argv.
- `vpn-tg-send.sh` reads `TG_TOKEN` for system notifications; actual values are intentionally absent.
- `vpngw-bot.service` runs the Python bot as `vpngw-bot`; VPN switching is delegated to a narrow root helper.
- A collector snapshot (2026-10-31 23:42) reports `vpn-functions.sh` as `root:root 755`. F-14 remains open until parent-directory modes and all root-cron scripts are checked and the deployment is tied to a clean approved source SHA.
- Source `vpn-functions.sh` now routes Telegram requests through `telegram_api_curl`, which supplies the URL via a config file descriptor instead of curl argv; regression tests cover all bot endpoints and process argv/environment. The latest production report (23:42, before this fix) still found the token in one process. Rotate the exposed credential, deploy the code, then recollect; source changes alone do not prove production remediation.
- Root scripts fail closed unless `/dev/shm/vpn_stats` is a real `root:root 0700` directory. The current deploy installs and applies [the tmpfiles rule](../deploy/vpngw-tmpfiles.conf.example); host mode was verified as `0700` on 2026-11-01. A cold-boot check remains outstanding.
- Latest collector health snapshot: bot unit `active`, configured VPN interface `tun0` present, `net.ipv4.ip_forward=1`. This is not a full client-routing/connectivity smoke test.
- `vpn-email-send.sh` assigns `MSMTP_CONF="/etc/msmtprc"` and `MSMTP_ACC="default"` after sourcing the common config, overriding alternatives configured there. `MSMTP_CONF` is also duplicated in the supplied config.
- `NET_IF_IP`, `ENABLE_SPEED_TEST`, `MIN_SPEED_KBPS` and `LAST_SEND_TIME` had no tracked consumers in the inspected scripts. Check local/untracked consumers before removing them.
- `vpn-bypass-update.sh` changes IP forwarding, policy routing, iptables and ipset. Installing/running Docker on this router needs a separate reviewed maintenance plan.
- `.gitignore` excludes `*.conf`, `*.env` and `config.sh`; still check Git history/status before assuming no secret was ever committed.
- Docker Engine `29.4.3` and Compose `5.1.3` are installed; a Gitea container was running during collection. Treat Docker daemon changes/cleanup as production changes and use a separate host for test Docker workloads.

## Host facts to complete

Do not put secret values in this section.

- Hostname / OS release / architecture: `pi4b` / Debian 13 `trixie` / `arm64` (collected 2026-10-31)
- Kernel: `Linux 6.12.75+rpt-rpi-v8 aarch64 GNU/Linux`
- `/etc/vpn-gw.conf` owner:mode: `root:root 600`
- `/etc/msmtprc` owner:mode: `root:root 600`
- `vpngw-bot.service`: `vpngw-bot:vpngw-bot`, enabled/active on 2026-11-01, `Restart=on-failure`, `RestartSec=10`
- Telegram token rotated after argv exposure; date/reference (no token value): `________________`
- Bot argv no longer contains Telegram token: latest **pre-fix** collection was **YES, one process** at 2026-10-31 23:42 MSK; post-deploy check pending
- Bot/functions files: latest snapshot `root:root 755`; parent directory and all root-executed scripts still need permission audit
- `/dev/shm/vpn_stats`: `root:root 0700` verified 2026-11-01; tmpfiles installed; cold-boot test pending
- Cron checked against current root crontab on date: `________________`
- `/mnt/external_data`: `/dev/sda1`, ext4, about 54 GB free in snapshot
- Docker Engine/Compose: `29.4.3` / `5.1.3`; Gitea container running
- Current production commit SHA: `1f5eec1` (short SHA)
- Source checkout at collection: `6cb2721`, **dirty**; fake CLI test was **NOT RUN**
- A `vpn-functions.sh` backup was observed at `/usr/local/bin/vpngw/vpn-functions.sh.pre-0.1.20261031T203711Z`; presence of the file does not prove rollback was tested
- Latest smoke results: bot service active, `tun0` present, IPv4 forwarding `1`; production reconnect and rollback tests not run
- IPv4/IPv6 route and firewall baseline stored at restricted path: `________________`
- Inventory verified by / date: `________________`

## Safe verification commands

Run from an authorized local/admin session. Do not print or store config contents or secrets.

### Automated collector

The repository includes [collect-production-inventory.sh](../tools/collect-production-inventory.sh). It reads an allowlist of non-secret values from `/etc/vpn-gw.conf`, reports selected systemd properties without `ExecStart`/environment, prints process names without arguments, checks configured Telegram tokens in process argv (yes/no and count only), and collects routing/firewall/Docker metadata. It reports Git HEAD and SHA-256 checksums for the installed/source service unit and functions file; the Git HEAD is not treated as proof of what is deployed. The fake CLI test is run only when the source checkout is clean.

Run only a reviewed copy from a trusted commit on the Pi. The collector sources `/etc/vpn-gw.conf`, so it executes that file as root just like the production scripts. It writes two files, both mode `0600`, and refuses to overwrite either existing output:

- `/root/vpngw-production-inventory-update-<UTC timestamp>.md` — ready-to-review values for the blank fields in this document; process arguments and cron command arguments are omitted.
- `/root/vpngw-production-inventory-update-<UTC timestamp>-private-details.txt` — detailed routing/firewall/Docker snapshots and sanitized crontab; contains sensitive internal topology and stays outside Git.

Do not commit either raw output or paste it into chat. Review locally and transfer only approved, redacted facts from the Markdown report into this inventory. Keep the private details file at mode `0600` in `/root` and remove it securely according to local policy when no longer needed.

```bash
sudo bash tools/collect-production-inventory.sh
```

Optional absolute paths for the report and private details can be supplied as the first and second arguments; both must remain root-only and outside the repository. Never add raw config contents, process argv, tokens, passwords, auth URLs or unredacted unit files to either output or Git.

The collector intentionally does not print `ExecStart`, unit environment, process arguments or secret values. For extra unit settings, inspect the unit locally and record only the selected non-secret properties; redact before sharing.

```bash
hostnamectl
uname -a
cat /etc/os-release
dpkg --print-architecture
sudo stat -c '%U:%G %a %n' /etc/vpn-gw.conf /etc/msmtprc
sudo crontab -l
sudo find /usr/local/bin/vpngw -maxdepth 1 -type f -printf '%M %u:%g %p\n'
sudo systemctl show vpngw-bot.service \
  -p FragmentPath -p LoadState -p UnitFileState -p ActiveState -p SubState \
  -p MainPID -p ExecMainStartTimestamp -p User -p Group -p Restart -p NRestarts
sudo systemctl list-timers --all
ps -eo user,pid,ppid,lstart,comm | grep -E '[v]pngw-bot|[a]dguardvpn-cli|[a]dguardvpn-starter|[c]url'
```

Do not add `ExecStart`, `Environment`, full command-line arguments or raw unit contents to shared output; these may disclose credentials. Check `/dev/shm/vpn_stats` existence/permissions without printing file contents. For the routing/firewall baseline, follow [the Raspberry Pi Docker setup guide](raspberry-pi-4b-docker-test-server-setup.md).
