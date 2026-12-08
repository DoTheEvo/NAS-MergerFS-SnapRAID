#!/bin/bash
# v0.3
set -euo pipefail   # strict mode for bash

# -------------------------------------------------------------
# Configuration
# -------------------------------------------------------------
MERGERFS_MOUNT="/mnt/pool"

NTFY_TOPIC="https://ntfy.example.com/NAS"
# true = sends routine daily results to ntfy
# false = sends only warnings and errors
NTFY_SUCCESSFUL_RUNS=true

# Delete gate: skip sync if more than DEL_THRESHOLD files were removed
# since the last sync, syncs anyway after GRACE_DAYS days of blocking
DEL_THRESHOLD=100
GRACE_DAYS=7

# -------------------------------------------------------------
# Check dependencies
# -------------------------------------------------------------
for cmd in snapraid smartctl curl flock mountpoint; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "❌ Required command not found: $cmd"
        exit 1
    }
done

# -------------------------------------------------------------
# A function that sends ntfy notification and logs to journal, used for warnings, errors
# -------------------------------------------------------------
alert() {
    local msg="$1"
    printf "%b" "$msg" | curl -s --max-time 10 --data-binary @- "$NTFY_TOPIC" || true
    echo -e "$msg" # To also log to systemd journal
}

# -------------------------------------------------------------
# A function that Sends ntfy notification and logs to journal, used for success notices
# -------------------------------------------------------------
notify() {
    local msg="$1"
    if $NTFY_SUCCESSFUL_RUNS; then
        printf "%b" "$msg" | curl -s --max-time 10 -H "Priority: min" --data-binary @- "$NTFY_TOPIC" || true
    fi
    echo -e "$msg" # always logged to systemd journal
}

# If an error happens a notification is send with an info
trap 'alert "❌ Script died at line $LINENO"' ERR

# -------------------------------------------------------------
# A function that returns success only if the newest selftest is without error
# -------------------------------------------------------------
selftest_ok() {
    local out
    out=$(smartctl -l selftest "$1" 2>/dev/null || true)
    awk '/^# *1[[:space:]]/ {found=1; ok=/Completed without error/} END {exit !(found && ok)}' <<<"$out"
}

# Preventing concurent runs with a lockfile
LOCKFILE="/run/snapraid_maintenance.lock"
exec 9>"$LOCKFILE" || exit 1
flock -n 9 || {
    alert "❌ Another instance of SnapRAID maintenance script is already running."
    exit 0
}

# -------------------------------------------------------------
echo "=== SnapRAID maintenance script started $(date +"%F %T") ==="
SCRIPT_FAILED=false # variable to check if send success notification or not

# -------------------------------------------------------------
# Check if mergerfs mount point exists
# -------------------------------------------------------------
if ! mountpoint -q "$MERGERFS_MOUNT"; then
    alert "❌ mergerfs mount $MERGERFS_MOUNT not accessible!"
    exit 1
fi

# -------------------------------------------------------------
# Check if disks defined in SnapRAID config are mounted
# -------------------------------------------------------------
SNAPRAID_DATA_DISKS=$(grep -E '^(data|disk)[[:space:]]' /etc/snapraid.conf | awk '{print $3}' || true)

if [[ -z "$SNAPRAID_DATA_DISKS" ]]; then
    alert "❌ No disks found in SnapRAID config!"
    exit 1
fi

for disk in $SNAPRAID_DATA_DISKS; do
    if ! mountpoint -q "$disk"; then
        alert "❌ SnapRAID disk not mounted: $disk!"
        exit 1
    fi
done

# A list of disks that will be used through out the script
SMART_DISKS=$(smartctl --scan | awk '{print $1}')
echo "SMART disks: $(echo $SMART_DISKS)"

# -------------------------------------------------------------
# Delete gate: prevents sync if many files vanished
# gives up after GRACE_DAYS so protection never stays off
# -------------------------------------------------------------
STATE_DIR="/var/lib/snapraid"
BLOCKED_FILE="$STATE_DIR/gate-blocked-since"   # holds epoch of first blocked run
mkdir -p "$STATE_DIR"

diff_rc=0
diff_output=$(snapraid diff 2>&1) || diff_rc=$?   # rc 2 = differences found, which is normal
if (( diff_rc == 1 )); then
    alert "❌ SnapRAID diff failed:\n$(tail -n 20 <<<"$diff_output")"
    exit 1
fi

removed=$(awk '/^ *[0-9]+ removed/ {print $1}' <<<"$diff_output")
removed=${removed:-0}

if (( removed > DEL_THRESHOLD )); then
    now=$(date +%s)

    if [[ ! -f $BLOCKED_FILE ]]; then
        echo "$now" > "$BLOCKED_FILE"
        alert "⚠️ $removed files deleted since last sync (limit $DEL_THRESHOLD). Sync skipped.\nIt will sync anyway in $GRACE_DAYS days unless fixed."
        exit 1
    fi

    since=$(<"$BLOCKED_FILE")
    # +3600 tolerance so day 7 isn't missed if the timer drifts a few seconds
    blocked_days=$(( (now - since + 3600) / 86400 ))

    if (( blocked_days < GRACE_DAYS )); then
        alert "⚠️ Sync blocked for $blocked_days day(s): $removed files deleted (limit $DEL_THRESHOLD).\nGrace period ends in $(( GRACE_DAYS - blocked_days )) day(s)."
        exit 1
    fi

    alert "⚠️ Grace period over ($GRACE_DAYS days). Syncing anyway with $removed deleted files."
fi

# Gate passed (or grace expired): reset it
rm -f "$BLOCKED_FILE"

# -------------------------------------------------------------
# Do SnapRAID sync
# -------------------------------------------------------------
if ! sync_output=$(snapraid sync 2>&1); then
    alert "❌ SnapRAID sync failed:\n$(tail -n 20 <<<"$sync_output")"
    exit 1
fi

# -------------------------------------------------------------
# Do partial scrub, 15% of data once a month on the 1st
# -------------------------------------------------------------
if [[ $(date +%d) == 01 ]]; then
    if ! scrub_output=$(snapraid scrub -p 15 -o 180 2>&1); then
        alert "❌ SnapRAID scrub failed:\n$(tail -n 20 <<<"$scrub_output")"
        SCRIPT_FAILED=true
    fi
fi

# -------------------------------------------------------------
# SMART health check once a week on sunday
# -------------------------------------------------------------
if [[ $(date +%u) == 7 ]]; then
    for disk in $SMART_DISKS; do
        echo "$(date +"%F %T") Starting SMART check $disk"
        rc=0
        smartctl -H "$disk" > /dev/null 2>&1 || rc=$?
        # smartctl exit code is a bitmask. Alert only on:
        # 1+2 = can't talk to drive, 8 = drive reports failing, 16 = prefail attribute failing now.
        # Old error-log entries and past attribute failures (32, 64, 128) are ignored on purpose,
        # as many healthy drives carry them forever.
        if (( rc & 27 )); then
            MODEL=$(smartctl -i "$disk" | grep -E "Device Model|Model Number" | cut -d: -f2 | xargs || true)
            alert "❌ SMART health check failed $disk (${MODEL:-unknown model}) exit code $rc"
            SCRIPT_FAILED=true
        fi
    done
fi

# -------------------------------------------------------------
# SMART short test once a month on 10th
# -------------------------------------------------------------
if [[ $(date +%d) == 10 ]]; then
    for disk in $SMART_DISKS; do
        echo "$(date +"%F %T") Starting SMART short test $disk"
        smartctl -t short "$disk" > /dev/null 2>&1 || true
    done
    notify "🔍 Monthly SMART short tests started"

    sleep 600 # waiting 10 minutes for tests to finish

    ALL_PASSED=true
    for disk in $SMART_DISKS; do
        if ! selftest_ok "$disk"; then
            MODEL=$(smartctl -i "$disk" | grep -E "Device Model|Model Number" | cut -d: -f2 | xargs || true)
            alert "❌ SMART short test failed: $disk (${MODEL:-unknown model})"
            ALL_PASSED=false
            SCRIPT_FAILED=true
        fi
    done

    if $ALL_PASSED; then
        notify "✅ All SMART short tests passed"
    fi
fi

# -------------------------------------------------------------
# SMART long test once every 4 months - april | august | december | 19th
# -------------------------------------------------------------
if [[ $(date +%d) == 19 && $(date +%m) =~ ^(04|08|12)$ ]]; then
    for disk in $SMART_DISKS; do
        echo "$(date +"%F %T") Starting SMART long test $disk"
        smartctl -t long "$disk" > /dev/null 2>&1 || true
    done
    notify "🔍 Triannual SMART long tests started, results in 2 days"
fi

# Results check 2 days later
if [[ $(date +%d) == 21 && $(date +%m) =~ ^(04|08|12)$ ]]; then
    ALL_PASSED=true
    for disk in $SMART_DISKS; do
        if ! selftest_ok "$disk"; then
            MODEL=$(smartctl -i "$disk" | grep -E "Device Model|Model Number" | cut -d: -f2 | xargs || true)
            alert "❌ SMART long test failed: $disk (${MODEL:-unknown model})"
            ALL_PASSED=false
            SCRIPT_FAILED=true
        fi
    done

    if $ALL_PASSED; then
        notify "✅ All SMART long tests passed"
    fi
fi

# -------------------------------------------------------------
# Send success ntfy notification
# -------------------------------------------------------------
if ! $SCRIPT_FAILED; then
    notify "✅ SnapRAID sync and maintenance completed successfully $(date +"%F %T")"
fi
