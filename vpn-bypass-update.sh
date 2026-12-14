#!/bin/bash

# version 20260528_01

# RPi4B
# vpn-bypass-update.sh


# --- ВНУТРЕННИЕ ФУНКЦИИ ---
# функция log_message определена в "vpn-functions.sh"
debug_log() { $DEBUG && log_message "DEBUG: $1" "BYPASS"; }

setup_infrastructure() {
    debug_log "Checking system infrastructure..." "BYPASS"
    
    ensure_stats_dir || {
        printf 'Unsafe or missing stats directory: %s (expected root:root 0700)\n' "$STATS_DIR" >&2
        return 1
    }


    # 1. IP Forwarding (Используем полный путь для надежности в CRON)
    # Форвардинг теперь жестко привязан к 1
    CURRENT_VAL=$(/usr/sbin/sysctl -n net.ipv4.ip_forward | tr -d '[:space:]')
    if [ "$CURRENT_VAL" != "1" ]; then
        debug_log "[FIX] Enabling IP Forwarding..." "BYPASS"
        sudo /usr/sbin/sysctl -w net.ipv4.ip_forward=1 >/dev/null
    fi

    # 2. проход локального трафика мимо всех VPN таблиц
    ip rule show | grep -q "20:" || sudo ip rule add to "$HOME_NET" lookup main priority 20
    ip rule show | grep -q "22:" || sudo ip rule add to "$LOCAL_NET" lookup main priority 22


    # 3. Таблицы и маршруты
    [ -d /etc/iproute2 ] || sudo mkdir -p /etc/iproute2
    # Создаем rt_tables если его нет (merged-usr way)
    if [ ! -f /etc/iproute2/rt_tables ]; then
       echo -e "255\tlocal\n254\tmain\n253\tdefault\n0\tunspec" | sudo tee /etc/iproute2/rt_tables >/dev/null
    fi
    
    # Регистрируем имя таблицы
    if ! grep -q "$TABLE" /etc/iproute2/rt_tables; then
        echo "100 $TABLE" | sudo tee -a /etc/iproute2/rt_tables >/dev/null
    fi

    # ПРОВЕРКА И ДОБАВЛЕНИЕ МАРШРУТА (используем replace для надежности)
    if ! ip route show table "$TABLE" | grep -q "default"; then
        debug_log "[FIX] Adding default route to table $TABLE (100)..." "BYPASS"
        sudo ip route add default via "$GATEWAY" dev "$NET_IF" table "$TABLE"
    else
        # На случай если шлюз изменился, обновляем его
        sudo ip route replace default via "$GATEWAY" dev "$NET_IF" table "$TABLE"
    fi


    # 4. IPSet (Добавлен таймаут и -exist)
    sudo ipset create "$IPSET_NAME" hash:net maxelem 300000 timeout "$IPSET_TIMEOUT" -exist || return 1
    sudo ipset create "$RU_FEED_SET" hash:net maxelem 300000 -exist || return 1


    # 5. Policy Routing Rule
    if ! ip rule show priority 100 | grep -q "$TABLE"; then
        sudo ip rule add fwmark "$MARK" lookup "$TABLE" priority 100
    fi

    # 6. IPTABLES (Mangle)
    # Исключения для локального трафика в цепочках
    sudo iptables -t mangle -C PREROUTING -d "$HOME_NET" -j RETURN 2>/dev/null || sudo iptables -t mangle -I PREROUTING -d "$HOME_NET" -j RETURN
    sudo iptables -t mangle -C OUTPUT -d "$HOME_NET" -j RETURN 2>/dev/null || sudo iptables -t mangle -I OUTPUT -d "$HOME_NET" -j RETURN
    
    # Маркировка RU трафика
    local set_name chain port
    for set_name in "$IPSET_NAME" "$RU_FEED_SET"; do
        for chain in PREROUTING OUTPUT; do
            sudo iptables -t mangle -C "$chain" -m set --match-set "$set_name" dst -j MARK --set-mark "$MARK" 2>/dev/null ||
                sudo iptables -t mangle -A "$chain" -m set --match-set "$set_name" dst -j MARK --set-mark "$MARK" || return 1
        done
        sudo iptables -t nat -C POSTROUTING -o "$NET_IF" -m set --match-set "$set_name" dst -j MASQUERADE 2>/dev/null ||
            sudo iptables -t nat -I POSTROUTING -o "$NET_IF" -m set --match-set "$set_name" dst -j MASQUERADE || return 1
    done

    for port in 587 465; do
        sudo iptables -t mangle -C OUTPUT -p tcp --dport "$port" -j MARK --set-mark "$MARK" 2>/dev/null ||
            sudo iptables -t mangle -A OUTPUT -p tcp --dport "$port" -j MARK --set-mark "$MARK" || return 1
    done

    # TCPMSS Clamping (важно для MTU в туннелях)
    sudo iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
        sudo iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

    # 7. IPTABLES (Filter/NAT)
    sudo iptables -C FORWARD -s "$LOCAL_NET" -j ACCEPT 2>/dev/null || sudo iptables -A FORWARD -s "$LOCAL_NET" -j ACCEPT
    sudo iptables -C FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || sudo iptables -A FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT

    # Masquerade (VPN) - применяется только если туннель поднят
    if ip link show "$VPN_IF" > /dev/null 2>&1; then
        sudo iptables -t nat -C POSTROUTING -o "$VPN_IF" -j MASQUERADE 2>/dev/null || \
            sudo iptables -t nat -A POSTROUTING -o "$VPN_IF" -j MASQUERADE
    else
        debug_log "[WARN] $VPN_IF not found, skipping VPN NAT." "BYPASS"
    fi
}

# Validate before touching the live set. ipset swap keeps readers on a complete set.
replace_ranges() (
    set -o pipefail
    local source=$1 cache=${2:-} staging="vpngw_tmp_${BASHPID}"
    sudo ipset create "$staging" hash:net maxelem 300000 || exit 1
    trap 'sudo ipset destroy "$staging"' EXIT
    python3 - "$source" "$staging" <<'PYNET' | sudo ipset restore || exit 1
import ipaddress
import sys

seen = set()
with open(sys.argv[1], encoding="ascii") as ranges:
    for line in ranges:
        value = line.strip()
        if not value:
            continue
        if "/" not in value:
            raise ValueError("expected IPv4 CIDR")
        network = ipaddress.IPv4Network(value)
        if network.prefixlen == 0:
            raise ValueError("unexpected default route")
        if network not in seen:
            print("add", sys.argv[2], network)
            seen.add(network)
if not seen:
    raise ValueError("empty IPv4 range list")
PYNET
    sudo ipset swap "$staging" "$RU_FEED_SET" || exit 1
    if [[ -n $cache ]] && ! mv -fT -- "$source" "$cache"; then
        if ! sudo ipset swap "$staging" "$RU_FEED_SET"; then
            # Keep the previous set available if the kernel also rejects rollback.
            trap - EXIT
            debug_log "CRITICAL: Could not roll back $RU_FEED_SET. Previous ranges are in $staging."
        fi
        exit 2
    fi
)

update_ips() {
    local download
    if download=$(mktemp -- "${IPSET_CACHE}.XXXXXX"); then
        if timeout 60s curl -q -4 -fsSL --proxy '' --interface "if!$NET_IF" "$SOURCE_URL" -o "$download"; then
            if replace_ranges "$download" "$IPSET_CACHE"; then
                debug_log "IP ranges and cache updated." "BYPASS"
                return 0
            elif [[ $? -eq 2 ]]; then
                rm -f -- "$download"
                debug_log "ERROR: Could not commit IP range cache." "BYPASS"
                return 1
            fi
        fi
        rm -f -- "$download"
    fi

    # 2. Если скачать не удалось — проверяем память
    debug_log "ERROR: Download failed. Checking alternatives..." "BYPASS"
    local current_entries
    current_entries=$(sudo ipset list "$RU_FEED_SET" | grep "Number of entries" | awk '{print $4}' || echo 0)

    if [ "$current_entries" -gt 0 ]; then
        debug_log "Alternative: Keeping $current_entries entries already present in RAM." "BYPASS"
        send_tg "[$SYSTEM_NAME] ⚠️ Не удалось обновить RU-IP. Использую текущую базу из памяти ($current_entries записей)."
        return 0
    fi

    # 3. Если в памяти пусто — проверяем кэш на флешке
    debug_log "Alternative: RAM is empty. Checking disk cache at $IPSET_CACHE..." "BYPASS"
    if [[ -f $IPSET_CACHE ]] && replace_ranges "$IPSET_CACHE"; then
        local cache_count cache_date
        cache_count=$(grep -c '/' "$IPSET_CACHE")
        cache_date=$(date -r "$IPSET_CACHE" "+%d.%m.%Y %H:%M")
        debug_log "Alternative success: Loaded $cache_count ranges from disk cache (dated $cache_date)." "BYPASS"
        send_tg "[$SYSTEM_NAME] ‼️ База не скачана. Загружен кэш с флешки от $cache_date ($cache_count записей)."
        return 0
    fi

    debug_log "CRITICAL: No usable download, RAM data, or disk cache." "BYPASS"
    send_tg "[$SYSTEM_NAME] 🆘 КРИТИЧЕСКАЯ ОШИБКА: База RU-IP недоступна!"
    return 1
}


refresh_ranges() {
    local mode=$1 initialized="$STATS_DIR/ru-feed.initialized" entries
    entries=$(LC_ALL=C sudo ipset list "$RU_FEED_SET" -terse | awk '/^Number of entries:/ {print $4}')
    [[ $entries =~ ^[0-9]+$ ]] || return 1
    if [[ ! -f $initialized || $entries == 0 ]]; then
        if [[ -f $IPSET_CACHE ]] && replace_ranges "$IPSET_CACHE"; then
            debug_log "Restored RU ranges from disk cache."
        else
            update_ips || return 1
            touch "$initialized"
            return $?
        fi
        touch "$initialized" || return 1
    fi
    if [[ $mode == force ]]; then
        update_ips
    fi
}

main() {
    # --- ПОДКЛЮЧЕНИЕ ПЕРЕМЕННЫХ И ДОПОЛНИТЕЛЬНЫЕ ФУНКЦИИ ---
    CONF_FILE="/etc/vpn-gw.conf"

    if [ -f "$CONF_FILE" ]; then
        # shellcheck disable=SC1090
        source "$CONF_FILE"
    else
        echo "[ERROR] Config file $CONF_FILE not found!" >&2
        exit 1
    fi

    # Динамически подключаем библиотеку функций, используя переменную пути из конфига
    FUNCTIONS_LIB="${VPNGW_FUNCTIONS:-$MAIN_SH_DIR/vpn-functions.sh}"
    if [ -f "$FUNCTIONS_LIB" ]; then
        # shellcheck disable=SC1090
        source "$FUNCTIONS_LIB"
    else
        echo "Ошибка: Библиотека функций $FUNCTIONS_LIB не найдена!" >&2
        exit 1
    fi
    # ___ ___ ___ ___ ___ ___ ___ ___ ___ ___ ___ ___ ___ ___

    if ! ensure_stats_dir; then
        printf 'Unsafe or missing stats directory: %s (expected root:root 0700)\n' "$STATS_DIR" >&2
        exit 1
    fi

    # Локальные переменные для защиты от запуска нескольких копий
    export PATH="/usr/local/sbin:/usr/sbin:/sbin:$PATH"
    RU_FEED_SET=${RU_FEED_SET:-vpngw_ru_feed}
    if [[ $RU_FEED_SET == "$IPSET_NAME" ]]; then
        echo "RU_FEED_SET must differ from the dnsmasq set" >&2
        return 1
    fi
    LOCK_FILE="/dev/shm/vpn-bypass-update.lock"
    DEBUG=true

    # --- БЛОКИРОВКА ПАРАЛЛЕЛЬНОГО ЗАПУСКА ---
    exec 9>"$LOCK_FILE"
    if [[ ${1:-} == force ]]; then
        flock -x 9 || return 1
    elif ! flock -n 9; then
        log_message "Skip: script already running." "BYPASS"
        exit 0
    fi

    # --- ИСПОЛНЕНИЕ ---
    if ! setup_infrastructure; then
        debug_log "ERROR: Infrastructure setup failed."
        exit 1
    fi

    refresh_ranges "${1:-}"

}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
