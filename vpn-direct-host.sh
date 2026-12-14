#!/bin/bash
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
mark=0x56504703

# The WAN gateway and route are maintained by vpn-bypass-update.sh. A missing
# WAN route must terminate the lookup before AdGuard's catch-all table.
ensure_rule() {
    local family=$1 priority=$2 expected=$3 current
    shift 3
    current=$(ip "$family" -N rule show pref "$priority" | awk '{$1=""; sub(/^ +/, ""); print}')
    if [[ -z $current ]]; then
        ip "$family" rule add pref "$priority" fwmark "$mark" "$@"
    elif [[ $current != "from all fwmark $mark $expected" ]]; then
        echo "Conflicting $family policy rule at priority $priority: $current" >&2
        return 1
    fi
}
for family in -4 -6; do
    table=100
    [[ $family == -4 ]] || table=254
    ensure_rule "$family" 98 "lookup $table" lookup "$table"
    # ip -N prints the numeric RTN_UNREACHABLE type (7).
    ensure_rule "$family" 99 7 unreachable
done
# nft merges existing named sets and retains the addresses already learned by DNS.
# Flush only the chains so reapplying the service never duplicates packet rules.
{
    if nft list table inet vpngw_direct_host >/dev/null 2>&1; then
        for chain in prerouting output postrouting; do
            echo "flush chain inet vpngw_direct_host $chain"
        done
    fi
    cat /etc/vpngw/direct-host.nft
} | nft -f -
