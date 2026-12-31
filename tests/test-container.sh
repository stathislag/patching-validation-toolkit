#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Checks that both Linux scripts run without errors on a distribution.
# There is no systemd here, so services are tested in test-linux.sh instead.
set -u
cd "$(dirname "$0")/../scripts" || exit 1
ERRORS=0
for script in pre-patch-check.sh post-patch-check.sh; do
    STDERR=$(mktemp)
    OUT=$(bash "./$script" 2>"$STDERR"); CODE=$?
    echo "$OUT"
    if ! grep -q '^RESULT:' <<< "$OUT"; then echo "NOT OK: $script did not finish"; ERRORS=1; fi
    if [ "$CODE" -gt 1 ]; then echo "NOT OK: $script returned $CODE"; ERRORS=1; fi
    if [ -s "$STDERR" ]; then echo "NOT OK: $script printed errors:"; cat "$STDERR"; ERRORS=1; fi
done
exit "$ERRORS"
