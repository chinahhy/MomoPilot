#!/bin/sh
# Offline credential fixtures; no genuine secrets and no real requests.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^case "${1:-menu}" in/,$d' sb.sh > "$tmp/defs"
. "$tmp/defs"
BASE="$tmp/base"; BACKUPS="$BASE/backups"; LOCK="$BASE/lock"; RUN="$tmp/run"
mkdir -p "$BASE" "$BACKUPS"
file=$(github_token_file)
fixture='github_pat_fixture_only_1234567890'
printf '%s\n' "$fixture" > "$file"
chmod 600 "$file"
bad() { if "$@"; then echo 'unexpected success' >&2; exit 1; fi; }
jsonfilter() {
    case "$*" in *listen_port*) echo 6666;; *core.limit*) echo 5000;; *core.remaining*) echo 4999;; *core.reset*) echo 1796818050;; *) return 1;; esac
}
curl() (
    # Never record a raw header or secret; assert config is delivered through stdin.
    cfg=$(cat)
    printf '%s\n' call >> "$tmp/calls"
    for arg in "$@"; do
        case "$arg" in *"$fixture"*|--location|-L) exit 91;; esac
    done
    if [ -e "$tmp/anonymous" ]; then [ -z "$cfg" ]; else [ "$cfg" = "header = \"Authorization: Bearer $fixture\"" ]; fi || exit 92
    while [ "$#" -gt 0 ]; do
        case "$1" in --dump-header) shift; headers=$1;; --output) shift; output=$1;; esac
        shift
    done
    case "$(cat "$tmp/mode")" in
        success) printf '{}\n' > "$output"; printf '200';;
        limited) printf 'x-ratelimit-remaining: 0\r\nx-ratelimit-reset: 1796818050\r\n' > "$headers"; printf 403;;
        invalid) printf 401;;
        redirect) printf 302;;
        network) if [ "$(wc -l < "$tmp/calls")" -eq 1 ]; then printf 000; exit 28; else printf '{}\n' > "$output"; printf 200; fi;;
    esac
)
echo success > "$tmp/mode"
github_token_status > "$tmp/status"
! grep -Fq "$fixture" "$tmp/status"
github_token_verify "$file"
release_get 'https://api.github.com/repos/SagerNet/sing-box/releases/latest' "$tmp/out" 30
release_get 'https://api.github.com/repos/chinahhy/MomoPilot/releases/latest' "$tmp/out" 30
for mode in limited invalid redirect; do
    echo "$mode" > "$tmp/mode"; : > "$tmp/calls"
    bad github_api 'https://api.github.com/rate_limit' "$tmp/out" 30 2>"$tmp/error"
    [ "$(wc -l < "$tmp/calls")" -eq 1 ]
    ! grep -Fq "$fixture" "$tmp/error"
    case "$mode" in limited) grep -q '额度耗尽' "$tmp/error";; invalid) grep -q '无效' "$tmp/error";; redirect) grep -q '302' "$tmp/error";; esac
done
echo network > "$tmp/mode"; : > "$tmp/calls"
github_api 'https://api.github.com/rate_limit' "$tmp/out" 30
[ "$(wc -l < "$tmp/calls")" -eq 2 ]
echo success > "$tmp/mode"; : > "$tmp/calls"
chmod 644 "$file"; bad github_api 'https://api.github.com/rate_limit' "$tmp/out" 30
[ ! -s "$tmp/calls" ]
chmod 600 "$file"
mv "$file" "$tmp/token"; ln -s "$tmp/token" "$file"
bad github_api 'https://api.github.com/rate_limit' "$tmp/out" 30
[ ! -s "$tmp/calls" ]
rm "$file"; mv "$tmp/token" "$file"
# Minimal OpenWrt: stat absent or cannot handle -c; use numeric ls instead.
(
    stat() { return 127; }
    github_token_safe_file "$file"
    github_token_verify "$file"
    chmod 644 "$file"
    bad github_token_safe_file "$file"
    chmod 600 "$file"
    ln "$file" "$tmp/hardlink"
    bad github_token_safe_file "$file"
    rm "$tmp/hardlink"
    mv "$file" "$tmp/token"; ln -s "$tmp/token" "$file"
    bad github_token_safe_file "$file"
    rm "$file"; mv "$tmp/token" "$file"
    # When BusyBox ls is available, exercise its actual numeric output too.
    if command -v busybox >/dev/null 2>&1; then
        ls() { busybox ls "$@"; }
        github_token_safe_file "$file"
        github_token_verify "$file"
        chmod 644 "$file"; bad github_token_safe_file "$file"; chmod 600 "$file"
    fi
)
# Content checks distinguish file structure from HTTP authentication.
printf '%s' "$fixture" > "$file"
bad github_token_verify "$file"
printf '%s\n%s\n' "$fixture" "$fixture" > "$file"
bad github_token_verify "$file"
printf '%s\n' "$fixture" > "$file"
github_token_verify "$file"
bad github_api 'https://example.invalid/' "$tmp/out" 30
bad github_token_dispatch set argument
bad github_token_set < /dev/null
# Clearing only the local file with explicit confirmation.
private_dir() { :; }
confirm() { return 0; }
github_token_clear
[ ! -e "$file" ]
: > "$tmp/anonymous"
github_api 'https://api.github.com/rate_limit' "$tmp/out" 30
echo 'PASS: GitHub Token origin, hidden diagnostics, stat-free BusyBox file checks, permissions, limits, invalid credentials, fallback, clear and anonymous mode'
