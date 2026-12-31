#!/usr/bin/env bash
# ============================================================================
# Linux Pre-Patch Health & Readiness Check
# Supports: SLES/openSUSE, RHEL/Oracle/AlmaLinux/CentOS, Debian/Ubuntu
# Usage: sudo ./pre-patch-check.sh [--no-color] [--new-baseline]
# Changes nothing except one file: it saves the current state (the baseline),
# so post-patch-check.sh can show what changed.
# Exit code: 0 = no FAIL results, 1 = at least one FAIL, 2 = wrong option
# ============================================================================

set -u
export LC_ALL=C   # keep command output in English so it can be parsed

COLOR=0; [ -t 1 ] && COLOR=1
NEW_BASELINE=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-color) COLOR=0 ;;
        --new-baseline) NEW_BASELINE=1 ;;
        -h|--help)  echo "Usage: sudo $0 [--no-color] [--new-baseline]"; exit 0 ;;
        *)          echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

FAILS=0
BASELINE=/var/lib/patch-check/baseline.txt

# say COLOR_CODE TEXT
say() {
    if [ "$COLOR" -eq 1 ]; then printf '\033[%sm%s\033[0m\n' "$1" "$2"; else printf '%s\n' "$2"; fi
}

# result STATUS NAME DETAILS
result() {
    local code=32
    case "$1" in WARN) code=33 ;; FAIL) code=31; FAILS=$((FAILS + 1)) ;; esac
    say "$code" "[$1] $2 : $3"
}

# check_disk PATH FAIL_BELOW_MB WARN_BELOW_MB
check_disk() {
    local free status=PASS
    free=$(df -Pm "$1" 2>/dev/null | awk 'NR==2 {print $4}')
    if [ -z "$free" ]; then result FAIL "Disk ($1)" "Could not read free space"; return; fi
    if [ "$free" -lt "$2" ]; then status=FAIL; elif [ "$free" -lt "$3" ]; then status=WARN; fi
    result "$status" "Disk ($1)" "${free} MB free"
}

# Names of package manager locks that are really in use
active_locks() {
    local f pid inode
    # zypper, yum and dnf write their PID in a file
    for f in /run/zypp.pid /run/yum.pid /var/cache/dnf/*_lock.pid /var/lib/dnf/*_lock.pid; do
        pid=$(cat "$f" 2>/dev/null) || continue
        [ -n "$pid" ] && [ -d "/proc/$pid" ] && echo "$f (PID $pid)"
    done
    # apt, dpkg and rpm lock the file itself, which the kernel lists in /proc/locks
    for f in /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock \
             /var/lib/rpm/.rpm.lock /usr/lib/sysimage/rpm/.rpm.lock; do
        inode=$(stat -c %i "$f" 2>/dev/null) || continue
        grep -q ":$inode " /proc/locks && echo "$f"
    done
}

# Reason for a pending reboot, or nothing
reboot_reason() {
    if [ -f /run/reboot-required ]; then echo "/run/reboot-required exists"; return; fi
    if command -v zypper >/dev/null; then
        zypper needs-rebooting >/dev/null 2>&1
        [ "$?" -eq 102 ] && echo "zypper needs-rebooting"
    elif command -v needs-restarting >/dev/null; then
        needs-restarting -r >/dev/null 2>&1 || echo "needs-restarting -r"
    fi
}

# Running services, without the ones systemd starts and stops on demand (static, transient)
running_services() {
    local units
    mapfile -t units < <(systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}')
    [ "${#units[@]}" -gt 0 ] || return 0
    systemctl show -p Id -p UnitFileState -- "${units[@]}" | awk '
        function emit() { if (id != "" && state != "" && state !~ /^(static|transient)$/) print id; id = state = "" }
        /^Id=/            { id = substr($0, 4) }
        /^UnitFileState=/ { state = substr($0, 15) }
        /^$/              { emit() }
        END               { emit() }' | sort -u
}

failed_services() { systemctl --failed --no-legend --plain | awk '{print $1}' | sort -u; }

LINE=$(printf '=%.0s' {1..60})
say 36 "$LINE"
say 36 "Linux Pre-Patch Report - $(hostname -f 2>/dev/null || uname -n) ($(date '+%Y-%m-%d %H:%M:%S'))"
say 36 "$LINE"

if [ "$(id -u)" -eq 0 ]; then result PASS "Privileges" "Running as root"
else result FAIL "Privileges" "Run with sudo, some checks need root"; fi

# shellcheck disable=SC1091
result PASS "OS Release" "$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Unknown Linux}")"
result PASS "Kernel" "$(uname -r)"
result PASS "Uptime" "$(awk '{printf "%d days, %d hours", $1/86400, $1%86400/3600}' /proc/uptime)"

MEM=$(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {if (t) printf "%d", a*100/t}' /proc/meminfo)
if [ "${MEM:-0}" -lt 10 ]; then result WARN "Memory" "${MEM:-?}% available"
else result PASS "Memory" "${MEM}% available"; fi

# /boot and /var only need their own check when they are separate filesystems
check_disk / 2048 5120
if mountpoint -q /boot; then check_disk /boot 150 300; fi
if mountpoint -q /var; then check_disk /var 1024 3072; fi

LOCKS=$(active_locks | paste -sd ',' -)
if [ -n "$LOCKS" ]; then result FAIL "Package Locks" "In use: $LOCKS"
else result PASS "Package Locks" "None"; fi

REASON=$(reboot_reason)
if [ -n "$REASON" ]; then result WARN "Pending Reboot" "Reboot before patching ($REASON)"
elif command -v yum >/dev/null && ! command -v needs-restarting >/dev/null; then
    result WARN "Pending Reboot" "Could not check, needs-restarting is missing (install dnf-utils)"
else result PASS "Pending Reboot" "None"; fi

if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] ||
   chronyc tracking 2>/dev/null | grep -q 'Leap status.*Normal'; then
    result PASS "Time Sync" "Synchronized"
else
    result WARN "Time Sync" "Not synchronized"
fi

if [ -d /run/systemd/system ]; then
    UNITS=$(failed_services | paste -sd ' ' -)
    if [ -n "$UNITS" ]; then result WARN "Failed Units" "Already failed: $UNITS"
    else result PASS "Failed Units" "None"; fi
fi

# True when the baseline is less than a day old and the server has rebooted since.
# Then patching has probably started, and a new baseline would hide what changed.
baseline_in_use() {
    local saved now up
    saved=$(date -d "$(sed -n 's/^saved //p' "$BASELINE" 2>/dev/null)" +%s 2>/dev/null) || return 1
    now=$(date +%s)
    up=$(awk '{print int($1)}' /proc/uptime)
    [ -s "$BASELINE" ] && [ "$saved" -lt "$((now - up))" ] && [ "$((now - saved))" -lt 86400 ]
}

# Save the baseline (root only folder, survives the reboot)
if [ "$(id -u)" -ne 0 ]; then :
elif [ "$NEW_BASELINE" -eq 0 ] && baseline_in_use; then
    result WARN "Baseline" "Kept the one from $(sed -n 's/^saved //p' "$BASELINE"), the server has rebooted since (--new-baseline replaces it)"
else
    umask 077
    if mkdir -p "${BASELINE%/*}" && {
        echo "saved $(date '+%Y-%m-%d %H:%M:%S')"
        echo "kernel $(uname -r)"
        echo "disk $(df -Pm / | awk 'NR==2 {print $4}')"
        if [ -d /run/systemd/system ]; then
            running_services | sed 's/^/running /'
            failed_services | sed 's/^/failed /'
        fi
    } > "$BASELINE"; then
        result PASS "Baseline" "Saved, $(grep -c '^running ' "$BASELINE") running services ($BASELINE)"
    else
        result WARN "Baseline" "Could not write $BASELINE"
    fi
fi

say 36 "$LINE"
if [ "$FAILS" -gt 0 ]; then say 31 "RESULT: $FAILS blocking issue(s) found. Fix before patching."
else say 32 "RESULT: No blocking issues. Review any WARN before patching."; fi

# When pasted into a shell, do not close it
if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then exit "$((FAILS > 0))"; fi
