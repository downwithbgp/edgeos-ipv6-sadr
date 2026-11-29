#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Regression for the qualification execution lock (test/recovery/lock.sh).
#
# A conflicting invocation must fail (exit 3) without running its command, i.e.
# before it creates or modifies any qualification resource, and the lock must be
# released after normal completion, after a failure and after the holder is
# killed. Descendants must not inherit the lock: flock -o keeps the descriptor
# out of the command, so a SIGKILL releases it immediately.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP="${TMPDIR:-/tmp}/sadr-lock-test.$$"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP"
LOCK="$TMP/qual.lock"
LOCKSH="$ROOT/test/recovery/lock.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "PASS: lock: $*"; }
bad() { fail=$((fail + 1)); echo "FAIL: lock: $*" >&2; }

cat >"$TMP/holder.sh" <<'EOF'
#!/bin/bash
echo ACQUIRED
sleep "${HOLD:-0}"
exit "${EXIT_CODE:-0}"
EOF
chmod +x "$TMP/holder.sh"
run_locked() { SADR_QUAL_LOCK="$LOCK" "$LOCKSH" bash "$TMP/holder.sh"; }

# ---- a conflicting invocation fails before running anything -----------------
start=$fail
HOLD=3 SADR_QUAL_LOCK="$LOCK" "$LOCKSH" bash "$TMP/holder.sh" >"$TMP/holder.out" 2>&1 &
holder=$!
for _i in $(seq 1 50); do [ -s "$TMP/holder.out" ] && break; sleep 0.1; done
rc=0
out=$(run_locked 2>&1) || rc=$?
[ "$rc" -eq 3 ] || bad "the conflicting invocation exited rc=$rc (want 3)"
printf '%s' "$out" | grep -q 'ACQUIRED' && bad "the conflicting invocation ran its command"
printf '%s' "$out" | grep -qi 'lock' || bad "the conflict produced no diagnostic"
wait "$holder" 2>/dev/null || true
[ "$fail" -eq "$start" ] && ok "a conflicting invocation fails before creating resources"

# ---- released after normal completion --------------------------------------
start=$fail
rc=0; run_locked >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || bad "the lock was not released after normal completion (rc=$rc)"
[ "$fail" -eq "$start" ] && ok "the lock is released after normal completion"

# ---- released after a failing execution ------------------------------------
start=$fail
rc=0; HOLD=0 EXIT_CODE=1 run_locked >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 1 ] || bad "the failing holder exited rc=$rc (want 1)"
rc=0; run_locked >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || bad "the lock was not released after a failure (rc=$rc)"
[ "$fail" -eq "$start" ] && ok "the lock is released after a failing execution"

# ---- released after the holder is killed -----------------------------------
start=$fail
HOLD=30 SADR_QUAL_LOCK="$LOCK" "$LOCKSH" bash "$TMP/holder.sh" >/dev/null 2>&1 &
li=$!
for _i in $(seq 1 50); do pgrep -f "$TMP/holder.sh" >/dev/null 2>&1 && break; sleep 0.1; done
# Kill the guarded command (the execution), not the lock wrapper: the kernel
# then releases the lock as soon as flock sees its child exit.
pkill -9 -f "$TMP/holder.sh" 2>/dev/null || true
wait "$li" 2>/dev/null || true
rc=0; run_locked >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || bad "the lock stayed held after SIGKILL (rc=$rc)"
[ "$fail" -eq "$start" ] && ok "the lock is released after the holder is killed"

# ---- the harness entry points take the lock before sourcing -----------------
start=$fail
for f in run.sh matrix.sh watchdog.sh; do
    # shellcheck disable=SC2016 # literal shell pattern being matched
    grep -Fq 'lock.sh" bash "$0" "$@"' "$ROOT/test/recovery/$f" ||
        bad "$f does not take the execution lock"
done
grep -Fq 'assert_no_stale_resources' "$ROOT/test/recovery/lib.sh" ||
    bad "the harness has no stale-resource refusal"
grep -Fq 'CREATED_NS' "$ROOT/test/recovery/lib.sh" ||
    bad "the harness cleanup is not scoped to the namespaces it created"
[ "$fail" -eq "$start" ] && ok "the entry points lock before sourcing and clean up only their own resources"

echo "lock tests: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
