#!/usr/bin/env bash
# ============================================================================
# Linux Pre-Patch Health & Readiness Check
# Supports: SLES/openSUSE, RHEL/Oracle/AlmaLinux/CentOS, Debian/Ubuntu
# Usage: sudo ./pre-patch-check.sh [--no-color]
# ============================================================================

set -u

NO_COLOR=0
for arg in "$@"; do
    case "$arg" in
        --no-color) NO_COLOR=1 ;;
        -h|--help)
            echo "Usage: sudo $0 [--no-color]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

if [ "$SHOW_HELP" -eq 1 ]; then
    echo "Usage: sudo $0 [--no-color]"
    if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
        exit 0
    fi
    return 0 2>/dev/null || true
fi

if [ "$INVALID_ARG" -eq 1 ]; then
    if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
        exit 2
    fi
    return 2 2>/dev/null || true
fi

if [ "$NO_COLOR" -eq 0 ] && [ -t 1 ]; then
    G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; C="\033[0;36m"; N="\033[0m"
else
    G=""; Y=""; R=""; C=""; N=""
fi

PASS=0; WARN=0; FAIL=0
ROWS=()

add_row() {
    local st="$1" chk="$2" det="$3"
    case "$st" in
        PASS) PASS=$((PASS + 1)) ;;
        WARN) WARN=$((WARN + 1)) ;;
        FAIL) FAIL=$((FAIL + 1)) ;;
    esac
    ROWS+=("${st}"$'\t'"${chk}"$'\t'"${det}")
}

mb_human() {
    local mb="$1"
    if [ "$mb" -ge 1024 ]; then
        awk -v m="$mb" 'BEGIN { printf "%.1f GB", m / 1024 }'
    else
        printf "%s MB" "$mb"
    fi
}

if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    add_row "PASS" "Privileges" "Running as root"
else
    add_row "WARN" "Privileges" "Not root (run with sudo)"
fi

if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    add_row "PASS" "OS Release" "${PRETTY_NAME:-Unknown Linux}"
else
    add_row "WARN" "OS Release" "Unknown Linux"
fi

add_row "PASS" "Kernel" "$(uname -r)"
add_row "PASS" "Uptime" "$(uptime -p 2>/dev/null || uptime)"

if [ -r /proc/meminfo ]; then
    MT=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    MA=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    if [ -n "${MT:-}" ] && [ -n "${MA:-}" ] && [ "$MT" -gt 0 ]; then
        PCT=$((MA * 100 / MT))
        MSG="$(mb_human $((MA / 1024))) free / $(mb_human $((MT / 1024))) (${PCT}%)"
        if [ "$PCT" -lt 10 ]; then
            add_row "WARN" "Memory" "$MSG"
        else
            add_row "PASS" "Memory" "$MSG"
        fi
    fi
fi

ROOT_MB=$(df -Pm / 2>/dev/null | awk 'NR==2 {print $4}')
ROOT_PCT=$(df -P / 2>/dev/null | awk 'NR==2 {print $5}')
ROOT_H="N/A"
if [[ "${ROOT_MB:-}" =~ ^[0-9]+$ ]]; then
    ROOT_H=$(mb_human "$ROOT_MB")
    if [ "$ROOT_MB" -lt 2048 ]; then
        add_row "FAIL" "Disk (/)" "${ROOT_H} free (${ROOT_PCT} used)"
    elif [ "$ROOT_MB" -lt 5120 ]; then
        add_row "WARN" "Disk (/)" "${ROOT_H} free (${ROOT_PCT} used)"
    else
        add_row "PASS" "Disk (/)" "${ROOT_H} free (${ROOT_PCT} used)"
    fi
else
    add_row "FAIL" "Disk (/)" "Unable to read /"
fi

if mountpoint -q /boot 2>/dev/null; then
    BOOT_MB=$(df -Pm /boot 2>/dev/null | awk 'NR==2 {print $4}')
    BOOT_PCT=$(df -P /boot 2>/dev/null | awk 'NR==2 {print $5}')
    if [[ "${BOOT_MB:-}" =~ ^[0-9]+$ ]]; then
        BOOT_H=$(mb_human "$BOOT_MB")
        if [ "$BOOT_MB" -lt 150 ]; then
            add_row "FAIL" "Disk (/boot)" "${BOOT_H} free (${BOOT_PCT} used)"
        elif [ "$BOOT_MB" -lt 300 ]; then
            add_row "WARN" "Disk (/boot)" "${BOOT_H} free (${BOOT_PCT} used)"
        else
            add_row "PASS" "Disk (/boot)" "${BOOT_H} free (${BOOT_PCT} used)"
        fi
    fi
else
    add_row "PASS" "Disk (/boot)" "Shares / (${ROOT_H} free)"
fi

LOCK_FOUND=0
for p in /var/run/yum.pid /run/yum.pid /var/run/dnf.pid /run/dnf.pid /var/run/zypp.pid /run/zypp.pid; do
    if [ -f "$p" ]; then
        PID=$(cat "$p" 2>/dev/null || true)
        if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
            add_row "FAIL" "Pkg Locks" "Active lock $p (PID$PID)"
            LOCK_FOUND=1
        fi
    fi
done
if command -v fuser >/dev/null 2>&1; then
    for lf in /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock /var/lib/rpm/.rpm.lock; do
        if [ -f "$lf" ] && fuser "$lf" >/dev/null 2>&1; then
            add_row "FAIL" "Pkg Locks" "Held by process: $lf"
            LOCK_FOUND=1
        fi
    done
fi
if [ "$LOCK_FOUND" -eq 0 ]; then
    add_row "PASS" "Pkg Locks" "No active locks"
fi

if [ -f /var/run/reboot-required ]; then
    add_row "WARN" "Reboot" "/var/run/reboot-required present"
elif command -v needs-restarting >/dev/null 2>&1; then
    if needs-restarting -r >/dev/null 2>&1; then
        add_row "PASS" "Reboot" "Not required"
    else
        add_row "WARN" "Reboot" "needs-restarting requests reboot"
    fi
elif command -v zypper >/dev/null 2>&1; then
    SP=$(zypper ps -s 2>/dev/null | grep -cE '^[0-9]+' || true)
    if [ "$SP" -gt 0 ]; then
        add_row "WARN" "Reboot" "$SP stale process(es)"
    else
        add_row "PASS" "Reboot" "No stale processes"
    fi
else
    add_row "PASS" "Reboot" "No pending indicator"
fi

if command -v timedatectl >/dev/null 2>&1; then
    NTP=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    if [ "$NTP" = "yes" ]; then
        add_row "PASS" "NTP Sync" "Synchronized"
    else
        add_row "WARN" "NTP Sync" "Not synchronized"
    fi
elif command -v chronyc >/dev/null 2>&1; then
    if chronyc tracking 2>/dev/null | grep -qi "Leap status.*Normal"; then
        add_row "PASS" "NTP Sync" "Synchronized (chronyc)"
    else
        add_row "WARN" "NTP Sync" "Check chronyc"
    fi
fi

if command -v systemctl >/dev/null 2>&1; then
    FU=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | xargs 2>/dev/null || true)
    if [ -n "$FU" ]; then
        if [ "$FU" = "mcelog.service" ]; then
            add_row "WARN" "Failed Units" "mcelog.service (VM normal)"
        else
            add_row "WARN" "Failed Units" "$FU"
        fi
    else
        add_row "PASS" "Failed Units" "0 failed"
    fi
fi

HOST=$(hostname -f 2>/dev/null || hostname)
printf "%b================================================================================%b\n" "$C" "$N"
printf "%b Linux Pre-Patch Report | %s | %s%b\n" "$C" "$HOST" "$(date '+\%Y-\%m-\%d \%H:\%M:\%S')" "$N"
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

if [ "$FAIL" -gt 0 ]; then
    printf "%bRESULT : %d blocking issue(s) found.%b\n" "$R" "$FAIL" "$N"
    EXIT_CODE=1
else
    printf "%bRESULT : Passed critical pre-patch checks.%b\n" "$G" "$N"
    EXIT_CODE=0
fi

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    exit "$EXIT_CODE"
fi
