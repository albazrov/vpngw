#!/bin/bash
set -euo pipefail

if [[ ${EUID} -ne 0 ]]; then
  echo "Run as root: sudo bash /home/pi/app/vpngw/tools/pi-bot-deploy-commands.sh" >&2
  exit 1
fi

if [[ -z "${TG_TOKEN:-}" && ! -f /etc/vpngw-bot.env ]]; then
  echo "Set TG_TOKEN for a new install, or provide the existing /etc/vpngw-bot.env." >&2
  exit 1
fi

if [[ -n ${TG_TOKEN:-} && ! $TG_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
  echo "Invalid TG_TOKEN format." >&2
  exit 1
fi
for key in TG_ALLOWED_CHAT_IDS TG_ADMIN_CHAT_IDS; do
  if [[ -v "$key" && ! ${!key} =~ ^[0-9,[:blank:]]*$ ]]; then
    echo "Invalid $key format." >&2
    exit 1
  fi
done

CRON_CURRENT=$(mktemp /tmp/vpngw-root-crontab.XXXXXX)
CRON_UPDATED=$(mktemp /tmp/vpngw-root-crontab-updated.XXXXXX)
trap 'rm -f "$CRON_CURRENT" "$CRON_UPDATED"' EXIT
if crontab -l > "$CRON_CURRENT" 2>/dev/null; then
  awk '
    /^[[:space:]]*#/ { print; next }
    index($0, "/usr/local/bin/vpngw/") &&
    index($0, "| systemd-cat") &&
    !index($0, "2>&1 | systemd-cat") {
      sub(/\| systemd-cat/, "2>\\&1 | systemd-cat")
    }
    { print }
  ' "$CRON_CURRENT" > "$CRON_UPDATED"
  if ! awk '
    /^[[:space:]]*#/ { next }
    index($0, "/usr/local/bin/vpngw/") &&
    !index($0, "2>&1 | systemd-cat") { bad=1 }
    END { exit bad }
  ' "$CRON_UPDATED"; then
    echo "Each active vpngw cron entry must use 2>&1 | systemd-cat." >&2
    exit 1
  fi
  if ! cmp -s "$CRON_CURRENT" "$CRON_UPDATED"; then
    crontab "$CRON_UPDATED"
  fi
fi
rm -f "$CRON_CURRENT" "$CRON_UPDATED"
trap - EXIT

if ! id -u vpngw-bot >/dev/null 2>&1; then
  useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin vpngw-bot
fi
chmod 0711 /home/pi

install -d -o root -g root -m 0755 /usr/local/bin/vpngw /usr/local/libexec/vpngw
install -d -o root -g root -m 0755 /etc/tmpfiles.d
install -o root -g root -m 0644 /home/pi/app/vpngw/deploy/vpngw-tmpfiles.conf.example /etc/tmpfiles.d/vpngw.conf
systemd-tmpfiles --create /etc/tmpfiles.d/vpngw.conf
install -D -o root -g root -m 0644 /home/pi/app/vpngw/deploy/vpngw-telegram-queue /etc/cron.d/vpngw-telegram-queue

ROOT_SCRIPTS=(
  adguardvpn-starter.sh
  vpn-auth-helper.sh
  vpn-bypass-update.sh
  vpn-email-send.sh
  vpn-failover.py
  vpn-direct-host.sh
  vpn-functions.sh
  vpn-hourly-report.sh
  vpn-hw-check.sh
  vpn-loc-update.sh
  vpn-report.py
  vpn-v2fly-ru.py
  vpn-log-sync.sh
  vpn-tg-send.sh
)
for script in "${ROOT_SCRIPTS[@]}"; do
  install -o root -g root -m 0755 "/home/pi/app/vpngw/$script" "/usr/local/bin/vpngw/$script"
done

if [[ ! -f /etc/vpngw-speed-tests.conf ]]; then
  install -o root -g vpngw-bot -m 0640 /home/pi/app/vpngw/vpn-speed-tests.conf.example /etc/vpngw-speed-tests.conf
fi
chown root:vpngw-bot /etc/vpngw-speed-tests.conf
chmod 0640 /etc/vpngw-speed-tests.conf
install -o root -g root -m 0755 /home/pi/app/vpngw/vpn-bypass-update.sh /usr/local/libexec/vpngw/vpn-bypass-update.sh
install -o root -g root -m 0755 /home/pi/app/vpngw/tools/vpngw-root-switch.sh /usr/local/sbin/vpngw-root-switch
install -o root -g root -m 0440 /home/pi/app/vpngw/python_bot/systemd/vpngw-bot.sudoers /etc/sudoers.d/vpngw-bot
visudo -cf /etc/sudoers.d/vpngw-bot

install -d -o root -g root -m 0700 /etc/vpngw
install -d -o root -g root -m 0700 /dev/shm/vpn_stats

BOT_ENV=/etc/vpngw-bot.env
if [[ ! -f $BOT_ENV ]]; then
  bot_env=$(mktemp /etc/vpngw-bot.env.XXXXXX)
  trap 'rm -f -- "$bot_env"' EXIT
  cat > "$bot_env" <<EOF
TG_TOKEN="${TG_TOKEN}"
TG_ALLOWED_CHAT_IDS="${TG_ALLOWED_CHAT_IDS-123456789}"
TG_ADMIN_CHAT_IDS="${TG_ADMIN_CHAT_IDS-${TG_ALLOWED_CHAT_IDS-123456789}}"
VPNGW_CONFIG="/etc/vpngw-bot.conf"
VPNGW_FUNCTIONS="/usr/local/bin/vpngw/vpn-functions.sh"
VPNGW_SPEED_CONFIG="/etc/vpngw-speed-tests.conf"
VPNGW_SWITCH_BIN="/usr/local/sbin/vpngw-root-switch"
VPNGW_STATE_DB="/var/lib/vpngw/bot_state.db"
VPNGW_QUEUE_DB="/var/lib/vpngw/bot_queue.db"
EOF
elif [[ -n ${TG_TOKEN:-} || -v TG_ALLOWED_CHAT_IDS || -v TG_ADMIN_CHAT_IDS ]] ||
     ! grep -q '^VPNGW_SPEED_CONFIG=' "$BOT_ENV"; then
  bot_env=$(mktemp /etc/vpngw-bot.env.XXXXXX)
  trap 'rm -f -- "$bot_env"' EXIT
  cp -- "$BOT_ENV" "$bot_env"
  for key in TG_TOKEN TG_ALLOWED_CHAT_IDS TG_ADMIN_CHAT_IDS; do
    [[ -v "$key" ]] || continue
    [[ $key != TG_TOKEN || -n $TG_TOKEN ]] || continue
    sed -i "/^[[:blank:]]*${key}[[:blank:]]*=/d" "$bot_env"
    printf '\n%s="%s"\n' "$key" "${!key}" >> "$bot_env"
  done
  if ! grep -q '^VPNGW_SPEED_CONFIG=' "$bot_env"; then
    printf '\nVPNGW_SPEED_CONFIG="/etc/vpngw-speed-tests.conf"\n' >> "$bot_env"
  fi
fi
if [[ -v bot_env ]]; then
  chown root:vpngw-bot "$bot_env"
  chmod 0640 "$bot_env"
  mv -f -- "$bot_env" "$BOT_ENV"
  trap - EXIT
else
  chown root:vpngw-bot "$BOT_ENV"
  chmod 0640 "$BOT_ENV"
fi

install -o root -g root -m 0640 /dev/null /etc/vpngw-bot.conf
cat > /etc/vpngw-bot.conf <<'EOF'
# Safe bot config: read-only for bot user, no secrets.
MAIN_SH_DIR="/home/pi/app/vpngw"
VPN_IF="tun0"
ADG_BIN="/opt/adguardvpn_cli/adguardvpn-cli"
VPNGW_SWITCH_BIN="/usr/local/sbin/vpngw-root-switch"
SYSTEM_NAME="RPi4B"
STATS_DIR="/dev/shm/vpn_stats"
LOG_RAM="/dev/shm/vpn_stats/vpngw.log"
EOF
chown root:vpngw-bot /etc/vpngw-bot.conf
chmod 0640 /etc/vpngw-bot.conf
install -d -o vpngw-bot -g vpngw-bot -m 0750 /var/lib/vpngw
for database in /var/lib/vpngw/bot_state.db /var/lib/vpngw/bot_queue.db; do
  if [[ -f "$database" ]]; then
    chown vpngw-bot:vpngw-bot "$database"
    chmod 0640 "$database"
  fi
done

install -o root -g root -m 0644 /home/pi/app/vpngw/python_bot/systemd/vpngw-bot.service /etc/systemd/system/vpngw-bot.service
if systemctl cat vpn-tg-bot.service >/dev/null 2>&1; then
  systemctl disable --now vpn-tg-bot.service
  rm -f /etc/systemd/system/vpn-tg-bot.service \
    /etc/systemd/system/multi-user.target.wants/vpn-tg-bot.service
fi
rm -f /usr/local/bin/vpngw/vpn-tg-bot.sh
install -o root -g root -m 0644 /home/pi/app/vpngw/deploy/vpngw-{proxy-sample,v2fly-ru}.{service,timer} /etc/systemd/system/
install -o root -g root -m 0644 /home/pi/app/vpngw/deploy/vpngw-direct-host.nft /etc/vpngw/direct-host.nft
install -o root -g root -m 0644 /home/pi/app/vpngw/deploy/vpngw-direct-host.service /home/pi/app/vpngw/deploy/vpngw-direct-host-dns.{service,timer} /etc/systemd/system/
systemctl daemon-reload
systemctl enable vpngw-direct-host.service
systemctl restart vpngw-direct-host.service
if ! cmp -s /home/pi/app/vpngw/deploy/vpngw-direct-host.conf /etc/dnsmasq.d/vpngw-direct-host.conf; then
  dnsmasq --test --conf-file=/home/pi/app/vpngw/deploy/vpngw-direct-host.conf
  install -o root -g root -m 0644 /home/pi/app/vpngw/deploy/vpngw-direct-host.conf /etc/dnsmasq.d/
  systemctl restart dnsmasq.service
fi
systemctl enable --now vpngw-direct-host-dns.timer vpngw-proxy-sample.timer vpngw-v2fly-ru.timer
if systemctl is-active --quiet vpngw-failover.service; then
  systemctl try-restart vpngw-failover.service
fi
systemctl enable vpngw-bot.service
systemctl stop vpngw-bot.service 2>/dev/null || true
systemctl restart vpngw-bot.service
systemctl status vpngw-bot.service --no-pager -l --lines=25

printf '\n--- STATUS CHECK ---\n'
pgrep -a -f 'python -m vpngw_bot' || true
printf '\n--- SAFE FILES ---\n'
ls -l /etc/vpngw-bot.env /etc/vpngw-bot.conf
ls -l /etc/vpngw-speed-tests.conf
