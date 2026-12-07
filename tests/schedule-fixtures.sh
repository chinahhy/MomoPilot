#!/bin/sh
# Isolated fixture: all file mutations and mock restarts stay under tmp.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Load function definitions, not the final CLI dispatch.
sed '/^case "${1:-menu}" in/,$d' sb.sh > "$tmp/defs"
. "$tmp/defs"
trap 'rm -rf "$tmp"' EXIT
BASE="$tmp/base"; BACKUPS="$BASE/backups"; LOCK="$BASE/lock"; SCHEDULE_LOG="$BASE/schedule.log"
mkdir -p "$BACKUPS"
SUB="$tmp/sub"; RUN="$tmp/run"; ID=fixture; PROFILE=subscription:fixture
SELF_PATH="$tmp/sb"; cp sb.sh "$SELF_PATH"; chmod 755 "$SELF_PATH"
INIT="$tmp/init"
CRON="$tmp/cron"
printf '%s\n' '0 0,12 * * * /etc/init.d/momo restart #momo scheduled restart' '*/5 * * * * /etc/init.d/momo clear_logs #momo log scheduled clear' '0 1 * * * /some/other/task' > "$CRON"
cp "$CRON" "$tmp/original-cron"
eq() { [ "$1" = "$2" ] || { echo "expected $2, got $1" >&2; exit 1; }; }
bad() { if "$@"; then echo "unexpected success: $*" >&2; exit 1; fi; }
private_dir() { mkdir -p "$BACKUPS"; }
profile() { :; }
preflight() { :; }
healthy() { :; }
check_file() { [ -s "$1" ] && ! grep -q '^invalid$' "$1"; }
normalize() { cp "$1" "$2"; }
unchanged() { cmp -s "$SUB" "$1"; }
config_diff() { :; }
confirm() { if [ -e "$tmp/profile-switch" ]; then ID=other; fi; }
# Stub the installed path identity check, not any transaction checks.
get_hash() { printf '%s\n' fixture-hash; }
crontab() { if [ "$1" = -l ]; then cat "$CRON"; else cp "$1" "$CRON"; fi; }
uci() {
    case "$*" in
        *momo.fixture.prefer*) cat "$tmp/prefer";;
        *momo.config.scheduled_restart_cron*) echo '0 0,12 * * *';;
        *momo.config.scheduled_restart*) echo 1;;
        *) return 1;;
    esac
}
date() { if [ "$*" = +%H:%M ]; then echo 04:35; else command date "$@"; fi; }
jsonfilter() { printf '%s\n' 'same-inbound-or-api'; }
subscription_inventory() { sed -n 's/^node://p' "$1" > "$2"; [ -s "$2" ]; }
fetch() { [ ! -e "$tmp/download-fail" ] && cp "$tmp/candidate" "$1"; }
proxy_wait() { ! [ -e "$tmp/proxy-fail" ] && { ! grep -q '^bad-proxy$' "$RUN"; }; }
wait_health() { ! grep -q '^bad-start$' "$RUN"; }
# Mock service copies the installed subscription, or returns failure on demand.
cat > "$INIT" <<'SH'
#!/bin/sh
printf '%s\n' restart >> "$FIXTURE/restarts"
[ ! -e "$FIXTURE/restart-fail" ] || exit 1
cp "$FIXTURE/sub" "$FIXTURE/run"
SH
chmod 755 "$INIT"
FIXTURE="$tmp"; export FIXTURE
printf 'local\n' > "$tmp/prefer"
# Ten nodes from A and B; baseline counts both.
{ for i in 1 2 3 4 5; do printf 'node:A\nnode:B\n'; done; } > "$tmp/old"
cp "$tmp/old" "$SUB"; cp "$SUB" "$RUN"; cp "$SUB" "$tmp/candidate"
subscription_inventory "$SUB" "$(baseline_path)"
eq "$(schedule_time 04:30)" '4 30'
bad schedule_time 24:00
bad schedule_time 04:60
bad schedule_time '4:30'
bad schedule_window 0 15 "$CRON"
bad schedule_window 23 45 "$CRON"
schedule_window 4 30 "$CRON"
eq "$(schedule_entry "$CRON")" ''
schedule_edit enable 04:30
eq "$(schedule_entry "$CRON")" '30 4 fixture'
schedule_edit enable 04:30
eq "$(grep -c "$SCHEDULE_MARK" "$CRON")" 1
# Preserve unrelated lines exactly.
awk -v mark="$SCHEDULE_MARK" 'index($0,mark)==0' "$CRON" > "$tmp/unowned"
cmp "$tmp/original-cron" "$tmp/unowned"
cp "$CRON" "$tmp/enabled"
cat "$tmp/enabled" >> "$CRON"
bad schedule_entry "$CRON"
cp "$tmp/enabled" "$CRON"
schedule_edit disable ''
cmp "$tmp/original-cron" "$CRON"
schedule_edit disable ''
printf 'remote\n' > "$tmp/prefer"
bad schedule_edit enable 04:30
printf 'local\n' > "$tmp/prefer"
mv "$(baseline_path)" "$tmp/base.saved"
bad schedule_edit enable 04:30
mv "$tmp/base.saved" "$(baseline_path)"
touch "$tmp/profile-switch"
bad schedule_edit enable 04:30
rm "$tmp/profile-switch"
eq "$(schedule_entry "$CRON")" ''
schedule_edit enable 04:30
# No change: no restart and no backup.
transaction auto-update fixture
grep -q 'no-change rc=0' "$SCHEDULE_LOG"
[ ! -e "$tmp/restarts" ]
# Each provider reduction: one A gone, with total loss below 20 percent.
sed '1d' "$tmp/old" > "$tmp/candidate"
bad transaction auto-update fixture
grep -q 'inventory-rejected rc=3' "$SCHEDULE_LOG"
cmp "$SUB" "$tmp/old"
printf 'invalid\n' > "$tmp/candidate"
bad transaction auto-update fixture
grep -q 'validation-failed rc=1' "$SCHEDULE_LOG"
printf 'no-nodes\n' > "$tmp/candidate"
bad transaction auto-update fixture
grep -q 'inventory-rejected rc=1' "$SCHEDULE_LOG"
touch "$tmp/download-fail"
bad transaction auto-update fixture
grep -q 'download-failed rc=1' "$SCHEDULE_LOG"
rm "$tmp/download-fail"
(
    exec 9>>"$LOCK"
    flock -n 9
    bad transaction auto-update fixture
)
grep -q 'busy rc=1' "$SCHEDULE_LOG"
# Valid update, then health failure and verified rollback.
cp "$tmp/old" "$tmp/candidate"; echo updated >> "$tmp/candidate"
transaction auto-update fixture
grep -q 'updated rc=0' "$SCHEDULE_LOG"
cmp "$SUB" "$tmp/candidate"; cmp "$RUN" "$SUB"
cp "$SUB" "$tmp/good"
echo bad-start >> "$tmp/candidate"
bad transaction auto-update fixture
grep -q 'rollback-succeeded rc=1' "$SCHEDULE_LOG"
cmp "$tmp/good" "$SUB"; cmp "$RUN" "$SUB"
schedule_pending
cp "$tmp/good" "$tmp/candidate"; echo bad-proxy >> "$tmp/candidate"
bad transaction auto-update fixture
cmp "$tmp/good" "$SUB"; cmp "$RUN" "$SUB"
# Restart failure both at apply and recovery leaves marker; next run refuses.
cp "$tmp/good" "$tmp/candidate"; echo newer >> "$tmp/candidate"
touch "$tmp/restart-fail"
bad transaction auto-update fixture
grep -q 'rollback-failed rc=1' "$SCHEDULE_LOG"
bad schedule_pending
bad transaction auto-update fixture
grep -q 'policy-rejected rc=1' "$SCHEDULE_LOG"
# The pending backup is not eligible for normal cleanup.
for p in "$BACKUPS"/*/scheduled.pending; do [ -f "$p" ] && bad ordinary_backup "$(dirname "$p")"; done
schedule_edit disable ''
cmp "$tmp/original-cron" "$CRON"
# Bounded logs.
i=0; while [ "$i" -lt 205 ]; do schedule_event fixture 0; i=$((i+1)); done
eq "$(wc -l < "$SCHEDULE_LOG" | tr -d ' ')" 200
printf '%s\n' 'PASS: schedule ownership, guards, automatic transaction, rollback, logging'
