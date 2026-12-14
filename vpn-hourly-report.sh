#!/bin/bash

# version 20260528_01

# RPi4B 
# vpn-hourly-report.sh

# 1. Подключаем основной конфигурационный файл
CONF_FILE="/etc/vpn-gw.conf"
if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
else
    echo "Ошибка: Конфигурационный файл $CONF_FILE не найден!" >&2
    exit 1
fi

# 2. Динамически подключаем библиотеку функций, используя переменную пути из конфига
FUNCTIONS_LIB="$MAIN_SH_DIR/vpn-functions.sh"
if [ -f "$FUNCTIONS_LIB" ]; then
    # shellcheck disable=SC1090
    source "$FUNCTIONS_LIB"
else
    echo "Ошибка: Библиотека функций $FUNCTIONS_LIB не найдена!" >&2
    exit 1
fi

if ! ensure_stats_dir; then
    printf 'Unsafe or missing stats directory: %s (expected root:root 0700)\n' "$STATS_DIR" >&2
    exit 1
fi

NOW_SEC=$(date +%s)

if [[ ${1:-} == --sample-proxy ]]; then
    targets=("${CHECK_TARGETS[@]}")
    if (( ${#targets[@]} == 0 )); then
        targets=(1.1.1.1 8.8.8.8)
    fi
    healthy=0
    speed=-
    for target in "${targets[@]:0:2}"; do
        if curl -q -4fsS --noproxy '' --proxy socks5://127.0.0.1:7897 \
            --connect-timeout 2 --max-time 3 -o /dev/null "https://$target"; then
            healthy=1
            speed=$(VPNGW_MEASURE_ROUTE=Mihomo get_vpn_download_speed "$VPN_IF" "" \
                "${VPNGW_PROXY_SAMPLE_URL:-https://speed.cloudflare.com/__down?bytes=1048576}" 2 5) || speed=-
            break
        fi
    done
    printf '%s %s %s\n' "$NOW_SEC" "$healthy" "$speed" \
        >> "$STATS_DIR/report-proxy.$((NOW_SEC / 3600))"
    exit $?
fi

REPORT_FORMATTER="$(dirname -- "${BASH_SOURCE[0]}")/vpn-report.py"
python3 "$REPORT_FORMATTER" --prune "$STATS_DIR" "$NOW_SEC" "${REPORT_TG_INTERVAL:-60}" ||
    log_message "WARNING: Could not prune report history." "REPORT"

# Функция проверки индивидуальных интервалов времени отправки
should_send() {
    local enabled="$1"
    local interval_min="$2"
    local label_file="$3"

    [ "$enabled" != "true" ] && return 1
    [ ! -f "$label_file" ] && return 0  # Если файла-метки нет — шлем сразу

    local last_send
    last_send=$(cat "$label_file" 2>/dev/null || echo 0)
    local elapsed_min=$(( NOW_SEC / 60 - last_send / 60 ))

    if [ "$elapsed_min" -ge "$interval_min" ]; then
        return 0
    fi
    return 1
}

# 1. Сбор системных данных
DATE_NOW=$(date "+%d.%m.%Y")
TIME_NOW=$(date "+%H:%M")
TIME_RANGE="$(date -d '1 hour ago' '+%H:00') - $(date '+%H:00')"

# --- ВСТРОЕННЫЙ ВАШ НАДЕЖНЫЙ БЛОК ГЕО-ДАННЫХ ---
if GEO_RAW=$(check_geo "$VPN_IF" exit); then
    IFS='|' read -r CUR_ISO CUR_IP <<< "$GEO_RAW"
else
    CUR_IP="unknown"
    CUR_ISO="??"
fi
# -----------------------------------------------

# Сбор параметров RAM
MEM_INFO=$(free -m | grep Mem)
MEM_TOTAL=$(echo "$MEM_INFO" | awk '{print $2}')
MEM_FREE=$(echo "$MEM_INFO" | awk '{print $7}')
MEM_PCT=$(( 100 * MEM_FREE / MEM_TOTAL ))

# Сбор параметров Диска
DISK_INFO=$(df -h "$LOG_DISK" | tail -1)
DISK_FREE=$(echo "$DISK_INFO" | awk '{print $4}')
DISK_PCT=$(echo "$DISK_INFO" | awk '{print $5}' | tr -d '%')
DISK_PCT_FREE=$(( 100 - DISK_PCT ))

# Статистика и инфраструктура
IPSET_COUNT=$(LC_ALL=C sudo ipset list "${RU_FEED_SET:-vpngw_ru_feed}" -terse 2>/dev/null |
    awk '/^Number of entries:/ {print $4}')
IPSET_COUNT=${IPSET_COUNT:-н/д}
CACHE_COUNT=$(awk 'NF && !seen[$1]++ {count++} END {print count+0}' "$IPSET_CACHE" 2>/dev/null) || CACHE_COUNT=н/д

CHECKS=$(cat "$STATS_DIR/cnt_checks" 2>/dev/null || echo 0)
SUCCESS=$(cat "$STATS_DIR/cnt_success" 2>/dev/null || echo 0)
RECON=$(cat "$STATS_DIR/cnt_recon" 2>/dev/null || echo 0)
CPU_TEMP=$("$MAIN_SH_DIR/vpn-hw-check.sh" 2>/dev/null || echo "??")
UPTIME=$(uptime -p | sed 's/up //')

# Анализ состояния авторизации
if [ -f "$AUTH_FLAG" ]; then
    ELAPSED=$(( $(date +%s) - $(stat -c %Y "$AUTH_FLAG") ))
    REMAINING=$(( (1800 - ELAPSED) / 60 ))
    [ "$REMAINING" -lt 0 ] && REMAINING=0
    AUTH_STATE="⏳ Ожидание (истечет через ${REMAINING} мин)"
else
    AUTH_STATE="✅ OK"
fi

# === 2. БЛОК ОТПРАВКИ В TELEGRAM ===
if should_send "$REPORT_TO_TG" "$REPORT_TG_INTERVAL" "$TG_LAST_SEND_FILE"; then
    if REPORT=$(python3 "$REPORT_FORMATTER" \
        "$STATS_DIR" "$NOW_SEC" "$REPORT_TG_INTERVAL" "$SYSTEM_NAME" "$CUR_IP" "$CUR_ISO" \
        "$AUTH_STATE" "$CPU_TEMP" "$MEM_FREE" "$MEM_PCT" "$DISK_FREE" "$DISK_PCT_FREE" "$IPSET_COUNT" "$CACHE_COUNT"); then
        send_tg "$REPORT"
        echo "$NOW_SEC" > "$TG_LAST_SEND_FILE"
        log_message "Telegram report submitted (Interval: ${REPORT_TG_INTERVAL}m)" "REPORT"
    else
        log_message "ERROR: Could not format Telegram report." "REPORT"
    fi

    ADG_STATUS_OUTPUT=$(timeout 15s "$ADG_BIN" status 2>&1 || true)
    if ADG_UPDATE_NOTICE=$(printf '%s\n' "$ADG_STATUS_OUTPUT" | extract_adguard_update_notice); then
        if send_tg "⬆️ *[$SYSTEM_NAME]* AdGuard VPN CLI сообщает о доступном обновлении:

$ADG_UPDATE_NOTICE"; then
            log_message "AdGuard VPN CLI update notification submitted." "REPORT"
        else
            log_message "ERROR: AdGuard VPN CLI update notification could not be sent; it may still be queued." "REPORT"
        fi
    fi
fi

# === 3. БЛОК ОТПРАВКИ НА EMAIL ===
if should_send "$REPORT_TO_EMAIL" "$REPORT_EMAIL_INTERVAL" "$EM_LAST_SEND_FILE"; then
    EMAIL_SUBJECT="[ REPORT ] Накопительный отчет шлюза $SYSTEM_NAME за $REPORT_EMAIL_INTERVAL мин"
    
    # Формируем чистый текст для почты без Markdown-звезд
    EMAIL_REPORT="Сводный отчет о работе VPN шлюза ($SYSTEM_NAME)
------------------------------------
📅 Дата: $DATE_NOW | Время: $TIME_NOW | Период: $TIME_RANGE
🌐 Текущий VPN IP: $CUR_IP ($CUR_ISO)
⏱ Аптайм системы: $UPTIME
------------------------------------
🔑 Статус аккаунта: $AUTH_STATE
✅ Всего проверок в базе: $SUCCESS / $CHECKS
🔄 Переподключений за период: $RECON
🌡 Температура CPU: $CPU_TEMP°C
🇷🇺 Объем базы RU-IP: $IPSET_COUNT подсетей в работе · $CACHE_COUNT в кэше
🧠 Свободная RAM: $MEM_FREE МБ ($MEM_PCT%)
💾 Свободно на Flash: $DISK_FREE ($DISK_PCT_FREE%)"

    if "$MAIN_SH_DIR/vpn-email-send.sh" "$EMAIL_SUBJECT" "$EMAIL_REPORT"; then
        echo "$NOW_SEC" > "$EM_LAST_SEND_FILE"
        log_message "Accumulated report successfully sent to Email (Interval: ${REPORT_EMAIL_INTERVAL}m)" "REPORT"
        
        # СБРОС СЧЕТЧИКОВ СТАТИСТИКИ (Происходит строго при успешной отправке накопительного Email-отчета)
        echo 0 > "$STATS_DIR/cnt_checks"
        echo 0 > "$STATS_DIR/cnt_success"
        echo 0 > "$STATS_DIR/cnt_recon"
        echo 0 > "$STATS_DIR/current_try_count"
    fi
fi

# RAM-лог переносится только vpn-log-sync.sh под общим lock.
