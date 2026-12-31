#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Runs the playbooks over real SSH against this host. Used by GitHub Actions.
# It adds an SSH key and a small test service, so do not run it on a real server.
set -u
cd "$(dirname "$0")/../ansible" || exit 1
ERRORS=0
expect() {
    if grep -Fq -- "$2" <<< "$3"; then echo "ok: $1"
    else echo "NOT OK: $1 (missing: $2)"; ERRORS=$((ERRORS + 1)); fi
}

mkdir -p ~/.ssh && chmod 700 ~/.ssh
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
ssh-keyscan -H 127.0.0.1 >> ~/.ssh/known_hosts 2>/dev/null

INVENTORY=$(mktemp)
printf '[linux]\nsrv-up ansible_host=127.0.0.1\nsrv-down ansible_host=127.0.0.1 ansible_port=1\n' > "$INVENTORY"
printf '[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' | sudo tee /etc/systemd/system/patch-test-ansible.service >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now patch-test-ansible
sudo rm -rf /var/lib/patch-check

OUT=$(ansible-playbook -i "$INVENTORY" pre-check.yml --limit srv-up 2>&1); CODE=$?; echo "$OUT"
expect "pre-check works for the server that is up" "exit 0" "exit $CODE"
expect "pre-check saved the baseline" "[PASS] Baseline : Saved" "$(cat reports/pre-check/srv-up.txt)"

sudo systemctl stop patch-test-ansible
OUT=$(ansible-playbook -i "$INVENTORY" post-check.yml 2>&1); CODE=$?; echo "$OUT"
expect "stopped service is in the summary" "[FAIL] patch-test-ansible.service : Running before, not running now" "$OUT"
expect "server that is up shows FAIL" "FAIL  srv-up" "$OUT"
expect "server that is down shows ERROR" "ERROR srv-down" "$OUT"
expect "exit code is not 0 when a server needs attention" "exit 2" "exit $CODE"

sudo systemctl disable --now patch-test-ansible
sudo rm /etc/systemd/system/patch-test-ansible.service
rm -rf reports "$INVENTORY"
echo "$ERRORS problem(s)"
exit "$((ERRORS > 0))"
