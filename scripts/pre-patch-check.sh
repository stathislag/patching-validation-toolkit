#!/usr/bin/env bash
# ============================================================================
# Linux Pre-Patch Health & Readiness Check
# Supports: SLES/openSUSE, RHEL/Oracle/AlmaLinux, Debian/Ubuntu
# ============================================================================

set -u

GREEN="\033[0;32m"
YELLOW="\033[1;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
NC="\033[0m"

ISSUES=0

log_pass() { echo -e "${GREEN}[PASS]${NC} $1 : $2"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1 : $2"; }
log_fail() { echo -e "${RED}[FAIL]${NC} $1 : $2"; ISSUES=$((ISSUES + 1)); }

echo -e "${CYAN}============================================================${NC}"
echo -e "${CYAN} Linux Pre-Patch Validation Report - $(hostname -f 2>/dev/null || hostname)${NC}"
echo -e "${CYAN} Timestamp: $(date '+%Y-%m-%d %H:%M:%S')${NC}"
echo -e "${CYAN}============================================================${NC}"

# 1. OS & Kernel Info
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_NAME="${PRETTY_NAME:-Unknown}"
    OS_ID="${ID:-unknown}"
else
    OS_NAME="Unknown Linux"
    OS_ID="unknown"
fi
KERNEL=$(uname -r)
UPTIME=$(uptime -p 2>/dev/null || uptime)

log_pass "OS Release" "$OS_NAME"
log_pass "Running Kernel" "$KERNEL"
log_pass "System Uptime" "$UPTIME"

# 2. Disk Space Check (/ and /boot)
ROOT_AVAIL_MB=$(df -Pm / | awk 'NR==2 {print $4}')
ROOT_USE_PCT=$(df -P / | awk 'NR==2 {print $5}')
if [ "$ROOT_AVAIL_MB" -lt 2048 ]; then
    log_fail "Disk Space (/)" "${ROOT_AVAIL_MB} MB free (${ROOT_USE_PCT} used) - Critically low"
elif [ "$ROOT_AVAIL_MB" -lt 5120 ]; then
    log_warn "Disk Space (/)" "${ROOT_AVAIL_MB} MB free (${ROOT_USE_PCT} used) - Low free space"
else
    log_pass "Disk Space (/)" "${ROOT_AVAIL_MB} MB free (${ROOT_USE_PCT} used)"
fi

if mountpoint -q /boot 2>/dev/null; then
    BOOT_AVAIL_MB=$(df -Pm /boot | awk 'NR==2 {print $4}')
    BOOT_USE_PCT=$(df -P /boot | awk 'NR==2 {print $5}')
    if [ "$BOOT_AVAIL_MB" -lt 150 ]; then
        log_fail "Disk Space (/boot)" "${BOOT_AVAIL_MB} MB free (${BOOT_USE_PCT} used) - Kernel update may fail"
    elif [ "$BOOT_AVAIL_MB" -lt 300 ]; then
        log_warn "Disk Space (/boot)" "${BOOT_AVAIL_MB} MB free (${BOOT_USE_PCT} used)"
    else
        log_pass "Disk Space (/boot)" "${BOOT_AVAIL_MB} MB free (${BOOT_USE_PCT} used)"
    fi
fi

# 3. Package Manager Lock Files
LOCK_FOUND=0
for lockfile in /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/run/yum.pid /var/run/zypp.pid; do
    if [ -f "$lockfile" ]; then
        log_fail "Package Lock" "Active lock detected at $lockfile"
        LOCK_FOUND=1
    fi
done
[ "$LOCK_FOUND" -eq 0 ] && log_pass "Package Manager Locks" "No active lock files found"

# 4. Pending Reboot / Stale Libraries Check
if [ -f /var/run/reboot-required ]; then
    log_warn "Pending Reboot" "/var/run/reboot-required exists"
elif command -v needs-restarting >/dev/null 2>&1; then
    needs-restarting -r >/dev/null 2>&1
    if [ $? -eq 1 ]; then
        log_warn "Pending Reboot" "needs-restarting reports a reboot is required"
    else
        log_pass "Pending Reboot" "No pending reboot required"
    fi
elif command -v zypper >/dev/null 2>&1; then
    STALE_PROCS=$(zypper ps -s 2>/dev/null | grep -E '^[0-9]+' | wc -l)
    if [ "$STALE_PROCS" -gt 0 ]; then
        log_warn "Stale Processes (zypper ps)" "$STALE_PROCS process(es) using deleted files"
    else
        log_pass "Stale Processes (zypper ps)" "None detected"
    fi
fi

# 5. Systemd Failed Units
if command -v systemctl >/dev/null 2>&1; then
    FAILED_UNITS=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
    if [ -n "$FAILED_UNITS" ]; then
        log_warn "Systemd Failed Units" "$FAILED_UNITS"
    else
        log_pass "Systemd Health" "0 failed units"
    fi
fi

echo -e "${CYAN}============================================================${NC}"
if [ "$ISSUES" -gt 0 ]; then
    echo -e "${RED} RESULT: $ISSUES blocking issue(s) found. Resolve before patching.${NC}"
    exit 1
else
    echo -e "${GREEN} RESULT: Host passed critical pre-patch checks.${NC}"
    exit 0
fi
