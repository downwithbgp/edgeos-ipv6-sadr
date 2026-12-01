#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Phase VI-H failure-injection matrix over the disposable real-kernel
# environment. Every scenario runs the real reviewed scripts, injects exactly
# one failure at exactly one point, and then states the resulting kernel state
# from plain `ip` reads in the target namespace — never from the adapter's own
# verdict, and never from its exit status alone.
#
# Injection seams (see lib.sh):
#   SADR_INJ_FAIL / SADR_INJ_FAIL_N      a matching device command fails
#   SADR_INJ_FAIL2                       a second device command that must fail
#   SADR_INJ_AFTER / SADR_INJ_AFTER_N    arm the next command after a match
#   SADR_INJ_AFTER_ACTION                fail | dead | ipmode:<m> | breakcleanup
#   SADR_TEST_IP_MODE=once:<mode>        a one-shot kernel-level failure
#
# Evidence: $SADR_RECOVERY_EVIDENCE/matrix/<scenario>/{record.json,adapter-result.json,logs}
set -euo pipefail
if [ "${SADR_QUAL_LOCKED:-0}" != 1 ]; then
    export SADR_QUAL_LOCKED=1
    exec "$(cd "$(dirname "$0")" && pwd)/lock.sh" bash "$0" "$@"
fi
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

MATRIX=""
only_selected() { # name
    [ -z "${SADR_MATRIX_ONLY:-}" ] && return 0
    case ",${SADR_MATRIX_ONLY}," in *",$1,"*) return 0 ;; esac
    return 1
}
SNAP_FILE="$TMP/inj/snapshot.txt"

result_field() { # json key-path
    python3 - "$1" "$2" <<'PY' 2>/dev/null || true
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
for part in sys.argv[2].split("."):
    if not isinstance(d, dict):
        d = None
        break
    d = d.get(part)
print("" if d is None else d)
PY
}

ks_field() { # json key
    printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$2"
}

record() { # name expect injection rc before after verdict class failure t0 t1
    local name=$1 expect=$2 injection=$3 rc=$4 before=$5 after=$6 verdict=$7 class=$8 failure=$9
    local t0=${10} t1=${11} dir="$MATRIX/$name"
    python3 - "$dir/record.json" "$RECORDS" "$name" "$expect" "$injection" "$rc" "$before" "$after" \
        "$verdict" "$class" "$failure" "$t0" "$t1" "${SNAP_FILE:-/dev/null}" <<'PY'
import json, os, sys
(dst, recs, name, expect, inj, rc, before, after, verdict, cls, failure, t0, t1, snap) = sys.argv[1:]
at_injection = ""
if os.path.exists(snap):
    at_injection = open(snap, encoding="utf-8").read()
d = {
    "scenario": name,
    "injection": inj,
    "expected": expect,
    "adapter_exit": int(rc),
    "kernel_before_recovery": json.loads(before),
    "kernel_at_injection": at_injection,
    "kernel_after_recovery": json.loads(after),
    "adapter_recovery_verdict": verdict,
    "adapter_failure_class": cls,
    "adapter_failure": failure,
    "started_epoch": int(t0),
    "finished_epoch": int(t1),
    "duration_seconds": int(t1) - int(t0),
}
open(dst, "w", encoding="utf-8").write(json.dumps(d, indent=1) + "\n")
open(recs, "a", encoding="utf-8").write(json.dumps(d) + "\n")
PY
}

stage_status() { # stages-file stage
    python3 - "$1" "$2" <<'PYSTAGE'
import json, sys
try:
    for line in open(sys.argv[1], encoding="utf-8"):
        d = json.loads(line)
        if d.get("stage") == sys.argv[2] and d.get("event") == "done":
            print(d.get("status", ""))
except FileNotFoundError:
    pass
PYSTAGE
}

timer_armed_state() { case "$KS_TIMER" in */active) return 0 ;; *) return 1 ;; esac; }

# polling loops are inlined so no shell function is invoked indirectly

assert_protected() { # independent protected-state invariant
    local ok=1
    [ "$KS_FOREIGN_RULES" -eq 5 ] || { echo "  protected rules 10410-10414 = $KS_FOREIGN_RULES (want 5)"; ok=0; }
    [ "$KS_41913" -eq 2 ] || { echo "  table 41913 routes = $KS_41913 (want 2)"; ok=0; }
    [ "$ok" -eq 1 ]
}

expect_clean() { # adapter succeeded; nothing owned left
    local rc=$1 ok=1
    [ "$rc" -eq 0 ] || { echo "  adapter exit=$rc (want 0)"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    [ "$KS_RUNDIR" -eq 0 ] || { echo "  runtime directories remain: $KS_RUNDIR"; ok=0; }
    timer_armed_state && { echo "  watchdog still armed: $KS_TIMER"; ok=0; }
    [ "$VERDICT" = "PASS" ] || { echo "  recovery verdict=${VERDICT:-<none>} (want PASS)"; ok=0; }
    [ "$ok" -eq 1 ]
}

expect_recovered() { # experiment failed; recovery verified; nothing owned left
    local rc=$1 ok=1
    [ "$rc" -ne 0 ] || { echo "  adapter exit=0 although a failure was injected"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    [ "$KS_RUNDIR" -eq 0 ] || { echo "  runtime directories remain: $KS_RUNDIR"; ok=0; }
    timer_armed_state && { echo "  watchdog still armed: $KS_TIMER"; ok=0; }
    [ "$VERDICT" = "PASS" ] || { echo "  recovery verdict=${VERDICT:-<none>} (want PASS)"; ok=0; }
    [ "$ok" -eq 1 ]
}

expect_recovery_failed() { # explicit RECOVERY_FAILED, owned state + recovery infrastructure retained
    local ok=1
    [ "$VERDICT" = "PASS" ] && { echo "  recovery reported PASS although it could not verify"; ok=0; }
    [ -n "$FAILURE" ] || { echo "  no recovery failure recorded"; ok=0; }
    [ "$KS_OWNED" -gt 0 ] || { echo "  expected owned state to remain; none present"; ok=0; }
    timer_armed_state || { echo "  watchdog not armed ($KS_TIMER) while owned state remains"; ok=0; }
    [ "$KS_RUNDIR" -ge 1 ] || { echo "  runtime directory removed although recovery failed"; ok=0; }
    [ "$ok" -eq 1 ]
}

expect_failed_retained() { # RECOVERY_FAILED with the watchdog and runtime still in place
    local ok=1
    [ "$VERDICT" = "PASS" ] && { echo "  recovery reported PASS although it could not be verified"; ok=0; }
    [ -n "$FAILURE" ] || { echo "  no recovery failure recorded"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    timer_armed_state || { echo "  watchdog not armed ($KS_TIMER) although verification failed"; ok=0; }
    [ "$KS_RUNDIR" -ge 1 ] || { echo "  runtime directory destroyed although verification failed"; ok=0; }
    [ "$ok" -eq 1 ]
}

expect_teardown_failed() { # routing state verified absent, but teardown could not finish
    local ok=1
    [ "$VERDICT" = "PASS" ] && { echo "  recovery reported PASS although teardown failed"; ok=0; }
    [ -n "$FAILURE" ] || { echo "  no recovery failure recorded"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    [ "$KS_RUNDIR" -ge 1 ] || { echo "  runtime directory was removed"; ok=0; }
    [ "$ok" -eq 1 ]
}

run_adapter_scenario() { # NAME EXPECT INJECTION-DESCRIPTION [env ...]
    local name=$1 expect=$2 injection=$3; shift 3
    only_selected "$name" || return 0
    local dir="$MATRIX/$name" before after rc=0 t0 t1
    reset_injection
    mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    run_adapter "$dir" "$@" >"$dir/console.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    local res="$dir/adapter-result.json"
    VERDICT=""; FAILURE=""; CLASS=""
    if [ -f "$res" ]; then
        VERDICT=$(result_field "$res" cleanup.recovery.verdict)
        FAILURE=$(result_field "$res" cleanup.recovery.failure)
        [ -n "$FAILURE" ] || FAILURE=$(result_field "$res" failure.message)
        CLASS=$(result_field "$res" failure.class)
    fi
    echo "--- $name"
    echo "  injection: $injection"
    echo "  before: $before"
    echo "  after:  $after"
    echo "  adapter rc=$rc verdict=${VERDICT:-<none>} class=${CLASS:-<none>} duration=$((t1 - t0))s"
    local ok=1
    assert_protected || ok=0
    case "$expect" in
        clean) expect_clean "$rc" || ok=0 ;;
        recovered) expect_recovered "$rc" || ok=0 ;;
        failed) expect_recovery_failed || ok=0 ;;
        failed_retained) expect_failed_retained || ok=0 ;;
        teardown_failed) expect_teardown_failed || ok=0 ;;
    esac
    # Evidence is required whenever a recovery attempt actually ran (the
    # adapter logs "recovery attempts rc="). A failure before the recovery
    # assets were deployed needs no attempt log.
    if [ "$VERDICT" = "PASS" ] && grep -q 'recovery attempts rc=' "$dir/adapter.log" 2>/dev/null &&
        [ ! -s "$dir/device-recovery-attempts.log" ]; then
        echo "  per-attempt recovery evidence is missing or empty"
        ok=0
    fi
    record "$name" "$expect" "$injection" "$rc" "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
    reset_injection
}

# ---- adversarial scenarios that do not use the adapter ----------------------

scenario_sigpipe() {
    only_selected sigpipe || return 0
    local dir="$MATRIX/sigpipe" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    local job=$!
    local seen=0 _i
    for _i in $(seq 1 1200); do
        ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21030:' && { seen=1; break; }
        sleep 0.1
    done
    # Deliver SIGPIPE while the experiment (and recovery) can still run. The
    # adapter ignores PIPE and logs to files, so the run must still complete
    # with verified absence.
    pkill -PIPE -f "r2-canary.sh --execute --out $dir" 2>/dev/null || true
    set +e
    wait "$job"
    rc=$?
    set -e
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" failure.message)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    echo "--- sigpipe (controller stdout closed after one line)"
    echo "  before: $before"; echo "  after:  $after"
    echo "  adapter rc=$rc verdict=${VERDICT:-<none>}"
    local ok=1
    assert_protected || ok=0
    expect_clean "$rc" || ok=0
    record sigpipe clean "controller stdout closed after one line (SIGPIPE)" "$rc" \
        "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass sigpipe; else fail sigpipe; fi
    reset_injection
}

scenario_controller_kill() {
    only_selected controller_kill || return 0
    # SIGKILL: no trap, no controller-side recovery at all. Owned state, the
    # armed watchdog and the runtime directory must survive; the timer itself is
    # qualified by vih05.
    local dir="$MATRIX/controller_kill" before after t0 t1
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    local job=$! seen=0
    # shellcheck disable=SC2034 # the loop counter is only a retry bound
    for _i in $(seq 1 300); do
        if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21030:'; then seen=1; break; fi
        sleep 0.1
    done
    pkill -9 -f "r2-canary.sh --execute --out $dir" 2>/dev/null || true
    wait "$job" 2>/dev/null || true
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    echo "--- controller_kill (SIGKILL once the lookup rule appeared: seen=$seen)"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$seen" -eq 1 ] || { echo "  the lookup rule was never observed; injection point missed"; ok=0; }
    [ "$KS_OWNED" -gt 0 ] || { echo "  expected owned state to survive a SIGKILL"; ok=0; }
    timer_armed_state || { echo "  watchdog not armed after SIGKILL ($KS_TIMER)"; ok=0; }
    [ "$KS_RUNDIR" -ge 1 ] || { echo "  runtime directory gone after SIGKILL"; ok=0; }
    record controller_kill retained "SIGKILL to the controller after install lookup" 137 \
        "$before" "$after" "" "" "controller killed; no verdict possible" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass controller_kill; else fail controller_kill; fi
    reset_injection
}

scenario_partial_cleanup() {
    only_selected partial_cleanup || return 0
    # A previous run withdrew only the unicast route. The real cleanup must
    # complete the remaining steps idempotently and verify absence.
    local dir="$MATRIX/partial_cleanup" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    local deadline=$(( $(date -u +%s) + 120 ))
    install_owned "$deadline" || { fail partial_cleanup; return; }
    run_cleanup_step unicast >>"$dir/step.log" 2>&1 || true
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    run_cleanup >>"$dir/cleanup.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    echo "--- partial_cleanup (unicast already withdrawn, then the real cleanup) rc=$rc"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$(ks_field "$before" proto194)" -lt 2 ] || { echo "  the pre-state was not actually partial"; ok=0; }
    [ "$rc" -eq 0 ] || { echo "  cleanup exit=$rc (want 0)"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    record partial_cleanup recovered "unicast withdrawn out of band before the real cleanup" "$rc" \
        "$before" "$after" "" "" "" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass partial_cleanup; else fail partial_cleanup; fi
    reset_injection
}

scenario_concurrent_cleanup() {
    only_selected concurrent_cleanup || return 0
    # The device watchdog fires while the controller also runs the cleanup: the
    # shared lock must serialize them and both must leave a verified-absent state.
    local dir="$MATRIX/concurrent_cleanup" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    local deadline=$(( $(date -u +%s) + 120 ))
    install_owned "$deadline" || { fail concurrent_cleanup; return; }
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    local cmd="sh '$RD/r2-cleanup.sh' fd42:901::a1 21030 21031 10001 fd42:900::a2 fd42:900::a4 vxlan-t '$RD/cleanup.log' '$RD'"
    # Hold the shared lock so both cleanups must queue on it: without contention
    # the "concurrent" property would be untested.
    ip netns exec "$TARGET_NS" flock -x "$RD/lock" -c 'sleep 3' &
    local holder=$!
    sleep 0.3
    systemd-run --unit=sadr-r2-conc --on-active=1 --timer-property=AccuracySec=1s \
        "$TMP/timer-wrap.sh" "$cmd" >"$dir/timer.log" 2>&1 ||
        { fail concurrent_cleanup; return; }
    local c0 c1
    c0=$(date -u +%s)
    set +e
    run_cleanup >>"$dir/controller.log" 2>&1
    rc=$?
    set -e
    c1=$(date -u +%s)
    wait "$holder" 2>/dev/null || true
    sleep 2
    t1=$(date -u +%s)
    echo "  controller cleanup waited $((c1 - c0))s on the lock"
    kernel_state; after=$(kernel_state_json)
    local result
    result=$(systemctl show sadr-r2-conc.service -p Result 2>/dev/null | cut -d= -f2)
    systemctl stop sadr-r2-conc.timer sadr-r2-conc.service 2>/dev/null || true
    systemctl reset-failed sadr-r2-conc.timer sadr-r2-conc.service 2>/dev/null || true
    echo "--- concurrent_cleanup controller rc=$rc timer result=${result:-<none>}"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    # The runtime directory is removed by the adapter's disarm path, which this
    # direct-cleanup scenario does not run; only the routing state is asserted.
    record concurrent_cleanup recovered "device watchdog and controller cleanup run concurrently" "$rc" \
        "$before" "$after" "" "" "timer result=${result:-none}" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass concurrent_cleanup; else fail concurrent_cleanup; fi
    reset_injection
}

scenario_foreign_objects() {
    only_selected foreign_objects || return 0
    # A foreign rule at the owned priority must be refused and preserved; the
    # cleanup must not guess and must not report success.
    local dir="$MATRIX/foreign_objects" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    local deadline=$(( $(date -u +%s) + 120 ))
    install_owned "$deadline" || { fail foreign_objects; return; }
    ip netns exec "$TARGET_NS" ip -6 rule add from fd42:befa::1 unreachable pref 21030
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    run_cleanup >>"$dir/cleanup.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    local foreign_now
    foreign_now=$(ip netns exec "$TARGET_NS" ip -6 rule show | grep -c 'fd42:befa::1' || true)
    echo "--- foreign_objects (foreign rule at pref 21030) cleanup rc=$rc preserved=$foreign_now"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$rc" -eq 3 ] || { echo "  cleanup exit=$rc (want 3: foreign refused)"; ok=0; }
    [ "$foreign_now" -eq 1 ] || { echo "  the foreign rule was not preserved"; ok=0; }
    [ "$KS_TERMINAL" -eq 1 ] || { echo "  the terminal guard was removed while a lookup remained"; ok=0; }
    record foreign_objects failed "foreign rule installed at owned priority 21030" "$rc" \
        "$before" "$after" "" "" "cleanup refused (3) and preserved the foreign rule" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass foreign_objects; else fail foreign_objects; fi
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:befa::1 unreachable pref 21030 2>/dev/null || true
    reset_injection
}

scenario_deadline_breach_verdict() {
    only_selected deadline_breach_verdict || return 0
    # Recovery succeeds but after the device deadline. The controller-side
    # verdict must fail (a qualification failure) while the verified absence and
    # the recovery verdict remain separately reported. The deadline is moved
    # into the past after arming through the explicit test seam, so the case is
    # deterministic rather than timing-dependent.
    local dir="$MATRIX/deadline_breach_verdict" before after t0 t1 rc=0
    reset_injection
    mkdir -p "$dir"
    rm -f "$dir/stages.jsonl" "$dir/adapter-result.json"
    kernel_state
    before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    run_adapter "$dir" SADR_TEST_DEADLINE_SKEW=120 >"$dir/console.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s)
    kernel_state
    after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" failure.message)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    STAGE=$(result_field "$dir/adapter-result.json" failure.stage)
    local breach status late
    breach=$(result_field "$dir/adapter-result.json" cleanup.recovery.deadline_breach_seconds)
    status=$(result_field "$dir/adapter-result.json" status)
    late=$(grep -c 'late=1' "$dir/device-recovery-attempts.log" 2>/dev/null || true)
    echo "--- deadline_breach_verdict (recovery verified after the device deadline)"
    echo "  before: $before"
    echo "  after:  $after"
    echo "  adapter rc=$rc status=${status:-<none>} class=${CLASS:-<none>} stage=${STAGE:-<none>} verdict=${VERDICT:-<none>}"
    echo "  deadline_breach_seconds=${breach:-<none>} late attempts=$late"
    echo "  failure: ${FAILURE:-<none>}"
    local ok=1
    assert_protected || ok=0
    [ "$rc" -ne 0 ] || { echo "  a late verified recovery was reported as a pass"; ok=0; }
    [ "$status" = "fail" ] || { echo "  the result status is not fail"; ok=0; }
    [ "$VERDICT" = "PASS" ] || { echo "  the recovery verdict is not the separately reported PASS"; ok=0; }
    [ "$CLASS" = "deadline_breach" ] || { echo "  the failure class is not deadline_breach"; ok=0; }
    printf '%s' "$FAILURE" | grep -qi 'deadline' || { echo "  the failure does not name the deadline"; ok=0; }
    case "$breach" in ''|*[!0-9]*) ok=0 ;; *) [ "$breach" -gt 0 ] || ok=0 ;; esac
    [ "$late" -ge 1 ] || { echo "  the late attempt is not recorded in the device log"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    timer_armed_state && { echo "  watchdog still armed"; ok=0; }
    [ "$KS_RUNDIR" -eq 0 ] || { echo "  runtime directories remain: $KS_RUNDIR"; ok=0; }
    [ -s "$dir/device-recovery-attempts.log" ] || { echo "  per-attempt evidence is missing"; ok=0; }

    record deadline_breach_verdict failed_retained_capture \
        "verified recovery after the device deadline must fail the qualification while reporting the recovery verdict separately" \
        "$rc" "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass deadline_breach_verdict; else fail deadline_breach_verdict; fi
    reset_injection
}

scenario_capture_read_failure() {
    only_selected capture_read_failure || return 0
    # A capture read fails during phase C, where zero matching delivery is the
    # expected *successful* outcome. The corrected adapter must reject the
    # invalid observation as a dataplane evidence failure even though the
    # positive control was delivered, and recovery must then run correctly.
    local dir="$MATRIX/capture_read_failure" before after t0 t1 rc=0 fired=0 _i job
    reset_injection
    mkdir -p "$dir"
    # A stale stage log from an earlier run must not satisfy the wait for phase C.
    rm -f "$dir/stages.jsonl" "$dir/adapter-result.json"
    kernel_state
    before=$(kernel_state_json)
    t0=$(date -u +%s)
    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    job=$!
    for _i in $(seq 1 1600); do
        grep -q 'stage_c' "$dir/stages.jsonl" 2>/dev/null && { fired=1; break; }
        sleep 0.05
    done
    : >"$TMP/inj/capture-fail"
    set +e
    wait "$job"
    rc=$?
    set -e
    rm -f "$TMP/inj/capture-fail"
    t1=$(date -u +%s)
    kernel_state
    after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" failure.message)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    STAGE=$(result_field "$dir/adapter-result.json" failure.stage)
    local ctl
    ctl=$(tcpdump -nn -r "$dir/e2.pcap" 2>/dev/null | grep -c 'fd42:900::a3' || true)
    echo "--- capture_read_failure (matching capture read fails in zero-delivery phase C)"
    echo "  before: $before"
    echo "  after:  $after"
    echo "  adapter rc=$rc class=${CLASS:-<none>} stage=${STAGE:-<none>} verdict=${VERDICT:-<none>}"
    echo "  positive control datagrams at DEST: $ctl"
    echo "  failure: ${FAILURE:-<none>}"
    local ok=1
    assert_protected || ok=0
    [ "$fired" -eq 1 ] || { echo "  phase C was never reached"; ok=0; }
    [ "$rc" -ne 0 ] || { echo "  the adapter accepted an invalid matching-flow observation"; ok=0; }
    [ "$CLASS" = "dataplane_evidence" ] || { echo "  the failure is not a dataplane evidence failure"; ok=0; }
    printf '%s' "$FAILURE" | grep -qi 'capture' || { echo "  the failure does not name the capture"; ok=0; }
    [ "$STAGE" = "stage_c" ] || { echo "  the failure is not attributed to the zero-delivery phase"; ok=0; }
    [ "$ctl" -ge 1 ] || { echo "  the positive control was not delivered; the scenario is inconclusive"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain after the required recovery: $KS_OWNED"; ok=0; }
    timer_armed_state && { echo "  watchdog still armed"; ok=0; }
    [ "$KS_RUNDIR" -eq 0 ] || { echo "  runtime directories remain: $KS_RUNDIR"; ok=0; }

    # Pre-correction demonstration: the same injection against the accepted
    # Phase VI-H adapter, whose count_pcap turns a failed read into zero.
    local old="$TMP/precorr" odir="$MATRIX/capture_read_failure_precorrection" old_rc=0 old_status=""
    mkdir -p "$old" "$odir"
    rm -f "$odir/stages.jsonl" "$odir/adapter-result.json"
    cp -a "$ROOT/qualification" "$old/qualification"
    cp -a "$ROOT/docs" "$old/docs"
    if ! git -C "$ROOT" show 634d862:qualification/adapters/r2-canary.sh >"$old/qualification/adapters/r2-canary.sh"; then
        echo "  cannot materialise the pre-correction adapter"
        ok=0
    fi
    local old_sha
    old_sha=$(sha256sum "$old/qualification/adapters/r2-canary.sh" | awk '{print $1}')
    reset_injection
    SADR_TEST_ADAPTER_PATH="$old/qualification/adapters/r2-canary.sh" SADR_TEST_ADAPTER_SHA="$old_sha" \
        run_adapter "$odir" >"$odir/console.log" 2>&1 &
    job=$!
    for _i in $(seq 1 1600); do
        grep -q 'stage_c' "$odir/stages.jsonl" 2>/dev/null && break
        sleep 0.05
    done
    : >"$TMP/inj/capture-fail"
    set +e
    wait "$job"
    old_rc=$?
    set -e
    rm -f "$TMP/inj/capture-fail"
    old_status=$(stage_status "$odir/stages.jsonl" stage_c)
    echo "  pre-correction adapter: rc=$old_rc stage_c=${old_status:-<none>} (a false PASS at the phase is expected)"
    [ "$old_status" = "pass" ] || { echo "  the pre-correction adapter did not reproduce the false PASS"; ok=0; }

    record capture_read_failure failed_retained_capture \
        "matching-flow capture read fails during the zero-delivery phase C; the pre-correction adapter accepts it as zero delivery" \
        "$rc" "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    python3 - "$dir/record.json" "$old_rc" "$old_status" <<'PYJSON'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["precorrection"] = {"adapter_exit": int(sys.argv[2]), "stage_c_status": sys.argv[3]}
open(p, "w", encoding="utf-8").write(json.dumps(d, indent=1) + "\n")
PYJSON
    if [ "$ok" -eq 1 ]; then pass capture_read_failure; else fail capture_read_failure; fi
    reset_injection
}

scenario_independent_verifier_failure() {
    only_selected independent_verifier_failure || return 0
    # The independent verifier is unavailable (its hash no longer matches the
    # manifest) while the device-local verification passes. A single passing
    # verifier used to be enough to disarm: the watchdog was stopped and the
    # runtime directory removed before the post check failed (the I-4 shape).
    local dir="$MATRIX/independent_verifier_failure" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    local brk="$TMP/breakrepo"
    mkdir -p "$brk/qualification" "$brk/docs"
    cp -a "$ROOT/qualification/." "$brk/qualification/"
    cp "$ROOT/docs/r1-execution-manifest.json" "$brk/docs/"
    printf '#!/bin/bash\nexit 5\n' >"$brk/qualification/adapters/r2-verify-clean.sh"
    local brk_adapter="$brk/qualification/adapters/r2-canary.sh"
    local brk_sha
    brk_sha=$(sha256sum "$brk_adapter" | awk '{print $1}')
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    SADR_TEST_ADAPTER_PATH="$brk_adapter" SADR_TEST_ADAPTER_SHA="$brk_sha" \
        run_adapter "$dir" SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=fail \
        >"$dir/console.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" cleanup.recovery.failure)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    echo "--- independent_verifier_failure (device-local passes, independent verifier unavailable)"
    echo "  before: $before"; echo "  after:  $after"
    echo "  adapter rc=$rc verdict=${VERDICT:-<none>} failure=${FAILURE:-<none>}"
    local ok=1
    assert_protected || ok=0
    [ "$rc" -ne 0 ] || { echo "  adapter exit=0 although the independent verifier was unavailable"; ok=0; }
    printf '%s' "$FAILURE" | grep -qi 'verifier\|independent\|verification' ||
        { echo "  the failure does not name the independent verification"; ok=0; }
    expect_failed_retained || ok=0
    record independent_verifier_failure failed_retained \
        "independent verifier unavailable (manifest hash mismatch) while device-local verification passes" \
        "$rc" "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass independent_verifier_failure; else fail independent_verifier_failure; fi
    reset_injection
}

scenario_deadline_and_closed() {
    only_selected deadline_and_closed || return 0
    # An expired device deadline must refuse a mutation, and the closed window
    # must refuse a delayed install, without touching the kernel.
    local dir="$MATRIX/deadline_and_closed" before after t0 t1
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    local rd_expired past
    rd_expired="/run/sadr-r2-$(date -u +%s)-$$"
    past=$(( $(date -u +%s) - 5 ))
    ip netns exec "$TARGET_NS" install -d -m 0700 -o root -g root "$rd_expired"
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$INSTALL" "$rd_expired/r2-install.sh"
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$CLEANUP" "$rd_expired/r2-cleanup.sh"
    local rc_deadline=0 rc_closed=0
    set +e
    ip netns exec "$TARGET_NS" sh "$rd_expired/r2-install.sh" terminal fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$past" "$rd_expired" >>"$dir/install.log" 2>&1
    rc_deadline=$?
    set -e
    kernel_state
    local owned_after_deadline=$KS_OWNED
    # A second runtime directory: install all four, let the cleanup close the
    # window, then attempt a delayed install in the same directory.
    local deadline=$(( $(date -u +%s) + 120 ))
    install_owned "$deadline" || { fail deadline_and_closed; return; }
    run_cleanup >>"$dir/cleanup.log" 2>&1 || true
    set +e
    ip netns exec "$TARGET_NS" sh "$RD/r2-install.sh" terminal fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$deadline" "$RD" >>"$dir/install.log" 2>&1
    rc_closed=$?
    set -e
    t1=$(date -u +%s)
    kernel_state; after=$(kernel_state_json)
    echo "--- deadline_and_closed: expired-deadline install rc=$rc_deadline (want 5), post-cleanup install rc=$rc_closed (want 4)"
    echo "  before: $before"; echo "  after:  $after (owned after the expired attempt: $owned_after_deadline)"
    local ok=1
    assert_protected || ok=0
    [ "$rc_deadline" -eq 5 ] || { echo "  expired-deadline install rc=$rc_deadline (want 5)"; ok=0; }
    [ "$owned_after_deadline" -eq 0 ] || { echo "  a mutation happened after the device deadline"; ok=0; }
    [ "$rc_closed" -eq 4 ] || { echo "  post-cleanup install rc=$rc_closed (want 4: window closed)"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    record deadline_and_closed clean \
        "expired device deadline, then a delayed install after the cleanup closed the window" \
        "$rc_deadline" "$before" "$after" "" "" "closed-window install rc=$rc_closed" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass deadline_and_closed; else fail deadline_and_closed; fi
    reset_injection
}

# ---- main -------------------------------------------------------------------
# R3 reuses the qualified oracle (record/expect/run_adapter_scenario and the
# adversarial scenario helpers) by sourcing this file with the guard set.
if [ "${SADR_MATRIX_LIB_ONLY:-0}" = 1 ]; then
    # shellcheck disable=SC2317 # return exits a sourced file; exit is the executed fallback
    return 0 2>/dev/null || exit 0
fi

# The evidence root is created only by an executed matrix, never by a caller
# that sources this file for its helpers.
env_prerequisites
MATRIX="$EVID/matrix"
mkdir -p "$MATRIX"
RECORDS="$MATRIX/records.jsonl"
: >"$RECORDS"

# Mutation boundaries first (the deployed state grows), then the adversarial set.

setup

run_adapter_scenario after_runtime_deploy recovered \
    "device command fails right after the runtime directory is deployed" \
    SADR_INJ_AFTER=sha256sum SADR_INJ_AFTER_N=2

run_adapter_scenario after_watchdog_activation recovered \
    "device command fails right after the watchdog unit is active" \
    SADR_INJ_AFTER=AccuracyUSec

run_adapter_scenario after_terminal_install recovered \
    "device command fails after install terminal" \
    SADR_INJ_AFTER="r2-install.sh' 'terminal'"

run_adapter_scenario after_guard_install recovered \
    "device command fails after install guard (the unreachable default)" \
    SADR_INJ_AFTER="r2-install.sh' 'guard'"

run_adapter_scenario after_unicast_install recovered \
    "device command fails after install unicast" \
    SADR_INJ_AFTER="r2-install.sh' 'unicast'"

run_adapter_scenario after_lookup_install recovered \
    "device command fails after install lookup (all four owned objects present)" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'"

run_adapter_scenario during_route_withdrawal recovered \
    "the kernel refuses the unicast route withdrawal in stage C (one shot)" \
    SADR_TEST_IP_MODE=once:fail_del_unicast

run_adapter_scenario during_guard_withdrawal recovered \
    "the kernel refuses the table-guard withdrawal in stage D (one shot)" \
    SADR_TEST_IP_MODE=once:fail_del_guard

run_adapter_scenario during_provider_restoration recovered \
    "the provider restoration in stage E fails after the guard is reinstalled" \
    SADR_INJ_AFTER="r2-install.sh' 'guard'" SADR_INJ_AFTER_N=2

run_adapter_scenario during_final_removal failed \
    "the owned terminal rule cannot be deleted during the stage F cleanup" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=ipmode:fail_del_terminal

run_adapter_scenario during_runtime_teardown teardown_failed \
    "runtime-directory removal fails after the routing state was verified absent" \
    SADR_INJ_FAIL="--runtime-dir" SADR_INJ_FAIL2="stat -c '%u %a'"

run_adapter_scenario failed_rpdb_inspection failed \
    "RPDB inspection fails during recovery" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=ipmode:fail_rule_read

run_adapter_scenario malformed_rpdb_inspection failed \
    "RPDB inspection returns malformed output during recovery" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=ipmode:garbage_rule_read

run_adapter_scenario empty_rpdb_inspection failed \
    "RPDB inspection returns empty output during recovery" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=ipmode:empty_rule_read

run_adapter_scenario failed_route_inspection failed \
    "provider-table inspection fails during recovery" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=ipmode:fail_route_read

run_adapter_scenario recovery_command_failure failed \
    "the deployed cleanup script itself fails during recovery" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=breakcleanup

run_adapter_scenario transport_loss failed \
    "the SSH transport dies right after install lookup" \
    SADR_INJ_AFTER="r2-install.sh' 'lookup'" SADR_INJ_AFTER_ACTION=dead

run_adapter_scenario empty_recovery_vars clean \
    "empty RECOVERY_STATE/RULE_ABSENT/DEVICE_CLEANED/TIMER_ARMED/RUNDIR exported into the adapter" \
    RECOVERY_STATE= RULE_ABSENT= RULE_DELETED= DEVICE_CLEANED= TIMER_ARMED= RUNDIR=

control_timeout() {
    export SADR_TEST_WRAP="timeout -s TERM 9"
    run_adapter_scenario controller_timeout recovered \
        "SIGTERM to the controller 9 s into the run (mid-experiment)"
    unset SADR_TEST_WRAP
}
control_timeout

scenario_sigpipe
scenario_controller_kill
scenario_partial_cleanup
scenario_concurrent_cleanup
scenario_foreign_objects
scenario_independent_verifier_failure
scenario_capture_read_failure
scenario_deadline_breach_verdict
scenario_deadline_and_closed

echo
echo "injection matrix: scenarios=$(wc -l <"$RECORDS") failures=$FAILS"
if [ "$FAILS" -eq 0 ]; then
    echo "INJECTION MATRIX: PASS"
    exit 0
fi
echo "INJECTION MATRIX: FAIL ($FAILS)" >&2
exit 1
