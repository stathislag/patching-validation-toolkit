#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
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
BASELINE=/var/lib/patch-check/baseline.txt   # written by pre-patch-check.sh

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

# before KEY: values saved under KEY by the pre-check, or nothing
before() { sed -n "s/^$1 //p" "$BASELINE" 2>/dev/null; }

LINE=$(printf '=%.0s' {1..60})
say 36 "$LINE"
say 36 "Linux Post-Patch Report - $(hostname -f 2>/dev/null || uname -n) ($(date '+%Y-%m-%d %H:%M:%S'))"
say 36 "$LINE"

if [ "$(id -u)" -eq 0 ]; then result PASS "Privileges" "Running as root"
else result FAIL "Privileges" "Run with sudo, some checks need root"; fi

# shellcheck disable=SC1091
result PASS "OS Release" "$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Unknown Linux}")"

SAVED=$(before saved)
if [ -z "$SAVED" ]; then result WARN "Baseline" "Not found - run pre-patch-check.sh before patching to see what changed"
elif [ "$(date -d "$SAVED" +%s)" -lt "$(date -d '7 days ago' +%s)" ]; then result WARN "Baseline" "Old, from $SAVED"
else result PASS "Baseline" "Comparing with $SAVED"; fi

RUNNING=$(uname -r)
WAS=$(before kernel)
if [ -z "$WAS" ]; then WAS=""; elif [ "$WAS" = "$RUNNING" ]; then WAS=", same as before"; else WAS=", was $WAS"; fi
LATEST=$(latest_kernel "$RUNNING")
if [ -z "$LATEST" ]; then result WARN "Kernel" "$RUNNING (no installed kernel found in /boot to compare)"
elif [ "$LATEST" = "$RUNNING" ]; then result PASS "Kernel" "$RUNNING (latest installed$WAS)"
else result WARN "Kernel" "Running $RUNNING, latest installed is $LATEST$WAS"; fi

HOURS=$(awk '{print int($1 / 3600)}' /proc/uptime)
if [ "$HOURS" -gt 24 ]; then result WARN "Reboot" "Up ${HOURS}h - was the reboot skipped?"
else result PASS "Reboot" "Up ${HOURS}h"; fi

FREE=$(df -Pm / | awk 'NR==2 {print $4}')
WAS=$(before disk)
STATUS=PASS
if [ "$FREE" -lt 2048 ]; then STATUS=FAIL; elif [ "$FREE" -lt 5120 ]; then STATUS=WARN; fi
result "$STATUS" "Disk (/)" "$FREE MB free${WAS:+ (was $WAS MB)}"

REASON=$(reboot_reason)
if [ -n "$REASON" ]; then result FAIL "Pending Reboot" "Another reboot is needed ($REASON)"
elif command -v yum >/dev/null && ! command -v needs-restarting >/dev/null; then
    result WARN "Pending Reboot" "Could not check, needs-restarting is missing (install dnf-utils)"
else result PASS "Pending Reboot" "None"; fi

if command -v zypper >/dev/null; then
    OUTPUT=$(zypper ps -s 2>/dev/null); CODE=$?
    STALE=$(grep -cE '^[0-9]+' <<< "$OUTPUT")
    # zypper codes from 100 up are information, not errors
    if [ "$CODE" -gt 0 ] && [ "$CODE" -lt 100 ]; then result WARN "Stale Processes" "Could not check, zypper ps failed (is lsof installed?)"
    elif [ "$STALE" -gt 0 ]; then result WARN "Stale Processes" "$STALE still using deleted files (see: zypper ps -s)"
    else result PASS "Stale Processes" "None"; fi
fi

# Services: list only the failed ones and the ones that ran before and do not run now
if [ -d /run/systemd/system ]; then
    if [ "$(systemctl is-system-running)" = "starting" ]; then
        result WARN "Boot" "Services are still starting, run this again in a few minutes"
    fi
    PROBLEMS=$( { failed_services; comm -23 <(before running | sort -u) <(running_services); } | sort -u)
    while read -r unit; do
        [ -n "$unit" ] || continue
        if before failed | grep -Fxq -- "$unit"; then
            result WARN "$unit" "Already failed before patching"
        elif before running | grep -Fxq -- "$unit"; then
            result FAIL "$unit" "Running before, not running now (see: journalctl -u $unit -b)"
        elif [ "$unit" = "mcelog.service" ]; then
            result WARN "$unit" "Failed (normal on VMs)"
        else
            result FAIL "$unit" "Failed (see: journalctl -u $unit -b)"
        fi
    done <<< "$PROBLEMS"
    if [ -n "$PROBLEMS" ]; then :
    elif [ -n "$SAVED" ]; then result PASS "Services" "All $(before running | grep -c .) services from the baseline are running"
    else result PASS "Services" "None failed"; fi
fi

say 36 "$LINE"
if [ "$FAILS" -gt 0 ]; then say 31 "RESULT: $FAILS issue(s) found. Investigate before closing the Change Ticket."
else say 32 "RESULT: Host passed all post-patch checks."; fi

if [ -n "$REPORT_DIR" ]; then
    FILE="${REPORT_DIR%/}/post-patch-report-$(hostname -s 2>/dev/null || uname -n)-$(date '+%Y%m%d-%H%M').txt"
    if mkdir -p "$REPORT_DIR" && printf '%s' "$REPORT" > "$FILE"; then echo "Report saved to: $FILE"
    else echo "Report NOT saved: $FILE" >&2; fi
fi

# When pasted into a shell, do not close it
if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then exit "$((FAILS > 0))"; fi
