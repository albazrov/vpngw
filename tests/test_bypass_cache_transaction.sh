#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=vpn-bypass-update.sh
source "$ROOT_DIR/vpn-bypass-update.sh"

TEST_DIR=$(mktemp -d)
trap 'rm -rf -- "$TEST_DIR"' EXIT
IPSET_NAME=dns
RU_FEED_SET=live
IPSET_TIMEOUT=90
NET_IF=eth-test
SOURCE_URL=https://example.invalid/ranges
SYSTEM_NAME="test"
old_range=192.0.2.0/24
new_range=198.51.100.0/24
shopt -s nullglob

debug_log() { :; }
send_tg() { printf '%s\n' "$1" >> "$case_dir/alerts"; }
timeout() {
    [[ $2 == curl && ${*: -2:1} == -o ]] || return 1
    printf '%s\n' "$download_content" > "${!#}"
}
mv() {
    [[ $fail_rename == 0 ]] && command mv "$@"
}
sudo() {
    [[ $1 == ipset ]] || return 1
    shift
    case "$1" in
        create) : > "$sets/$2" ;;
        restore)
            local verb set entry
            while read -r verb set entry; do
                [[ $verb == add && -f $sets/$set ]] || return 1
                printf '%s\n' "$entry" >> "$sets/$set"
            done
            ;;
        swap)
            local count
            count=$(<"$case_dir/swap_count")
            count=$((count + 1))
            printf '%s\n' "$count" > "$case_dir/swap_count"
            if [[ $fail_rollback == 1 && $count == 2 ]]; then
                return 1
            fi
            command mv -- "$sets/$2" "$sets/.swap"
            command mv -- "$sets/$3" "$sets/$2"
            command mv -- "$sets/.swap" "$sets/$3"
            ;;
        destroy) rm -- "$sets/$2" ;;
        list) printf 'Number of entries: %d\n' "$(wc -l < "$sets/$2")" ;;
        *) return 1 ;;
    esac
}

assert_transaction() (
    local case_dir="$TEST_DIR/$1" download_content=$2 fail_rename=$3 fail_rollback=$4
    local expected_exit=$5 expected_live=$6 expected_cache=$7 expected_staged=${8:-}
    local sets="$case_dir/sets" IPSET_CACHE="$case_dir/cache" result=0
    mkdir -p "$sets"
    printf '%s\n' "$old_range" > "$sets/$RU_FEED_SET"
    printf '%s\n' "$old_range" > "$IPSET_CACHE"
    printf '0\n' > "$case_dir/swap_count"

    update_ips > "$case_dir/output" 2>&1 || result=$?
    local staging=("$sets"/vpngw_tmp_*) downloads=("$IPSET_CACHE".*)
    if [[ $result != "$expected_exit" || $(<"$sets/$RU_FEED_SET") != "$expected_live" ||
          $(<"$IPSET_CACHE") != "$expected_cache" || ${#downloads[@]} != 0 ]]; then
        printf 'Unexpected result for %s (status %d)\n' "$1" "$result" >&2
        cat "$case_dir/output" >&2
        return 1
    fi
    if [[ -n $expected_staged ]]; then
        [[ ${#staging[@]} == 1 && $(<"${staging[0]}") == "$expected_staged" ]]
    else
        [[ ${#staging[@]} == 0 ]]
    fi
)

assert_transaction success "$new_range" 0 0 0 "$new_range" "$new_range"
assert_transaction invalid "$new_range"$'\ninvalid' 0 0 0 "$old_range" "$old_range"
assert_transaction failed_rename "$new_range" 1 0 1 "$old_range" "$old_range"
assert_transaction failed_rollback "$new_range" 1 1 1 "$new_range" "$old_range" "$old_range"
assert_cache_after_download_failure() (
    local case_dir="$TEST_DIR/$1" cached_ranges=$2 expected_exit=$3 expected_live=$4 expected_alert=$5
    local sets="$case_dir/sets" IPSET_CACHE="$case_dir/cache" result=0 fail_rollback=0
    mkdir -p "$sets"
    printf '0\n' > "$case_dir/swap_count"
    : > "$sets/$RU_FEED_SET"
    printf '%s\n' "$cached_ranges" > "$IPSET_CACHE"
    # Simulate the download failing before it can populate the temporary file.
    timeout() { return 7; }

    update_ips > "$case_dir/output" 2>&1 || result=$?
    local staging=("$sets"/vpngw_tmp_*) downloads=("$IPSET_CACHE".*)
    [[ $result == "$expected_exit" && $(<"$sets/$RU_FEED_SET") == "$expected_live" ]]
    [[ $(<"$IPSET_CACHE") == "$cached_ranges" && ${#staging[@]} == 0 && ${#downloads[@]} == 0 ]]
    grep -Fq "$expected_alert" "$case_dir/alerts"
)

assert_cache_after_download_failure valid_cache "$old_range" 0 "$old_range" 'Загружен кэш'
assert_cache_after_download_failure invalid_cache invalid-cache 1 '' 'База RU-IP недоступна!'
test_boot_and_refresh() (
    local case_dir="$TEST_DIR/boot" STATS_DIR="$TEST_DIR/boot"
    local sets="$case_dir/sets" IPSET_CACHE="$case_dir/cache"
    local download_content=$new_range fail_rename=0 fail_rollback=0
    mkdir -p "$sets"
    printf '0\n' > "$case_dir/swap_count"
    printf '203.0.113.8\n' > "$sets/$IPSET_NAME"
    : > "$sets/$RU_FEED_SET"
    printf '%s\n' "$old_range" > "$IPSET_CACHE"
    refresh_ranges ""
    [[ $(<"$sets/$RU_FEED_SET") == "$old_range" && -f $STATS_DIR/ru-feed.initialized ]]
    refresh_ranges ""
    [[ $(<"$case_dir/swap_count") == 1 ]]
    refresh_ranges force
    [[ $(<"$sets/$RU_FEED_SET") == "$new_range" && $(<"$IPSET_CACHE") == "$new_range" ]]
    [[ $(<"$sets/$IPSET_NAME") == 203.0.113.8 ]]
)
test_boot_and_refresh
echo "Bypass cache transaction tests passed"
