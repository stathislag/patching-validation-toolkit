#!/usr/bin/env bash
# ============================================================================
# Linux Post-Patch Verification & Health Check
# Supports: SLES/openSUSE, RHEL/Oracle/AlmaLinux, Debian/Ubuntu
# Usage: ./post-patch-check.sh [--report]
# ============================================================================

set -u

GREEN="\033[0;32m"
YELLOW="\033[1;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
NC="\033[0m"

ISSUES=0
EXPORT_REPORT=0
REPORT_LINES=()

if [ "${1:-}" = "--report" ]; then
    EXPORT_REPORT=1
fi

record_line() {
    REPORT_LINES+=("$1")
}

log_pass() {
    echo -e "${GREEN}[PASS]${NC} $1 : $2"
    record_line "[PASS] $1 : $2"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1 : $2"
    record_line "[WARN] $1 : $2"
}

log_fail() {
    echo -e "${RED}[FAIL]${NC} $1 : $2"
    record_line "[FAIL] $1 : $2"
    ISSUES=$((ISSUES + 1))
}

HOSTNAME_FQDN=$(hostname -f 2>/dev/null || hostname)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

echo -e "${CYAN}============================================================${NC}"
echo -e "${CYAN} Linux Post-Patch Verification Report - ${HOSTNAME_FQDN}${NC}"
echo -e "${CYAN} Timestamp: ${TIMESTAMP}${NC}"
echo -e "${CYAN}============================================================${NC}"
record_line "Linux Post-Patch Verification Report - ${HOSTNAME_FQDN} (${TIMESTAMP})"
record_line "============================================================"

# 1. OS & Active Kernel
if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_NAME="${PRETTY_NAME:-Unknown Linux}"
else
    OS_NAME="Unknown Linux"
fi
RUNNING_KERNEL=$(uname -r)

log_pass "OS Release" "$OS_NAME"
log_pass "Active Kernel" "$RUNNING_KERNEL"

# 2. Kernel Version Alignment (Running vs Latest Installed)
if command -v rpm >/dev/null 2>&1; then
    LATEST_KERNEL=$(rpm -q --last kernel kernel-default 2>/dev/null | head -n 1 | awk '{print $1}' | sed -E 's/^kernel(-default)?-//')
    if [ -n "$LATEST_KERNEL" ] && [ "$LATEST_KERNEL" != "$RUNNING_KERNEL" ]; then
        log_warn "Kernel Alignment" "Running ($RUNNING_KERNEL) differs from latest installed ($LATEST_KERNEL) - Reboot needed"
    elif [ -n "$LATEST_KERNEL" ]; then
        log_pass "Kernel Alignment" "Running latest installed kernel ($RUNNING_KERNEL)"
    fi
elif command -v dpkg >/dev/null 2>&1; then
    LATEST_DEB_KERNEL=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%T@ %f\n' 2>/dev/null | sort -n | tail -n 1 | awk '{print $2}' | sed 's/^vmlinuz-//')
    if [ -n "$LATEST_DEB_KERNEL" ] && [ "$LATEST_DEB_KERNEL" != "$RUNNING_KERNEL" ]; then
        log_warn "Kernel Alignment" "Running ($RUNNING_KERNEL) differs from latest in /boot ($LATEST_DEB_KERNEL)"
    elif [ -n "$LATEST_DEB_KERNEL" ]; then
        log_pass "Kernel Alignment" "Running latest installed kernel ($RUNNING_KERNEL)"
    fi
fi

# 3. Uptime Check (Confirm Recent Reboot)
UPTIME_SEC=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
UPTIME_HRS=$((UPTIME_SEC / 3600))
UPTIME_PRETTY=$(uptime -p 2>/dev/null || uptime)

if [ "$UPTIME_HRS" -gt 24 ]; then
    log_warn "Reboot Verification" "Uptime is ${UPTIME_HRS}h ($UPTIME_PRETTY) - Confirm if reboot was intentionally skipped"
else
    log_pass "Reboot Verification" "Recent reboot confirmed ($UPTIME_PRETTY)"
fi

# 4. Pending Reboot / Stale Libraries
if [ -f /var/run/reboot-required ]; then
    log_fail "Pending Reboot" "/var/run/reboot-required is still present"
elif command -v needs-restarting >/dev/null 2>&1; then
    if ! needs-restarting -r >/dev/null 2>&1; then
        log_fail "Pending Reboot" "needs-restarting indicates reboot is still required"
    else
        log_pass "Pending Reboot" "No pending reboot required"
    fi
elif command -v zypper >/dev/null 2>&1; then
    STALE_PROCS=$(zypper ps -s 2>/dev/null | grep -cE '^[0-9]+' || true)
    if [ "$STALE_PROCS" -gt 0 ]; then
        log_warn "Stale Processes (zypper ps)" "$STALE_PROCS service(s) still holding deleted libraries - Restart services"
    else
        log_pass "Stale Processes (zypper ps)" "0 processes holding deleted libraries"
    fi
fi

# 5. Systemd Failed Units
if command -v systemctl >/dev/null 2>&1; then
    FAILED_UNITS=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
    if [ -n "$FAILED_UNITS" ]; then
        log_fail "Systemd Services" "Failed units detected: $FAILED_UNITS"
    else
        log_pass "Systemd Services" "All systemd units healthy (0 failed)"
    fi
fi

echo -e "${CYAN}============================================================${NC}"
if [ "$ISSUES" -gt 0 ]; then
    SUMMARY="RESULT: $ISSUES post-patch issue(s) detected. Investigate before closing Change Ticket."
    echo -e "${RED} ${SUMMARY}${NC}"
    record_line "$SUMMARY"
else
    SUMMARY="RESULT: Host passed all post-patch verification checks."
    echo -e "${GREEN} ${SUMMARY}${NC}"
    record_line "$SUMMARY"
fi

if [ "$EXPORT_REPORT" -eq 1 ]; then
    SHORT_HOST=$(hostname -s 2>/dev/null || hostname)
    REPORT_FILE="post-patch-report-${SHORT_HOST}-$(date '+%Y%m%d-%H%M').txt"
    printf "%s\n" "${REPORT_LINES[@]}" > "$REPORT_FILE"
    echo -e "${CYAN} Report saved to: ${REPORT_FILE}${NC}"
fi

if [ "$ISSUES" -gt 0 ]; then exit 1; else exit 0; fi
