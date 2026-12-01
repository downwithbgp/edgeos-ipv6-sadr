#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Integrated tests for the deployed bounded-recovery wrappers
# (r2-recover.sh and r3-recover.sh).
#
# The real cleanup scripts run against a stateful fake `ip` (R2) or a minimal
# stateful cleanup (R3), so the retry path is exercised end to end: exact-tuple
# deletion, positive-absence verification, the lock and closed-window
# semantics, and the wrapper's attempt policy including the kill-based
# fallback that is the operative EdgeOS path.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP="${TMPDIR:-/tmp}/sadr-r2-recover-test.$$"
trap 'if [ "${KEEP:-0}" != 1 ]; then rm -rf "$TMP"; fi' EXIT
mkdir -p "$TMP/runroot" "$TMP/state" "$TMP/bin"
printf '1000.00 2000.00\n' >"$TMP/uptime"

RECOVER="$ROOT/qualification/adapters/r2-recover.sh"
CLEANUP="$ROOT/qualification/adapters/r2-cleanup.sh"
SEL=fd42:901::a1
LOOKUP=21030
TERM=21031
TABLE=10001
DEST=2001:db8:2::a2
VIA=2001:db8:1::9
DEV=vxlan1
FAKE="$TMP/fake-ip"
FAKE_RULES="$TMP/state/rules"
FAKE_ROUTES="$TMP/state/routes"
FAKE_STATE="$TMP/state"
RUNROOT="$TMP/runroot"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "PASS: recover: $*"; }
bad() { fail=$((fail + 1)); echo "FAIL: recover: $*" >&2; }

cat >"$FAKE" <<'EOF'
#!/bin/bash
set -u
rules=${FAKE_RULES:?}; routes=${FAKE_ROUTES:?}; state=${FAKE_STATE:?}
printf '%s\n' "$*" >>"$state/calls.log"

inject_fail() {
    n=$(cat "$state/delcount" 2>/dev/null || echo 0)
    n=$((n + 1))
    printf '%s' "$n" >"$state/delcount"
    [ "$n" -le "${FAKE_FAIL_DEL_N:-0}" ] && return 0
    return 1
}
hang_if() {
    [ "${FAKE_HANG_DEL:-}" = "$1" ] || return 0
    sleep "${FAKE_HANG_SECONDS:-30}"
}
case "$*" in
    "-6 rule show") cat "$rules" ;;
    "-6 route show table all") cat "$routes" ;;
    "-6 route show table "*) cat "$routes" ;;
    "-6 route del unreachable default table "*)
        hang_if guard
        inject_fail && exit 2
        # grep exits 1 when it filters the last remaining route; the delete
        # itself still succeeded, so the replacement must happen regardless.
        grep -v '^unreachable default' "$routes" >"$routes.new" || true
        mv "$routes.new" "$routes" ;;
    "-6 route del "*" table "*)
        hang_if unicast
        inject_fail && exit 2
        awk -v d="$4" '{ p=$1; sub(/\/128$/, "", p); if (p != d) print }' "$routes" >"$routes.new" &&
            mv "$routes.new" "$routes" ;;
    "-6 rule del "*" pref "*)
        pref=${!#}
        hang_if rule
        if [ -n "${FAKE_FAIL_PREF:-}" ] && [ "$pref" = "$FAKE_FAIL_PREF" ]; then
            n=$(cat "$state/prefcount" 2>/dev/null || echo 0); n=$((n + 1))
            printf '%s' "$n" >"$state/prefcount"
            [ "$n" -le "${FAKE_FAIL_PREF_N:-1}" ] && exit 2
        fi
        inject_fail && exit 2
        awk -v p="$pref:" '$1 != p' "$rules" >"$rules.new" && mv "$rules.new" "$rules" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$FAKE"

write_owned_state() {
    cat >"$FAKE_RULES" <<EOF
10410:	from 2001:db8:6400::/56 lookup main suppress_prefixlength 0
10411:	from 2001:db8:6400::/56 lookup 41913
10412:	from 2001:db8:6400::/56 unreachable
10413:	from 2001:db8:6400::13 lookup 41913
10414:	from 2001:db8:6400::13 unreachable
$LOOKUP:	from $SEL lookup $TABLE
$TERM:	from $SEL unreachable
EOF
    cat >"$FAKE_ROUTES" <<EOF
$DEST via $VIA dev $DEV metric 1024 proto 194
unreachable default metric 4096 proto 194
EOF
}

STATE_SEQ=0
fresh_run() { # -> sets RUNDIR
    STATE_SEQ=$((STATE_SEQ + 1))
    RUNDIR="$RUNROOT/sadr-r2-1000-$STATE_SEQ"
    mkdir -p "$RUNDIR"
    cp "$CLEANUP" "$RUNDIR/r2-cleanup.sh"
    chmod 0755 "$RUNDIR/r2-cleanup.sh"
    rm -f "$FAKE_STATE/calls.log" "$FAKE_STATE/delcount" "$FAKE_STATE/prefcount"
    write_owned_state
}

run_recover() { # [ENV=V ...] -- args fixed
    env SADR_IP_BIN="$FAKE" SADR_RUN_ROOT="$RUNROOT" \
        FAKE_RULES="$FAKE_RULES" FAKE_ROUTES="$FAKE_ROUTES" FAKE_STATE="$FAKE_STATE" \
        SADR_UPTIME_FILE="${SADR_UPTIME_FILE:-$TMP/uptime}" \
        "$@" sh "$RECOVER" "$SEL" "$LOOKUP" "$TERM" "$TABLE" "$DEST" "$VIA" "$DEV" \
        "$RUNDIR/cleanup.log" "$RUNDIR" "${DEADLINE_EPOCH:-0}" "${MAXA:-3}" "${INTERVAL:-0}" \
        "${ATIMEOUT:-20}" "${VTIMEOUT:-10}" "${DEADLINE_UPTIME:-0}" "${BOUNDARY_UPTIME:-0}"
}

attempts() { cat "$RUNDIR/recovery-attempts.log" 2>/dev/null || true; }
owned_absent() {
    ! grep -q "^$LOOKUP:" "$FAKE_RULES" && ! grep -q "^$TERM:" "$FAKE_RULES" &&
        ! grep -q "^$DEST " "$FAKE_ROUTES" && ! grep -q '^unreachable default' "$FAKE_ROUTES"
}
no_adds() { ! grep -qE -- ' -6 (rule|route) add ' "$FAKE_STATE/calls.log"; }

start=$fail
# ---- 1. first attempt succeeds ----------------------------------------------
fresh_run
rc=0; run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "first-attempt success exited rc=$rc"
owned_absent || bad "first-attempt success left owned state"
[ -f "$RUNDIR/closed" ] || bad "the closed window is not retained"
[ "$(attempts | grep -c 'verdict=success')" -eq 1 ] || bad "expected exactly one successful attempt"
grep -q 'elapsed_source=monotonic' "$RUNDIR/recovery-attempts.log" || bad "the monotonic elapsed source is not recorded"
no_adds || bad "the wrapper issued an add operation (reinstall)"
[ "$fail" -eq "$start" ] && ok "first attempt succeeds and stops"

start=$fail
# ---- 2. first attempt fails, second succeeds --------------------------------
fresh_run
rc=0; run_recover FAKE_FAIL_DEL_N=3 || rc=$?
[ "$rc" -eq 0 ] || bad "retry after one failed attempt exited rc=$rc"
owned_absent || bad "retry after one failed attempt left owned state"
[ "$(attempts | grep -c 'verdict=retryable')" -eq 1 ] || bad "expected one retryable attempt"
[ "$(attempts | grep -c 'verdict=success')" -eq 1 ] || bad "expected the second attempt to succeed"
[ "$fail" -eq "$start" ] && ok "first attempt fails, second succeeds"

start=$fail
# ---- 3. first two attempts fail, third succeeds -----------------------------
fresh_run
rc=0; run_recover FAKE_FAIL_DEL_N=6 || rc=$?
[ "$rc" -eq 0 ] || bad "third-attempt success exited rc=$rc"
owned_absent || bad "third-attempt success left owned state"
[ "$(attempts | grep -c 'verdict=retryable')" -eq 2 ] || bad "expected two retryable attempts"
[ "$(attempts | grep -c 'verdict=success')" -eq 1 ] || bad "expected the third attempt to succeed"
[ "$(attempts | grep -c ' attempt=')" -eq 3 ] || bad "expected exactly three attempts"
[ "$fail" -eq "$start" ] && ok "first two attempts fail, third succeeds"

start=$fail
# ---- 4. all attempts fail: assets retained ----------------------------------
fresh_run
rc=0; run_recover FAKE_FAIL_DEL_N=9999 || rc=$?
[ "$rc" -eq 6 ] || bad "exhaustion exited rc=$rc (want 6)"
[ -d "$RUNDIR" ] || bad "the runtime directory was removed after exhaustion"
[ -f "$RUNDIR/r2-cleanup.sh" ] || bad "the recovery executable was removed after exhaustion"
[ -f "$RUNDIR/recovery-attempts.log" ] || bad "per-attempt evidence was lost"
[ "$(attempts | grep -c 'verdict=retryable')" -eq 3 ] || bad "expected three retryable attempts"
grep -q 'all 3 attempts failed' "$RUNDIR/recovery-attempts.log" ||
    bad "the exhaustion is not recorded"
! owned_absent || bad "state disappeared without a successful attempt"
[ "$fail" -eq "$start" ] && ok "all attempts fail, assets and evidence retained"

start=$fail
# ---- 5. partial deletion, then retry ----------------------------------------
# Attempt 1 removes the lookup, unicast and guard but cannot delete the terminal
# rule; attempt 2 completes it. This is the interrupted-cleanup shape.
fresh_run
rc=0; run_recover FAKE_FAIL_PREF="$TERM" FAKE_FAIL_PREF_N=1 || rc=$?
[ "$rc" -eq 0 ] || bad "partial-deletion retry exited rc=$rc"
owned_absent || bad "partial-deletion retry left owned state"
[ "$(attempts | grep -c 'verdict=retryable')" -eq 1 ] || bad "expected a retry after the partial deletion"
[ -f "$RUNDIR/closed" ] || bad "the closed window was lost across the partial retry"
[ "$fail" -eq "$start" ] && ok "partial deletion then retry completes"

start=$fail
# ---- 6. controller unavailable throughout recovery --------------------------
# The wrapper must not depend on the controller or the transport: any ssh use
# fails the test, and recovery still succeeds.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/ssh" <<'EOF'
#!/bin/sh
: >"$SSH_CALLED"
exit 255
EOF
chmod +x "$TMP/bin/ssh"
fresh_run
rc=0
SSH_CALLED="$TMP/state/ssh-called" PATH="$TMP/bin:$PATH" \
    run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "recovery without a controller exited rc=$rc"
[ ! -f "$TMP/state/ssh-called" ] || bad "the recovery wrapper invoked ssh"
owned_absent || bad "recovery without a controller left owned state"
[ "$fail" -eq "$start" ] && ok "recovery completes with no controller available"

start=$fail
# ---- 7. concurrent controller and watchdog recovery -------------------------
fresh_run
( run_recover FAKE_FAIL_DEL_N=0; echo $? >"$TMP/state/concurrent-a" ) &
a=$!
( run_recover FAKE_FAIL_DEL_N=0; echo $? >"$TMP/state/concurrent-b" ) &
b=$!
wait "$a"; wait "$b"
[ "$(cat "$TMP/state/concurrent-a")" -eq 0 ] || bad "concurrent recovery A did not succeed"
[ "$(cat "$TMP/state/concurrent-b")" -eq 0 ] || bad "concurrent recovery B did not succeed"
owned_absent || bad "concurrent recovery left owned state"
[ "$(attempts | grep -c 'verdict=success')" -ge 1 ] || bad "no successful attempt recorded"
[ "$fail" -eq "$start" ] && ok "concurrent controller and watchdog recovery serialize and verify"

start=$fail
# ---- 8. foreign-object conflict: intervention, no retry ---------------------
fresh_run
printf '%s:\tfrom fd42:befa::1 unreachable\n' "$LOOKUP" >>"$FAKE_RULES"
rc=0; run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 3 ] || bad "foreign-object conflict exited rc=$rc (want 3)"
[ "$(attempts | grep -c ' attempt=')" -eq 1 ] || bad "a foreign conflict was retried"
[ "$(attempts | grep -c 'verdict=intervention')" -eq 1 ] || bad "the conflict is not classified as intervention"
grep -q 'fd42:befa::1' "$FAKE_RULES" || bad "the foreign rule was not preserved"
grep -q "^$TERM:" "$FAKE_RULES" || bad "the terminal guard was removed while a lookup remained"
[ "$fail" -eq "$start" ] && ok "foreign-object conflict stops the retries and is preserved"

start=$fail
# ---- 9. hung recovery command is bounded per attempt ------------------------
fresh_run
rc=0
SECONDS=0
ATIMEOUT=2 VTIMEOUT=5 run_recover FAKE_FAIL_DEL_N=0 FAKE_HANG_DEL=unicast \
    FAKE_HANG_SECONDS=30 || rc=$?
elapsed=$SECONDS
[ "$rc" -eq 6 ] || bad "hung recovery exited rc=$rc (want 6 after bounded attempts)"
[ "$elapsed" -le 20 ] || bad "a hung attempt was not bounded (${elapsed}s)"
[ "$(attempts | grep -c 'verdict=retryable')" -eq 3 ] || bad "hung attempts were not recorded"
[ -d "$RUNDIR" ] || bad "assets were removed after bounded failures"
[ "$fail" -eq "$start" ] && ok "a hung recovery command is bounded and retried"

start=$fail
# ---- 9c. the no-timeout fallback is bounded and leaves nothing behind -------
# The target has no timeout(1): this is the path that actually runs on EdgeOS.
fresh_run
rc=0
SECONDS=0
ATIMEOUT=2 VTIMEOUT=5 run_recover SADR_TEST_FORCE_FALLBACK=1 FAKE_FAIL_DEL_N=0 \
    FAKE_HANG_DEL=unicast FAKE_HANG_SECONDS=30 || rc=$?
elapsed=$SECONDS
leftover=$(pgrep -fc "sleep 30" 2>/dev/null || true)
[ "$rc" -eq 6 ] || bad "fallback exhaustion exited rc=$rc (want 6)"
[ "$elapsed" -le 25 ] || bad "the fallback did not bound the attempt (${elapsed}s)"
[ "${leftover:-0}" -eq 0 ] || bad "a descendant of the timed-out attempt survived"
if flock -n "$RUNDIR/lock" -c true 2>/dev/null; then :; else bad "the recovery lock is still held after the fallback killed the attempt"; fi
[ -d "$RUNDIR" ] || bad "assets were removed after fallback exhaustion"
ok "the no-timeout fallback bounds the attempt, kills descendants and frees the lock"

# ---- 9b. lock acquisition is bounded and preserved --------------------------
fresh_run
flock -x "$RUNDIR/lock" -c 'sleep 3' &
holder=$!
sleep 0.2
rc=0
SECONDS=0
ATIMEOUT=10 run_recover FAKE_FAIL_DEL_N=0 || rc=$?
elapsed=$SECONDS
wait "$holder" 2>/dev/null || true
[ "$rc" -eq 0 ] || bad "recovery under a held lock exited rc=$rc"
[ "$elapsed" -ge 2 ] || bad "the lock was not actually contended (${elapsed}s)"
owned_absent || bad "recovery under a held lock left owned state"
[ "$fail" -eq "$start" ] && ok "lock acquisition is bounded and still serializes recovery"

start=$fail
# ---- 10. recovery after the qualification deadline --------------------------
fresh_run
DEADLINE_EPOCH=$(( $(date -u +%s) - 30 )) rc=0 run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "late recovery exited rc=$rc"
owned_absent || bad "late recovery left owned state (deadline expiry must not abandon it)"
grep -q 'late=1' "$RUNDIR/recovery-attempts.log" || bad "the late attempt is not recorded"
[ "$fail" -eq "$start" ] && ok "recovery continues after the deadline and records lateness"

start=$fail
# ---- 11. monotonic lateness survives a backward wall-clock step -------------
# The UTC deadline is in the future, but the target monotonic deadline has
# already passed. A backward clock step must not hide the lateness.
fresh_run
printf '1000.00 2000.00\n' >"$TMP/uptime"
BOUNDARY_UPTIME=500 DEADLINE_EPOCH=$(( $(date -u +%s) + 300 )) DEADLINE_UPTIME=900 rc=0 run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "monotonic-late recovery exited rc=$rc"
owned_absent || bad "monotonic-late recovery left owned state"
grep -q 'late=1' "$RUNDIR/recovery-attempts.log" || bad "a backward wall-clock step hid monotonic lateness"
grep -q 'deadline_mono=900' "$RUNDIR/recovery-attempts.log" || bad "the monotonic deadline is not recorded"
[ "$fail" -eq "$start" ] && ok "monotonic lateness survives a backward wall-clock step"

start=$fail
# ---- 12. a forward wall-clock step does not create false lateness -----------
# The UTC deadline is in the past, but the target monotonic deadline is still
# open. The monotonic clock is authoritative, so the attempt is on time.
fresh_run
printf '1000.00 2000.00\n' >"$TMP/uptime"
BOUNDARY_UPTIME=500 DEADLINE_EPOCH=$(( $(date -u +%s) - 30 )) DEADLINE_UPTIME=2000 rc=0 run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "monotonic-on-time recovery exited rc=$rc"
owned_absent || bad "monotonic-on-time recovery left owned state"
grep -q 'late=0' "$RUNDIR/recovery-attempts.log" || bad "a forward wall-clock step created false lateness"
[ "$fail" -eq "$start" ] && ok "monotonic on-time survives a forward wall-clock step"

start=$fail
# ---- 13. a missing monotonic clock falls back to UTC, never blocks recovery --
fresh_run
BOUNDARY_UPTIME=500 DEADLINE_EPOCH=$(( $(date -u +%s) - 30 )) DEADLINE_UPTIME=2000 \
    SADR_UPTIME_FILE="$TMP/no-such-uptime" rc=0 run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "UTC-fallback recovery exited rc=$rc"
owned_absent || bad "UTC-fallback recovery left owned state"
grep -q 'monotonic clock unavailable' "$RUNDIR/recovery-attempts.log" || bad "the UTC fallback is not recorded"
grep -q 'late=1' "$RUNDIR/recovery-attempts.log" || bad "the UTC fallback did not detect the expired epoch"
[ "$fail" -eq "$start" ] && ok "a missing monotonic clock falls back to UTC and still recovers"

start=$fail
# ---- 14. a monotonic reset (reboot) is never read as on-time ----------------
# /proc/uptime is below the boundary base, so the run cannot be compared with
# the deadline. The wrapper must fail closed (late=1) and still recover.
fresh_run
printf '1000.00 2000.00\n' >"$TMP/uptime"
BOUNDARY_UPTIME=5000 DEADLINE_UPTIME=5100 DEADLINE_EPOCH=$(( $(date -u +%s) + 300 )) \
    rc=0 run_recover FAKE_FAIL_DEL_N=0 || rc=$?
[ "$rc" -eq 0 ] || bad "monotonic-reset recovery exited rc=$rc"
owned_absent || bad "monotonic-reset recovery left owned state"
grep -q 'late=1' "$RUNDIR/recovery-attempts.log" || bad "a monotonic reset was read as on-time"
grep -q 'monotonic clock below the boundary' "$RUNDIR/recovery-attempts.log" || bad "the monotonic reset is not recorded"
[ "$fail" -eq "$start" ] && ok "a monotonic reset is fail-closed and still recovers"

start=$fail
# ---- 15. R3 wrapper: success, intervention, fallback and lateness -----------
# The R3 wrapper is a separate deployed binding with two tables and three
# rules. These cases drive its own executable (not the R2 wrapper) through a
# stateful deployed cleanup, so the R3 attempt policy and kill-based fallback
# are covered without a real router.
R3_RECOVER="$ROOT/qualification/adapters/r3-recover.sh"
R3RUN="$RUNROOT/sadr-r3-1000-1"
fresh_r3() {
    rm -rf "$R3RUN"
    mkdir -p "$R3RUN"
    cat >"$R3RUN/r3-cleanup.sh" <<'EOF'
#!/bin/sh
set -u
dir=$(dirname "$0")
case "${1:-}" in
    --verify)
        [ ! -e "$dir/owned" ]
        exit $?
        ;;
esac
# The real cleanup takes the same lock. Holding it while the attempt hangs
# proves the wrapper's kill path releases the lock (including descendants).
exec 9>"$dir/lock" || exit 2
flock -x 9 2>/dev/null || exit 2
if [ "${FAKE_CLEANUP_RC:-0}" = 3 ]; then exit 3; fi
[ "${FAKE_HANG_CLEANUP:-0}" = 1 ] && sleep "${FAKE_HANG_SECONDS:-30}"
printf 'closed\n' >"$dir/closed"
rm -f "$dir/owned"
exit "${FAKE_CLEANUP_RC:-0}"
EOF
    chmod +x "$R3RUN/r3-cleanup.sh"
    : >"$R3RUN/owned"
    rm -f "$R3RUN/recovery-attempts.log" "$R3RUN/cleanup.log"
}
run_r3_recover() {
    env SADR_RUN_ROOT="$RUNROOT" SADR_UPTIME_FILE="${SADR_UPTIME_FILE:-$TMP/uptime}" \
        "$@" sh "$R3_RECOVER" "$SEL" 21029 21030 21031 10000 10001 \
        "$DEST/128" 2001:db8:1::/64 "$VIA" "$DEV" "$DEV" \
        "$R3RUN/cleanup.log" "$R3RUN" "${DEADLINE_EPOCH:-0}" "${MAXA:-3}" "${INTERVAL:-0}" \
        "${ATIMEOUT:-20}" "${VTIMEOUT:-10}" "${DEADLINE_UPTIME:-0}" "${BOUNDARY_UPTIME:-0}"
}
r3_attempts() { cat "$R3RUN/recovery-attempts.log" 2>/dev/null || true; }

fresh_r3
rc=0; run_r3_recover FAKE_CLEANUP_RC=0 || rc=$?
[ "$rc" -eq 0 ] || bad "R3 first-attempt success exited rc=$rc"
[ ! -e "$R3RUN/owned" ] || bad "R3 first-attempt success left owned state"
[ -f "$R3RUN/closed" ] || bad "R3 cleanup did not close the window"
[ "$(r3_attempts | grep -c 'verdict=success')" -eq 1 ] || bad "R3 success was not recorded once"
grep -q 'elapsed_source=monotonic' "$R3RUN/recovery-attempts.log" ||
    bad "the R3 monotonic elapsed source is not recorded"
[ "$fail" -eq "$start" ] && ok "R3 wrapper recovers on the first attempt"

start=$fail
fresh_r3
rc=0; run_r3_recover FAKE_CLEANUP_RC=3 || rc=$?
[ "$rc" -eq 3 ] || bad "R3 foreign-object conflict exited rc=$rc (want 3)"
[ "$(r3_attempts | grep -c ' attempt=')" -eq 1 ] || bad "the R3 conflict was retried"
[ "$(r3_attempts | grep -c 'verdict=intervention')" -eq 1 ] || bad "the R3 conflict is not classified as intervention"
[ -e "$R3RUN/owned" ] || bad "the R3 conflict removed owned state"
[ "$fail" -eq "$start" ] && ok "R3 foreign-object conflict stops the retries"

start=$fail
fresh_r3
rc=0
SECONDS=0
ATIMEOUT=1 VTIMEOUT=1 run_r3_recover SADR_TEST_FORCE_FALLBACK=1 FAKE_HANG_CLEANUP=1 \
    FAKE_HANG_SECONDS=30 || rc=$?
elapsed=$SECONDS
leftover=$(pgrep -fc "sleep 30" 2>/dev/null || true)
[ "$rc" -eq 6 ] || bad "R3 fallback exhaustion exited rc=$rc (want 6)"
[ "$elapsed" -le 20 ] || bad "the R3 fallback did not bound the attempts (${elapsed}s)"
[ "${leftover:-0}" -eq 0 ] || bad "a descendant of the timed-out R3 attempt survived"
[ "$(r3_attempts | grep -c 'verdict=retryable')" -eq 3 ] || bad "R3 retryable attempts were not recorded"
[ -e "$R3RUN/r3-cleanup.sh" ] || bad "R3 recovery assets were removed after exhaustion"
if flock -n "$R3RUN/lock" -c true 2>/dev/null; then :; else bad "the R3 recovery lock is still held after the fallback killed the attempt"; fi
[ "$fail" -eq "$start" ] && ok "the R3 no-timeout fallback bounds attempts, kills descendants and frees the lock"

start=$fail
fresh_r3
DEADLINE_EPOCH=$(( $(date -u +%s) - 30 ))
rc=0
run_r3_recover FAKE_CLEANUP_RC=0 || rc=$?
[ "$rc" -eq 0 ] || bad "R3 late recovery exited rc=$rc"
[ ! -e "$R3RUN/owned" ] || bad "R3 late recovery left owned state"
grep -q 'late=1' "$R3RUN/recovery-attempts.log" || bad "the R3 late attempt is not recorded"
[ "$fail" -eq "$start" ] && ok "R3 recovery continues after the deadline and records lateness"

echo "recover tests: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
