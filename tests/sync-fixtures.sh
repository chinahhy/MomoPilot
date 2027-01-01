#!/bin/sh
# Offline tests. All device paths used by the transaction point at a fixture.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/mp-sync.XXXXXX")
fixture_root=$tmp
trap 'rm -rf "$tmp"' EXIT
sed '/^case "${1:-menu}" in/,$d' sb.sh |
    sed -e 's|/usr/bin/|$fixture_root/bin/|g' -e 's|/etc/config/sing-box|$fixture_root/config|g' \
        -e 's|/etc/apk/world|$fixture_root/world|g' -e 's|/tmp/sb\.sync\.|$fixture_root/sb.sync.|g' > "$tmp/defs"
. "$tmp/defs"
BASE="$tmp/base"; LOCK="$BASE/lock"; BACKUPS="$BASE/backups"; KDIR="$BASE/kernels"
t="$tmp"; SELF_PATH="$tmp/bin/sb"; INIT="$tmp/bin/init"; ID=demo; PROFILE=demo
SUB="$tmp/sub"; RUN="$tmp/run"; RUNDIR="$tmp"
mkdir -p "$BACKUPS" "$tmp/bin" "$KDIR"
bad() { if "$@"; then echo "unexpected success: $1" >&2; exit 1; fi; }
[ "$(sync_base 1.2.3-sync.12)" = 1.2.3 ]
for v in 1.2.3-beta.1 1.2.3-sync.0 1.2.3-sync.1/.. v1.2.3-sync.1 '1.2.3-sync.1
1.2.3-sync.1'; do bad sync_base "$v"; done
bad valid_version 1.2.3-sync.1
bad valid_version '1.2.3
4.5.6'
valid_version 1.2.3
(
    latest_tag() { echo "$next"; }
    sync_current() { [ "$current" = valid ]; }
    sync_meta() { return 1; }
    sync_run() { echo "$*" >> "$tmp/calls"; }
    current=valid
    next=1.2.3; sync_check 1.2.3-sync.1 prepare
    next=1.2.2; sync_check 1.2.3-sync.1 prepare
    next=1.2.4; bad sync_check 1.2.3-sync.1 check
    current=invalid; bad sync_check 1.2.3-sync.1 prepare
    [ ! -f "$tmp/calls" ]
    current=valid; sync_check 1.2.3-sync.1 prepare
    [ "$(cat "$tmp/calls")" = 'apply 1.2.4 1.2.3-sync.1' ]
)
(
    printf payload > "$tmp/asset"
    sha=$(get_hash "$tmp/asset")
    fixture_url="https://github.com/$SELF_REPO/releases/download/sync-v1.2.4-1/file"
    asset_info() { printf 'sha256:%s\n%s\n7\n' "$sha" "$fixture_url"; }
    release_get() { cp "$tmp/asset" "$2"; }
    sync_asset 1.2.4 meta file "$tmp/out" 16384
    printf damaged > "$tmp/asset"
    bad sync_asset 1.2.4 meta file "$tmp/out" 16384
    fixture_url="https://invalid.example/file"; bad sync_asset 1.2.4 meta file "$tmp/out" 16384
)
# Drive the real switch, snapshot, restore and confirmation code. Fake the
# OS, release server, package database and service. An acceptance fault
# must restore both the old APK registration and the old binary.
for f in "$SUB" "$RUN" "$tmp/config" "$tmp/world" "$SELF_PATH"; do echo fixture > "$f"; done
printf '#!/bin/sh\necho "$1" >> "%s/events"\n' "$tmp" > "$INIT"; chmod 700 "$INIT"
echo 1.2.3-r0 > "$tmp/db"
make_core() { printf '#!/bin/sh\n# %s\nexit 0\n' "$2" > "$1"; chmod 700 "$1"; }
make_core "$tmp/bin/sing-box" old
old=$(get_hash "$tmp/bin/sing-box")
mkdir "$BASE/sync-1.2.3"
echo 1.2.3-sync.1 > "$BASE/sync-1.2.3/version"
echo "$old" > "$BASE/sync-1.2.3/candidate.sha256"
pkg_db_version() { cat "$tmp/db"; }
installed_version() {
    if grep -q '^# old' "$tmp/bin/sing-box"; then echo 1.2.3-sync.1
    elif grep -q '^# new' "$tmp/bin/sing-box"; then echo 1.2.4-sync.1
    else cat "$tmp/bin/sing-box"; fi
}
sync_private() { [ -d "$1" ] && [ ! -L "$1" ]; }
sync_current 1.2.3-sync.1
echo bad >> "$tmp/bin/sing-box"; bad sync_current 1.2.3-sync.1
make_core "$tmp/bin/sing-box" old
sync_live() { sync_hash "$tmp/bin/sing-box" "$1"; }
sync_fetch() { [ "$fetch" = ok ] && make_core "$2/candidate" new && echo manifest > "$2/manifest"; }
prepare_pkg() { echo "$1" > "$(pkg_path "$2" "$1")"; echo meta > "$2/release-$1.json"; }
verify_saved_pkg() { [ "$(cat "$(pkg_path "$1" "$2")")" = "$2" ]; }
uname() { echo x86_64; }
df() { printf 'header\nfs 0 0 999999\n'; }
flock() { :; }
private_dir() { :; }
preflight() { :; }
service_guard() { :; }
standalone_disabled() { :; }
healthy() { :; }
proxy_wait() { :; }
normalize() { cp "$1" "$2"; }
unchanged() { cmp -s "$SUB" "$1"; }
no_other_core() { :; }
wait_stopped() { :; }
wait_new_core() { :; }
check_file() { :; }
kernel_accept() { sync_current "$2" && [ "$2" != "$fault" ]; }
apk() {
    local file next current verb=Upgrading
    for file in "$@"; do :; done
    next=$(cat "$file"); current=$(pkg_db_version)
    [ "$next" != 1.2.3 ] || verb=Downgrading
    case " $* " in
        *' --simulate '*) echo "(1/1) $verb sing-box ($current -> $next-r0)";;
        *' --no-network --no-scripts --allow-untrusted '*)
            echo "$next-r0" > "$tmp/db"; echo "$next" > "$tmp/bin/sing-box";;
        *) return 1;;
    esac
}
fetch=bad; fault=1.2.4-sync.1
bad sync_run apply 1.2.4 </dev/null
fetch=ok
bad sync_run apply 1.2.2 </dev/null
sync_run apply 1.2.4 </dev/null
[ ! -e "$tmp/events" ] && [ ! -d "$BASE/sync-1.2.4" ] || exit 1
echo YES > "$tmp/yes"
bad sync_run apply 1.2.4 < "$tmp/yes"
sync_current 1.2.3-sync.1
grep -q 'Sync 已自动恢复' "$BASE/operations.log"
fault=none
sync_run apply 1.2.4 < "$tmp/yes"
sync_current 1.2.4-sync.1
sync_recovery 1.2.4
sync_run rollback < "$tmp/yes"
sync_current 1.2.3-sync.1
echo bad >> "$BASE/sync-1.2.4/previous"
bad sync_recovery 1.2.4
echo 'PASS: Sync versions, integrity, confirmation, install, recovery and rollback'
