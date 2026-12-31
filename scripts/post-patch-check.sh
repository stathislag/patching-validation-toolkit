#!/usr/bin/env bash
# ============================================================================
# Linux Post-Patch Verification & Health Check (read-only)
# Supports: SLES/openSUSE, RHEL/Oracle/AlmaLinux/CentOS, Debian/Ubuntu
# Usage: sudo ./post-patch-check.sh [--no-color] [--report] [--report-dir DIR]
# Exit code: 0 = no FAIL results, 1 = at least one FAIL, 2 = wrong option
# ============================================================================

set -u
export LC_ALL=C   # keep command output in English so it can be parsed

COLOR=0; [ -t 1 ] && COLOR=1
REPORT_DIR=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-color)   COLOR=0 ;;
        --report)     REPORT_DIR="${REPORT_DIR:-.}" ;;
        --report-dir) REPORT_DIR="${2:-}"; shift
                      if [ -z "$REPORT_DIR" ]; then echo "--report-dir needs a folder" >&2; exit 2; fi ;;
        -h|--help)    echo "Usage: sudo $0 [--no-color] [--report] [--report-dir DIR]"; exit 0 ;;
        *)            echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

FAILS=0
REPORT=""

# say COLOR_CODE TEXT (also adds the text to the report)
say() {
    REPORT+="$2"$'\n'
    if [ "$COLOR" -eq 1 ]; then printf '\033[%sm%s\033[0m\n' "$1" "$2"; else printf '%s\n' "$2"; fi
}

# result STATUS NAME DETAILS
result() {
    local code=32
    case "$1" in WARN) code=33 ;; FAIL) code=31; FAILS=$((FAILS + 1)) ;; esac
    say "$code" "[$1] $2 : $3"
}

# Newest kernel in /boot of the same type as the running one ($1).
# File names match "uname -r" on every distro, unlike rpm package versions.
latest_kernel() {
    local filter=(grep -v uek)
    if [[ "$1" == *uek* ]]; then filter=(grep uek)                                  # Oracle UEK
    elif [[ "$1" =~ -([a-z]+)$ ]]; then filter=(grep -e "-${BASH_REMATCH[1]}\$"); fi  # -default, -generic
    find /boot -maxdepth 1 -name 'vmlinuz-*' ! -name '*rescue*' 2>/dev/null |
        sed 's|.*/vmlinuz-||' | "${filter[@]}" | sort -V | tail -n 1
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

LINE=$(printf '=%.0s' {1..60})
say 36 "$LINE"
say 36 "Linux Post-Patch Report - $(hostname -f 2>/dev/null || hostname) ($(date '+%Y-%m-%d %H:%M:%S'))"
say 36 "$LINE"

if [ "$(id -u)" -eq 0 ]; then result PASS "Privileges" "Running as root"
else result FAIL "Privileges" "Run with sudo, some checks need root"; fi

# shellcheck disable=SC1091
result PASS "OS Release" "$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Unknown Linux}")"

RUNNING=$(uname -r)
LATEST=$(latest_kernel "$RUNNING")
if [ -z "$LATEST" ]; then result WARN "Kernel" "$RUNNING (no installed kernel found in /boot to compare)"
elif [ "$LATEST" = "$RUNNING" ]; then result PASS "Kernel" "$RUNNING (latest installed)"
else result WARN "Kernel" "Running $RUNNING, latest installed is $LATEST"; fi

HOURS=$(awk '{print int($1 / 3600)}' /proc/uptime)
if [ "$HOURS" -gt 24 ]; then result WARN "Reboot" "Up ${HOURS}h - was the reboot skipped?"
else result PASS "Reboot" "Up ${HOURS}h"; fi

REASON=$(reboot_reason)
if [ -n "$REASON" ]; then result FAIL "Pending Reboot" "Another reboot is needed ($REASON)"
else result PASS "Pending Reboot" "None"; fi

if command -v zypper >/dev/null; then
    STALE=$(zypper ps -s 2>/dev/null | grep -cE '^[0-9]+')
    if [ "$STALE" -gt 0 ]; then result WARN "Stale Processes" "$STALE still using deleted files (see: zypper ps -s)"
    else result PASS "Stale Processes" "None"; fi
fi

if command -v systemctl >/dev/null; then
    UNITS=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | paste -sd ' ' -)
    case "$UNITS" in
        "")             result PASS "Failed Units" "None" ;;
        mcelog.service) result WARN "Failed Units" "mcelog.service (normal on VMs)" ;;
        *)              result FAIL "Failed Units" "$UNITS" ;;
    esac
fi

say 36 "$LINE"
if [ "$FAILS" -gt 0 ]; then say 31 "RESULT: $FAILS issue(s) found. Investigate before closing the Change Ticket."
else say 32 "RESULT: Host passed all post-patch checks."; fi

if [ -n "$REPORT_DIR" ]; then
    FILE="${REPORT_DIR%/}/post-patch-report-$(hostname -s 2>/dev/null || hostname)-$(date '+%Y%m%d-%H%M').txt"
    if mkdir -p "$REPORT_DIR" && printf '%s' "$REPORT" > "$FILE"; then echo "Report saved to: $FILE"
    else echo "Report NOT saved: $FILE" >&2; fi
fi

# When pasted into a shell, do not close it
if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then exit "$((FAILS > 0))"; fi
