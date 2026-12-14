#!/bin/bash

# version 20260528_01

# RPi4B 
# vpn-functions.sh

# Используются переменные из vpn-gw.conf

# Библиотека общих функций для управления VPN

acquire_vpn_switch_lock() {
    local lock_file

    ensure_stats_dir || {
        printf 'Unsafe or missing stats directory: %s (expected root:root 0700)\n' \
            "${STATS_DIR:-unset}" >&2
        return 1
    }

    lock_file="$STATS_DIR/vpn-switch.lock"
    exec 8>"$lock_file" || {
        printf 'Unable to open VPN switch lock: %s\n' "$lock_file" >&2
        return 1
    }
    if ! flock -n 8; then
        printf 'VPN switch already in progress\n' >&2
        return 75
    fi
}

run_adguard_connect() {
    local location="${1:-}"
    local connect_status

    if [ -z "$location" ]; then
        return 2
    fi

    if [ -z "${ADG_BIN:-}" ] || ! command -v "$ADG_BIN" >/dev/null 2>&1; then
        return 127
    fi

    if [ "$(id -u)" -ne 0 ] && [ -n "${VPNGW_SWITCH_BIN:-}" ]; then
        if ! command -v "$VPNGW_SWITCH_BIN" >/dev/null 2>&1 || ! command -v sudo >/dev/null 2>&1; then
            return 127
        fi
        sudo -n -- "$VPNGW_SWITCH_BIN" "$location"
        return $?
    fi

    acquire_vpn_switch_lock || return $?

    if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
        sudo -n -- "$ADG_BIN" connect -l "$location" >/dev/null 2>&1
        connect_status=$?
    else
        "$ADG_BIN" connect -l "$location" >/dev/null 2>&1
        connect_status=$?
    fi
    exec 8>&-
    return "$connect_status"
}

telegram_api_curl() {
    local endpoint="${1:-}"
    shift || return 2

    case "$endpoint" in
        getMe|getUpdates|sendMessage|answerCallbackQuery) ;;
        *) return 2 ;;
    esac

    if [[ ! "${TG_TOKEN:-}" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        return 78
    fi

    export -n TG_TOKEN 2>/dev/null || true
    local state=""
    local -a route=()
    if [[ -r /run/vpngw-failover/status ]]; then
        IFS='|' read -r state _ < /run/vpngw-failover/status || :
        case "${state% }" in
            Mihomo|blocked|'AdGuard (checking)')
                route=(--noproxy '' --proxy http://127.0.0.1:7897) ;;
        esac
    fi
    curl -q -4 "${route[@]}" --config <(printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TG_TOKEN" "$endpoint") "$@"
}

extract_adguard_update_notice() {
    local line clean_line

    while IFS= read -r line; do
        clean_line=$(printf '%s\n' "$line" |
            sed -E $'s/\x1b\\[[0-9;]*[[:alpha:]]//g; s/\r$//; s/^[[:space:]]+//; s/[[:space:]]+$//')
        [[ -n "$clean_line" ]] || continue
        if printf '%s\n' "$clean_line" |
            grep -qiE 'new.*version.*available|version.*available|update.*available|available.*update|нов.*верс.*доступ|доступн.*обновлен|обновлен.*доступн'; then
            if printf '%s\n' "$clean_line" |
                grep -qiE '^((no (new )?(version|update).*)|(.*(version|update) (is )?not available[.: ]*)|(up[- ]to[- ]date.*)|(обновлен.*не.*доступн.*)|(не.*доступн.*обновлен.*)|(обновлен(ий нет|ия нет).*)|(нет .*обновлен.*))$'; then
                continue
            fi
            printf '%s\n' "$clean_line"
            return 0
        fi
    done
    return 1
}

ensure_private_directory() {
    local directory="${1:-}"
    local expected_owner="${2:-}"
    local expected_group="${3:-}"
    local expected_mode="${4:-}"
    local actual

    if [[ -z "$directory" || -z "$expected_owner" || -z "$expected_group" || -z "$expected_mode" ]]; then
        return 2
    fi
    if [[ ! -d "$directory" || -L "$directory" ]]; then
        return 1
    fi

    actual=$(stat -c '%u:%g:%a' -- "$directory") || return 1
    [[ "$actual" == "$expected_owner:$expected_group:$expected_mode" ]]
}

ensure_stats_dir() {
    if [[ "${STATS_DIR:-}" != "/dev/shm/vpn_stats" ]]; then
        return 2
    fi
    ensure_private_directory "$STATS_DIR" 0 0 700
}

check_vpn_connectivity() {
    local interface="$1"
    local attempts="${VPNGW_CONNECTIVITY_ATTEMPTS:-2}"
    local delay="${VPNGW_CONNECTIVITY_DELAY:-2}"
    local attempt target http_code

    if [ -z "$interface" ]; then
        echo "[ERROR] Интерфейс не указан в функции check_vpn_connectivity" >&2
        return 2
    fi
    if [[ ! "$attempts" =~ ^[1-9][0-9]?$ || ! "$delay" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        echo "[ERROR] Invalid connectivity retry settings" >&2
        return 2
    fi

    local -a targets
    if [ "${#CHECK_TARGETS[@]}" -eq 0 ]; then
        echo "[WARNING] Список CHECK_TARGETS пуст или не задан. Используем хост по умолчанию." >&2
        targets=("1.1.1.1" "8.8.8.8")
    else
        targets=("${CHECK_TARGETS[@]}")
    fi

    for ((attempt=1; attempt<=attempts; attempt++)); do
        if ! ip link show dev "$interface" 2>/dev/null | grep -q '<[^>]*UP[^>]*>'; then
            (( attempt < attempts )) && sleep "$delay"
            continue
        fi

        for target in "${targets[@]}"; do
            if http_code=$(curl -q -4 -fsS --proxy '' --interface "if!$interface" \
                --connect-timeout 2 --max-time 3 \
                -o /dev/null -w '%{http_code}' "https://$target" 2>/dev/null) &&
                [[ "$http_code" =~ ^[23][0-9][0-9]$ ]]; then
                return 0
            fi
        done
        if (( attempt < attempts )); then
            sleep "$delay"
        fi
    done

    return 1
}

check_wan_connectivity() {
    local interface="${1:-${NET_IF:-}}"
    local attempts="${VPNGW_CONNECTIVITY_ATTEMPTS:-2}"
    local delay="${VPNGW_CONNECTIVITY_DELAY:-2}"
    local attempt target http_code

    if [[ -z "$interface" || ! "$attempts" =~ ^[1-9][0-9]?$ ||
          ! "$delay" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        return 2
    fi

    local -a targets
    if [ "${#CHECK_TARGETS[@]}" -eq 0 ]; then
        targets=("1.1.1.1" "8.8.8.8")
    else
        targets=("${CHECK_TARGETS[@]}")
    fi

    for ((attempt=1; attempt<=attempts; attempt++)); do
        if ip link show dev "$interface" 2>/dev/null | grep -q '<[^>]*UP[^>]*>'; then
            for target in "${targets[@]}"; do
                if ping -4 -c 1 -W 2 -I "$interface" "$target" >/dev/null 2>&1; then
                    return 0
                fi
                http_code=$(curl -q -4 -sS --proxy '' --interface "if!$interface" \
                    --connect-timeout 3 --max-time 7 \
                    -o /dev/null -w '%{http_code}' "https://$target" 2>/dev/null || true)
                if [[ "$http_code" =~ ^[1-5][0-9][0-9]$ ]]; then
                    return 0
                fi
            done
        fi
        (( attempt < attempts )) && sleep "$delay"
    done
    return 1
}

connectivity_status_allows_recovery() {
    local status="${1:-}"
    local priority_check="${2:-false}"

    [[ "$status" -eq 20 ]] || {
        [[ "$status" -eq 0 && "$priority_check" == true ]]
    }
}


# ПРОВЕРКА СКОРОСТИ КАНАЛА 

list_vpn_speed_tests() {
    local config_file="${VPNGW_SPEED_CONFIG:-$(dirname -- "${BASH_SOURCE[0]}")/vpn-speed-tests.conf}"
    local -a VPN_SPEED_TEST_IDS=()
    local -A VPN_SPEED_TEST_NAMES=()
    local -A VPN_SPEED_TEST_URLS=()
    local -A VPN_SPEED_TEST_CONNECT_TIMEOUT=()
    local -A VPN_SPEED_TEST_MAX_TIME=()

    if [ ! -r "$config_file" ]; then
        echo "Speed test config is not readable: $config_file" >&2
        return 1
    fi
    # shellcheck disable=SC1090
    source "$config_file"

    local profile profile_url connect_timeout max_time
    for profile in "${VPN_SPEED_TEST_IDS[@]}"; do
        profile_url="${VPN_SPEED_TEST_URLS[$profile]:-}"
        connect_timeout="${VPN_SPEED_TEST_CONNECT_TIMEOUT[$profile]:-6}"
        max_time="${VPN_SPEED_TEST_MAX_TIME[$profile]:-20}"
        if [[ "$profile" =~ ^[a-zA-Z0-9_-]+$ ]] &&
            [ -n "${VPN_SPEED_TEST_NAMES[$profile]:-}" ] &&
            [[ "$profile_url" == https://* ]] &&
            [[ "$connect_timeout" =~ ^[1-9][0-9]?$ ]] &&
            [[ "$max_time" =~ ^[1-9][0-9]{0,2}$ ]] &&
            (( connect_timeout <= 60 && max_time <= 120 )); then
            printf '%s|%s\n' "$profile" "${VPN_SPEED_TEST_NAMES[$profile]}"
        fi
    done
}

get_vpn_download_speed() {
    local interface="$1"
    local profile="${2:-}"
    local override_url="${3:-}"
    local override_connect_timeout="${4:-}"
    local override_max_time="${5:-}"
    local resolve_host="${6:-}"
    local resolve_ip="${7:-}"
    
    # 1. Защита от пустого интерфейса
    if [ -z "$interface" ]; then
        echo "0"
        return 2
    fi

    local test_url connect_timeout max_time
    if [ -n "$override_url" ]; then
        test_url="$override_url"
        connect_timeout="$override_connect_timeout"
        max_time="$override_max_time"
    else
        local config_file="${VPNGW_SPEED_CONFIG:-$(dirname -- "${BASH_SOURCE[0]}")/vpn-speed-tests.conf}"
        local -a VPN_SPEED_TEST_IDS=()
        local -A VPN_SPEED_TEST_NAMES=()
        local -A VPN_SPEED_TEST_URLS=()
        local -A VPN_SPEED_TEST_CONNECT_TIMEOUT=()
        local -A VPN_SPEED_TEST_MAX_TIME=()

        if [ ! -r "$config_file" ]; then
            echo "0"
            return 1
        fi
        # shellcheck disable=SC1090
        source "$config_file"

        if [ -z "$profile" ]; then
            profile="${VPN_SPEED_TEST_IDS[0]:-}"
        fi
        if [[ ! "$profile" =~ ^[a-zA-Z0-9_-]+$ ]] || [ -z "${VPN_SPEED_TEST_URLS[$profile]:-}" ]; then
            echo "0"
            return 1
        fi

        test_url="${VPN_SPEED_TEST_URLS[$profile]}"
        connect_timeout="${VPN_SPEED_TEST_CONNECT_TIMEOUT[$profile]:-6}"
        max_time="${VPN_SPEED_TEST_MAX_TIME[$profile]:-20}"
    fi
    if [[ "$test_url" != https://* ]] || [[ ! "$connect_timeout" =~ ^[1-9][0-9]?$ ]] ||
        [[ ! "$max_time" =~ ^[1-9][0-9]{0,2}$ ]] || (( connect_timeout > 60 || max_time > 120 )); then
        echo "0"
        return 1
    fi

    # 3. Делаем замер скорости через curl
    # -w "%{speed_download}" возвращает среднюю скорость в байтах в секунду
    # Таймауты и URL берутся из отдельного root-owned конфигурационного файла

    local -a curl_args=(-q -fsS --globoff -4 --proto '=https' --connect-timeout "$connect_timeout" --max-time "$max_time")
    case "${VPNGW_MEASURE_ROUTE:-AdGuard}" in
        Mihomo) curl_args+=(--noproxy '' --proxy socks5://127.0.0.1:7897) ;;
        AdGuard) curl_args+=(--proxy '' --interface "if!$interface") ;;
        *) return 1 ;;
    esac
    if [ -n "$resolve_host" ] && [ -n "$resolve_ip" ]; then
        curl_args+=(--resolve "$resolve_host:443:$resolve_ip")
    fi
    local stats rc=0
    stats=$(LC_ALL=C curl "${curl_args[@]}" -o /dev/null \
        -w '%{speed_download} %{http_code} %{size_download} %{time_total}' "$test_url") || rc=$?
    # A time-limited sample is usable once enough of a successful response arrived.
    LC_ALL=C awk -v rc="$rc" '
        NF == 4 && $2 ~ /^2[0-9][0-9]$/ && $1 > 0 && $3 > 0 &&
            (rc == 0 || (rc == 28 && $3 >= 65536 && $4 >= 1)) {
                printf "%.2f", $1 * 8 / 1000000; ok=1
            }
        END { exit !ok }
    ' <<< "$stats"
}

check_geo() {
    local interface="${1:-}" mode="${2:-country}"
    [[ -n "$interface" ]] || return 1
    local -a args=(-q -4fsS --connect-timeout 3 --max-time 8)
    case "${VPNGW_MEASURE_ROUTE:-AdGuard}" in
        Mihomo) args+=(--noproxy '' --proxy socks5://127.0.0.1:7897) ;;
        AdGuard) args+=(--proxy '' --interface "if!$interface") ;;
        *) return 1 ;;
    esac
    local url response parsed country city address label
    local -a reports=()
    for url in https://ipwho.is/ https://ipinfo.io/json; do
        response=$(curl "${args[@]}" "$url") || continue
        parsed=$(python3 -c '
import ipaddress, json, re, sys
try:
    d = json.load(sys.stdin)
    code = d.get("country_code") or d.get("country")
    if d.get("success") is False or not re.fullmatch("[A-Z]{2}", code or ""):
        sys.exit(1)
    city = " ".join(str(d.get("city") or "").replace("|", " ").split())
    print(code, city, ipaddress.IPv4Address(d["ip"]), sep="|")
except (ValueError, KeyError, TypeError):
    sys.exit(1)
' <<< "$response") || continue
        IFS='|' read -r country city address <<< "$parsed"
        case "$mode" in
            country) printf '%s\n' "$country"; return 0 ;;
            detail) printf '%s|%s\n' "$country" "$city"; return 0 ;;
            exit) printf '%s|%s\n' "$country" "$address"; return 0 ;;
            report)
                if [[ $url == https://ipwho.is/ ]]; then label=IPWho; else label=IPinfo; fi
                reports+=("$label: ${city:+$city }($country), $address")
                ;;
            *) return 2 ;;
        esac
    done
    if (( ! ${#reports[@]} )); then
        [[ $mode == report ]] || return 1
        local trace
        trace=$(curl "${args[@]}" https://1.1.1.1/cdn-cgi/trace) || return 1
        python3 -c '
import ipaddress, sys
fields = dict(line.rstrip().split("=", 1) for line in sys.stdin if "=" in line)
try:
    print("Cloudflare:", ipaddress.IPv4Address(fields["ip"]), fields.get("loc", ""))
except (KeyError, ValueError):
    sys.exit(1)
' <<< "$trace"
        return
    fi
    printf '%s' "${reports[0]}"
    if (( ${#reports[@]} > 1 )); then printf '; %s' "${reports[1]}"; fi
    printf '\n'
}


# Read the last completed probe cycle without running another download.
get_vpn_watchdog_report() {
    local state file=/run/vpngw-failover/checks age modified
    state=$(systemctl is-active vpngw-failover.service 2>/dev/null) || :
    if [[ $state != active ]]; then
        printf 'Сторож: %s. Маршрут не подтверждён.\n' "${state:-состояние неизвестно}"
    elif modified=$(stat -c %Y "$file" 2>/dev/null); then
        age=$(( $(date +%s) - modified ))
        if (( age >= 0 && age <= 45 )); then
            printf 'Сторож: работает\n'
            cat "$file" || printf 'Результат проверки недоступен\n'
        else
            printf 'Сторож: работает, данные проверки устарели. Маршрут не подтверждён.\n'
        fi
    else
        printf 'Сторож: работает, ожидается результат проверки.\n'
    fi
}

# --- СИСТЕМНЫЕ ФУНКЦИИ (Будут доступны везде) ---

# Универсальное логирование
log_message() {
    local msg="$1"
    local tag="${2:-SYSTEM}" # Если второй параметр не передан, будет [SYSTEM]
    local log_fd

    if ! ensure_stats_dir; then
        printf 'Unsafe or missing stats directory: %s (expected root:root 0700)\n' "${STATS_DIR:-unset}" >&2
        return 1
    fi
    
    # Раскрашиваем тег в зависимости от его имени (для удобства чтения)
    local tag_color="$CLR_CYN"
    [[ "$tag" == "BYPASS" ]] && tag_color="$CLR_GRN"
    [[ "$tag" == "STARTER" ]] && tag_color="$CLR_YLW"
    [[ "$tag" == "MONITOR" ]] && tag_color="$CLR_RED"

    exec {log_fd}>"$STATS_DIR/vpn-log.lock" || return 1
    flock "$log_fd" || return 1
    if ! printf '%b\n' "$(date '+%Y-%m-%d %H:%M:%S') - ${tag_color}[$tag]${CLR_RST} $msg" >> "$LOG_RAM"; then
        exec {log_fd}>&-
        return 1
    fi
    exec {log_fd}>&-
}

flush_vpn_log() {
    local log_fd log_size

    if ! ensure_stats_dir; then
        printf 'Unsafe or missing stats directory: %s (expected root:root 0700)\n' "${STATS_DIR:-unset}" >&2
        return 1
    fi
    if [[ -z "${LOG_RAM:-}" || -z "${LOG_DISK:-}" ]]; then
        printf 'LOG_RAM and LOG_DISK must be configured\n' >&2
        return 1
    fi

    exec {log_fd}>"$STATS_DIR/vpn-log.lock" || return 1
    flock "$log_fd" || return 1
    if [[ -s "$LOG_RAM" ]]; then
        if ! cat "$LOG_RAM" >> "$LOG_DISK" || ! : > "$LOG_RAM"; then
            exec {log_fd}>&-
            return 1
        fi
        log_size=$(stat -c%s "$LOG_DISK") || {
            exec {log_fd}>&-
            return 1
        }
        if (( log_size > 2097152 )); then
            if ! mv -f "$LOG_DISK" "${LOG_DISK}.1" || ! : > "$LOG_DISK"; then
                exec {log_fd}>&-
                return 1
            fi
        fi
    fi
    exec {log_fd}>&-
}

# --- СТАТИСТИКА И УВЕДОМЛЕНИЯ ---

inc_stat() {
    local file="$STATS_DIR/$1"
    ensure_stats_dir || return $?
    local val
    val=$(cat "$file" 2>/dev/null || echo 0)
    echo $((val + 1)) > "$file"
}

send_alert() {
    local type="$1" # CRITICAL / INFO
    local msg="$2"
    local icon="ℹ️"
    [[ "$type" == "CRITICAL" ]] && icon="⚠️"
    debug_log "send tg message: $icon [$type] $msg"
    send_tg "$icon [-$SYSTEM_NAME-] [$type] $msg"
}


check_state_change() {
    local state_name="$1"
    local current_val="$2"
    local alert_msg_ok="$3"
    local alert_msg_fail="$4"
    local state_file="$STATS_DIR/last_$state_name"
    
    local old_val
    old_val=$(cat "$state_file" 2>/dev/null || echo 1)
    
    if [[ "$old_val" == "1" && "$current_val" == "0" ]]; then
        [ -n "$alert_msg_fail" ] && send_alert "CRITICAL" "$alert_msg_fail"
    elif [[ "$old_val" == "0" && "$current_val" == "1" ]]; then
        # Отправляем только если сообщение не пустое
        [ -n "$alert_msg_ok" ] && send_alert "INFO" "$alert_msg_ok"
    fi
    echo "$current_val" > "$state_file"
}

# Универсальная отправка в ТГ (через внешний скрипт)
# Мы НЕ прописываем здесь curl, чтобы избежать зацикливания, 
# а просто указываем путь к исполнителю.
send_tg() {
    if [ -f "$MAIN_SH_DIR/vpn-tg-send.sh" ]; then
        "$MAIN_SH_DIR/vpn-tg-send.sh" "$1"
    else
        log_message "[ERROR] vpn-tg-send.sh not found!" "[TG-SEND]" 
    fi
}

check_hw_health() {
    local tag="${1:-SYSTEM}"
    local cpu_temp
    cpu_temp=$("$MAIN_SH_DIR/vpn-hw-check.sh")
    local limit=${TEMP_LIMIT:-75}

    # Если температура 0 или пустая — значит ошибка чтения
    if [ "$cpu_temp" -le 0 ]; then return 0; fi

    local t_state=1
    [ "$cpu_temp" -ge "$limit" ] && t_state=0
    
    # Используем вашу функцию смены состояний
    check_state_change "temp" "$t_state" "Температура стабилизировалась ($cpu_temp°C)" "ПЕРЕГРЕВ ЦП: $cpu_temp°C!" "$tag"
}

check_temp_health() {
    # 1. Получаем температуру и очищаем от всего, кроме цифр
    
    local cpu_temp
    cpu_temp=$("$MAIN_SH_DIR/vpn-hw-check.sh")
    
    # 2. Берем лимит из конфига или ставим 75 по умолчанию
    local limit=${TEMP_LIMIT:-75}
    debug_log "[DEBUG] CPU temp: $cpu_temp | Limit: $limit"

    # 3. Проверка на валидность данных перед сравнением
    if [[ -z "$cpu_temp" || ! "$cpu_temp" =~ ^[0-9]+$ ]]; then
        debug_log "${CLR_RED}!! ERROR !! Invalid temperature value: '$cpu_temp'${CLR_RST}"
        return 0
    fi

    local t_state=1
    if [ "$cpu_temp" -ge "$limit" ]; then 
        t_state=0
        debug_log "${CLR_RED}!! ALERT !! Temperature OVER limit!${CLR_RST}"
    else
        debug_log "!! OK !! Temperature is within limits."
    fi
    
    check_state_change "temp" "$t_state" "Температура стабилизировалась ($cpu_temp°C)" "ПЕРЕГРЕВ ЦП: $cpu_temp°C!"
}

