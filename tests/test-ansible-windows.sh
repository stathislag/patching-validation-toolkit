#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Runs the playbooks from WSL over WinRM against the Windows host. Used by GitHub Actions.
# Needs TEST_USER and TEST_PASSWORD, a local administrator made for this test.
set -u
cd "$(dirname "$0")/../ansible" || exit 1
ERRORS=0
expect() {
    if grep -Fq -- "$2" <<< "$3"; then echo "ok: $1"
    else echo "NOT OK: $1 (missing: $2)"; ERRORS=$((ERRORS + 1)); fi
}

INVENTORY=$(mktemp)
printf '[windows]\nwin-up ansible_host=127.0.0.1\nwin-down ansible_host=127.0.0.1 ansible_port=1\n[windows:vars]\nansible_connection=winrm\nansible_port=5985\nansible_winrm_transport=ntlm\nansible_user=%s\nansible_password=%s\n' "$TEST_USER" "$TEST_PASSWORD" > "$INVENTORY"
service() { powershell.exe -NoProfile -Command "$1" < /dev/null; }

service 'Set-Service Spooler -StartupType Automatic; Start-Service Spooler'
ansible-playbook -i "$INVENTORY" pre-check.yml --limit win-up
expect "pre-check saved the baseline" "[PASS] Baseline : " "$(tr -d '\r' < reports/pre-check/win-up.txt)"

service 'Stop-Service Spooler -Force'
OUT=$(ansible-playbook -i "$INVENTORY" post-check.yml 2>&1); CODE=$?; echo "$OUT"
expect "stopped service is in the summary" "[Spooler] : Running before, not running now" "$OUT"
expect "server that is up shows FAIL" "FAIL  win-up" "$OUT"
expect "server that is down shows ERROR" "ERROR win-down" "$OUT"
expect "exit code is not 0 when a server needs attention" "exit 2" "exit $CODE"

service 'Start-Service Spooler'
rm -rf reports "$INVENTORY"
echo "$ERRORS problem(s)"
exit "$((ERRORS > 0))"
