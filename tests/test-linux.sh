#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Runs both Linux scripts on a real systemd host. Used by GitHub Actions.
# It creates and removes two small test services, so do not run it on a real server.
set -u
cd "$(dirname "$0")/../scripts" || exit 1
ERRORS=0

# expect DESCRIPTION EXPECTED_TEXT ACTUAL_TEXT
expect() {
    if grep -Fq -- "$2" <<< "$3"; then echo "ok: $1"
    else echo "NOT OK: $1 (missing: $2)"; ERRORS=$((ERRORS + 1)); fi
}

# shellcheck disable=SC2317,SC2329   # called by trap
cleanup() {
    systemctl disable --now patch-test-ok patch-test-broken 2>/dev/null
    rm -f /etc/systemd/system/patch-test-*.service
    systemctl daemon-reload
    systemctl reset-failed 'patch-test-*' 2>/dev/null
}
trap cleanup EXIT

printf '[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' > /etc/systemd/system/patch-test-ok.service
printf '[Service]\nExecStart=/bin/false\n[Install]\nWantedBy=multi-user.target\n' > /etc/systemd/system/patch-test-broken.service
systemctl daemon-reload
systemctl enable --now patch-test-ok patch-test-broken
sleep 2

rm -rf /var/lib/patch-check
OUT=$(./post-patch-check.sh 2>&1)
expect "warns when there is no baseline" "[WARN] Baseline : Not found" "$OUT"
expect "a failed service without a baseline is a FAIL" "[FAIL] patch-test-broken.service : Failed" "$OUT"

OUT=$(./pre-patch-check.sh 2>&1); echo "$OUT"
expect "pre-check saves the baseline" "[PASS] Baseline : Saved" "$OUT"
expect "pre-check reaches the result" "RESULT:" "$OUT"

OUT=$(./post-patch-check.sh 2>&1)
expect "service that failed before is only a WARN" "[WARN] patch-test-broken.service : Already failed before patching" "$OUT"
if grep -q 'patch-test-ok' <<< "$OUT"; then echo "NOT OK: healthy service was reported"; ERRORS=$((ERRORS + 1)); fi

# A second pre-check must not replace the baseline, unless it is asked to or the baseline is old
DATA=/var/lib/patch-check
FIRST=$(cat "$DATA/baseline.txt")
sleep 1
expect "second pre-check warns" "[WARN] Baseline : Already saved at" "$(./pre-patch-check.sh 2>&1)"
expect "second pre-check changes nothing" "$FIRST" "$(cat "$DATA/baseline.txt")"
expect "--new-baseline replaces it" "[PASS] Baseline : Saved" "$(./pre-patch-check.sh --new-baseline 2>&1)"
expect "the replaced baseline is kept as a copy" "$(head -n 1 <<< "$FIRST")" "$(cat "$DATA/baseline.previous.txt")"
sed -i "s/^saved .*/saved $(date -d '30 hours ago' '+%Y-%m-%d %H:%M:%S')/" "$DATA/baseline.txt"
expect "a baseline older than 24 hours is replaced" "[PASS] Baseline : Saved" "$(./pre-patch-check.sh 2>&1)"

systemctl stop patch-test-ok
DIR=$(mktemp -d)
OUT=$(./post-patch-check.sh --report-dir "$DIR" 2>&1); CODE=$?; echo "$OUT"
expect "service that stopped is a FAIL" "[FAIL] patch-test-ok.service : Running before, not running now" "$OUT"
expect "exit code is 1 on FAIL" "1" "$CODE"
expect "report has the same result" "[FAIL] patch-test-ok.service" "$(cat "$DIR"/post-patch-report-*.txt)"

./post-patch-check.sh --wrong >/dev/null 2>&1; expect "unknown option returns 2" "2" "$?"

echo "$ERRORS problem(s)"
exit "$((ERRORS > 0))"
