#!/usr/bin/env bash
# ============================================================================
# Linux Post-Patch Verification & Health Check
# Supports: SLES/openSUSE, RHEL/Oracle/AlmaLinux/CentOS, Debian/Ubuntu
# Usage: sudo ./post-patch-check.sh [--no-color] [--report] [--report-dir DIR]
# ============================================================================

set -u

NO_COLOR=0
EXPORT_REPORT=0
REPORT_DIR="."

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-color) NO_COLOR=1 ;;
        --report) EXPORT_REPORT=1 ;;
        --report-dir)
            EXPORT_REPORT=1
            shift
            REPORT_DIR="${1:-.}"
            ;;
        -h|--help)
            echo "Usage: sudo $0 [--no-color] [--report] [--report-dir DIR]"
            exit 0
            ;;
    esac
    shift
done

if [ "$NO_COLOR" -eq 0 ] && [ -t 1 ]; then
    G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; C="\033[0;36m"; N="\033[0m"
else
    G=""; Y=""; R=""; C=""; N=""
fi

PASS=0; WARN=0; FAIL=0
ROWS=()
PLAIN_LINES=()

record_plain() { PLAIN_LINES+=("$1"); }

add_row() {
    local st="$1" chk="$2" det="$3"
    case "$st" in
        PASS) PASS=$((PASS + 1)) ;;
        WARN) WARN=$((WARN + 1)) ;;
        FAIL) FAIL=$((FAIL + 1)) ;;
    esac
    ROWS+=("${st}"$'\t'"${chk}"$'\t'"${det}")
    record_plain "[$st] $chk : $det"
}

if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    add_row "PASS" "Privileges" "Running as root"
else
    add_row "WARN" "Privileges" "Not root (run with sudo)"
fi


if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_NAME="${PRETTY_NAME:-Unknown Linux}"
else
    OS_NAME="Unknown Linux"
fi
RUNNING_KERNEL=$(uname -r)

add_row "PASS" "OS Release" "$OS_NAME"
add_row "PASS" "Kernel" "$RUNNING_KERNEL"

# Kernel alignment (running vs latest installed)
if command -v rpm >/dev/null 2>&1; then
    LATEST_KERNEL=$(rpm -q --last kernel kernel-default 2>/dev/null | head -n 1 | awk '{print $1}' | sed -E 's/^kernel(-default)?-//')
    if [ -n "$LATEST_KERNEL" ] && [ "$LATEST_KERNEL" != "$RUNNING_KERNEL" ]; then
        add_row "WARN" "Kernel Align" "Running ($RUNNING_KERNEL) != latest ($LATEST_KERNEL)"
    elif [ -n "$LATEST_KERNEL" ]; then
        add_row "PASS" "Kernel Align" "Running latest installed kernel"
    fi
elif command -v dpkg >/dev/null 2>&1; then
    LATEST_DEB_KERNEL=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%T@ %f\n' 2>/dev/null | sort -n | tail -n 1 | awk '{print $2}' | sed 's/^vmlinuz-//')
    if [ -n "$LATEST_DEB_KERNEL" ] && [ "$LATEST_DEB_KERNEL" != "$RUNNING_KERNEL" ]; then
        add_row "WARN" "Kernel Align" "Running ($RUNNING_KERNEL) != latest in /boot ($LATEST_DEB_KERNEL)"
    elif [ -n "$LATEST_DEB_KERNEL" ]; then
        add_row "PASS" "Kernel Align" "Running latest installed kernel"
    fi
fi

# Uptime / recent reboot verification
UPTIME_SEC=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
UPTIME_HRS=$((UPTIME_SEC / 3600))
UPTIME_PRETTY=$(uptime -p 2>/dev/null || uptime)
if [ "$UPTIME_HRS" -gt 24 ]; then
    add_row "WARN" "Reboot Check" "Uptime ${UPTIME_HRS}h ($UPTIME_PRETTY) - verify reboot"
else
    add_row "PASS" "Reboot Check" "Recent reboot confirmed ($UPTIME_PRETTY)"
fi

# Pending reboot / stale libraries
if [ -f /var/run/reboot-required ]; then
    add_row "FAIL" "Pending Reboot" "/var/run/reboot-required still present"
elif command -v needs-restarting >/dev/null 2>&1; then
    if ! needs-restarting -r >/dev/null 2>&1; then
        add_row "FAIL" "Pending Reboot" "needs-restarting still requires reboot"
    else
        add_row "PASS" "Pending Reboot" "No pending reboot required"
    fi
elif command -v zypper >/dev/null 2>&1; then
    SP=$(zypper ps -s 2>/dev/null | grep -cE '^[0-9]+' || true)
    if [ "$SP" -gt 0 ]; then
        add_row "WARN" "Stale Libs" "$SP process(es) using deleted files"
    else
        add_row "PASS" "Stale Libs" "0 processes holding deleted libraries"
    fi
else
    add_row "PASS" "Pending Reboot" "No pending reboot indicator"
fi

# Systemd failed units
if command -v systemctl >/dev/null 2>&1; then
    FU=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | xargs 2>/dev/null || true)
    if [ -n "$FU" ]; then
        if [ "$FU" = "mcelog.service" ]; then
            add_row "WARN" "Failed Units" "mcelog.service (VM normal)"
        else
            add_row "FAIL" "Failed Units" "$FU"
        fi
    else
        add_row "PASS" "Failed Units" "0 failed units"
    fi
fi

HOST=$(hostname -f 2>/dev/null || hostname)
TS=$(date '+%Y-%m-%d %H:%M:%S')

record_plain "================================================================================"
record_plain "Linux Post-Patch Report | $HOST | $TS"
record_plain "================================================================================"

printf "%b================================================================================%b\n" "$C" "$N"
printf "%b Linux Post-Patch Report | %s | %s%b\n" "$C" "$HOST" "$TS" "$N"
printf "%b================================================================================%b\n" "$C" "$N"
printf "%-6s | %-15s | %s\n" "STATUS" "CHECK" "DETAILS"
printf -- "-------+-----------------+--------------------------------------------------------\n"

for r in "${ROWS[@]}"; do
    IFS=$'\t' read -r st chk det <<< "$r"
    case "$st" in
        PASS) col="$G" ;;
        WARN) col="$Y" ;;
        FAIL) col="$R" ;;
        *)    col="" ;;
    esac
    printf "%b%-6s%b | %-15s | %s\n" "$col" "$st" "$N" "$chk" "$det"
done

printf -- "-------+-----------------+--------------------------------------------------------\n"
printf "SUMMARY: %bPASS=%d%b  %bWARN=%d%b  %bFAIL=%d%b\n" "$G" "$PASS" "$N" "$Y" "$WARN" "$N" "$R" "$FAIL" "$N"
record_plain "SUMMARY: PASS=$PASS  WARN=$WARN  FAIL=$FAIL"

if [ "$FAIL" -gt 0 ]; then
    SUMMARY="RESULT : $FAIL post-patch issue(s) detected. Investigate before closing Change Ticket."
    printf "%b%s%b\n" "$R" "$SUMMARY" "$N"
    EXIT_CODE=1
else
    SUMMARY="RESULT : Host passed all post-patch verification checks."
    printf "%b%s%b\n" "$G" "$SUMMARY" "$N"
    EXIT_CODE=0
fi
record_plain "$SUMMARY"

if [ "$EXPORT_REPORT" -eq 1 ]; then
    mkdir -p "$REPORT_DIR" 2>/dev/null || true
    SHORT_HOST=$(hostname -s 2>/dev/null || hostname)
    REPORT_FILE="${REPORT_DIR%/}/post-patch-report-${SHORT_HOST}-$(date '+%Y%m%d-%H%M').txt"
    {
        printf "%s\n" "${PLAIN_LINES[7]}" "${PLAIN_LINES[8]}" "${PLAIN_LINES[9]}"
        for line in "${PLAIN_LINES[@]:0:7}"; do
            printf "%s\n" "$line"
        done
        printf "%s\n" "${PLAIN_LINES[10]}" "${PLAIN_LINES[11]}"
    } > "$REPORT_FILE"
    printf "%b Report saved to: %s%b\n" "$C" "$REPORT_FILE" "$N"
fi

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    exit "$EXIT_CODE"
fi
