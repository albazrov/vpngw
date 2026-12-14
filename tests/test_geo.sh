#!/usr/bin/env bash
set -eu
# shellcheck source=vpn-functions.sh
source "$(dirname "$0")/../vpn-functions.sh"

curl() {
    case "$*" in
        *https://ipwho.is/*)
            [[ ${FIRST_DOWN:-0} == 0 ]] || return 22
            printf '%s' '{"ip":"192.0.2.1","success":true,"country_code":"LT","city":"Vilnius"}' ;;
        *https://ipinfo.io/json*)
            printf '%s' '{"ip":"192.0.2.1","country":"PL","city":"Warsaw"}' ;;
        *) return 1 ;;
    esac
}
[[ $(check_geo tun0 report) == 'IPWho: Vilnius (LT), 192.0.2.1; IPinfo: Warsaw (PL), 192.0.2.1' ]]
[[ $(FIRST_DOWN=1 check_geo tun0 exit) == 'PL|192.0.2.1' ]]
if VPNGW_MEASURE_ROUTE=blocked check_geo tun0; then exit 1; fi
