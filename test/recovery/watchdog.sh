#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Phase VI-H controller-loss watchdog qualification over the disposable
# environment. The watchdog is a real systemd transient timer on the host whose
# unit runs the deployed cleanup through nsenter into the target namespace.
#
# Scenarios:
#   W1 controller_loss       the controller is SIGKILLed after the experiment is
#                            installed; the device timer alone must remove exactly
#                            the owned objects, preserve foreign state, retain
#                            diagnostic evidence and reject delayed mutation.
#   W2 watchdog_failure      the one-shot recovery runs and fails; the record must
#                            say so, and the watchdog must not be presented as an
#                            armed, effective mechanism afterwards.
#   W3 bounded_retry         feasibility of a bounded, device-local retry with the
#                            required properties (investigation required by the
#                            maintainer instruction; not a production proposal by
#                            itself).
#
# This is generic-Linux evidence (systemd 255, kernel 6.8), not EdgeOS
# qualification: the target runs systemd 232 with UBNT userspace, and that
# difference is recorded in docs/phase-vi-h/offdevice-qualification.md.
set -euo pipefail
if [ "${SADR_QUAL_LOCKED:-0}" != 1 ]; then
    export SADR_QUAL_LOCKED=1
    exec "$(cd "$(dirname "$0")" && pwd)/lock.sh" bash "$0" "$@"
fi
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

env_prerequisites
WD="$EVID/watchdog"
mkdir -p "$WD"
RECORDS="$WD/records.jsonl"
: >"$RECORDS"

# A shorter device horizon keeps the wait tolerable: MAXDUR 100 gives a 70 s
# deadline, and the adapter arms the timer with ~67 s left. The guard that
# refuses to arm below 60 s is exercised by the matrix, not bypassed here.
export SADR_TEST_MAXDUR=100

utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

record() { # name json
    printf '%s\n' "$2" >"$WD/$1.json"
    printf '%s\n' "$2" >>"$RECORDS"
}

# Polling loops are inlined below so no shell function is invoked indirectly.

# The one-shot has run when the deployed cleanup appended its closing line.
WD_LOG=""
WD_LOG_LINES=0

# owned_absent_check: the independent predicate, inlined at each use.
owned_state_absent() {
    [ "$(ip netns exec "$TARGET_NS" ip -6 rule show | grep -cE '^(21030|21031):')" -eq 0 ] &&
        [ -z "$(ip netns exec "$TARGET_NS" ip -6 route show table 10001 2>/dev/null)" ]
}


# The device-local durable log of the deployed cleanup, wherever the runtime
# directory is (the controller may be dead, so the harness reads it directly).
device_log() {
    local d
    for d in /run/sadr-r2-*; do
        [ -f "$d/cleanup.log" ] && { printf '%s\n' "$d/cleanup.log"; return 0; }
    done
    return 1
}
device_runtime_dir() {
    local d
    for d in /run/sadr-r2-*; do
        [ -d "$d" ] && { printf '%s\n' "$d"; return 0; }
    done
    return 1
}

# ---- W1: controller loss -----------------------------------------------------
scenario_controller_loss() {
    local dir="$WD/controller_loss" t_kill t_fired t_absent before after
    reset_injection
    mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)

    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    local job=$!
    # The injection point is "experimental state installed and watchdog armed".
    local seen=0 _i
    for _i in $(seq 1 1200); do
        ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21030:' && { seen=1; break; }
        sleep 0.1
    done
    [ "$seen" -eq 1 ] || { fail "W1: lookup rule never appeared"; kill %1 2>/dev/null || true; return; }
    local armed=0
    for _i in $(seq 1 200); do
        timer_active sadr-r2-cleanup.timer && { armed=1; break; }
        sleep 0.1
    done
    [ "$armed" -eq 1 ] || { fail "W1: watchdog never became active"; kill -9 "$job" 2>/dev/null || true; return; }
    t_kill=$(utc)
    kernel_state
    local at_kill=$KS_OWNED timer_at_kill=$KS_TIMER rundir_at_kill=$KS_RUNDIR
    local rdir; rdir=$(device_runtime_dir || true)
    pkill -9 -f "r2-canary.sh --execute --out $dir" 2>/dev/null || true
    wait "$job" 2>/dev/null || true
    local t_killed; t_killed=$(utc)

    # Nothing from the controller may run now: only the device timer can act.
    local absence_ok=0
    for _i in $(seq 1 1500); do
        owned_state_absent && { absence_ok=1; break; }
        sleep 0.1
    done
    [ "$absence_ok" -eq 1 ] && t_absent=$(utc)
    for _i in $(seq 1 300); do
        timer_active sadr-r2-cleanup.timer || break
        sleep 0.1
    done
    [ "$absence_ok" -eq 1 ] && t_fired=$(utc)
    kernel_state; after=$(kernel_state_json)
    local rdir_after; rdir_after=$(device_runtime_dir || true)
    local log; log=$(device_log || true)

    echo "--- W1 controller_loss"
    echo "  killed at $t_kill (owned=$at_kill timer=$timer_at_kill rundir=$rundir_at_kill)"
    echo "  controller process dead at $t_killed; independent absence at $t_absent"
    echo "  after: $after"
    echo "  runtime dir after recovery: ${rdir_after:-<none>}; device log: ${log:-<none>}"

    local ok=1
    [ "$at_kill" -eq 4 ] || { echo "  injection point: expected 4 owned objects, saw $at_kill"; ok=0; }
    case "$timer_at_kill" in */active) ;; *) echo "  watchdog was not active at the injection point ($timer_at_kill)"; ok=0 ;; esac
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain after the timer fired: $KS_OWNED"; ok=0; }
    [ "$KS_FOREIGN_RULES" -eq 5 ] || { echo "  protected rules changed: $KS_FOREIGN_RULES"; ok=0; }
    [ "$KS_41913" -eq 2 ] || { echo "  table 41913 routes changed: $KS_41913"; ok=0; }
    case "$KS_TIMER" in */active) echo "  watchdog still active after the one-shot fired"; ok=0 ;; esac
    [ -n "$rdir_after" ] || { echo "  runtime directory and its diagnostic evidence were destroyed"; ok=0; }
    [ -f "${log:-/nonexistent}" ] || { echo "  the device-local recovery log is missing"; ok=0; }

    # Delayed installation must be refused: the cleanup closed the window.
    local rc_install=0
    set +e
    ip netns exec "$TARGET_NS" sh "${rdir:-/nonexistent}/r2-install.sh" terminal fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$(( $(date -u +%s) + 120 ))" "${rdir:-/nonexistent}" \
        >>"$dir/delayed-install.log" 2>&1
    rc_install=$?
    set -e
    echo "  delayed install after the watchdog recovery: rc=$rc_install (want 4)"
    [ "$rc_install" -eq 4 ] || { echo "  a delayed installation was not rejected (rc=$rc_install)"; ok=0; }

    # The device log is the durable evidence: deletions plus the verify line.
    local log_text=""
    [ -f "${log:-/nonexistent}" ] && log_text=$(cat "$log")
    printf '%s\n' "$log_text" | grep -q 'deleted exact rule pref=21031' ||
        { echo "  the device log does not evidence the terminal-rule deletion"; ok=0; }
    printf '%s\n' "$log_text" | grep -q 'owned lookup, terminal, unicast and default absent' ||
        { echo "  the device log does not evidence the final absence verification"; ok=0; }

    local boundary armed recovery_started recovery_finished
    boundary=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["crossed_utc"])' \
        "$dir/mutation-boundary.json" 2>/dev/null || true)
    armed=$(grep -o 'armed=[0-9T:-]*Z' "$dir/adapter.log" 2>/dev/null | tail -1 | cut -d= -f2 || true)
    recovery_started=$(printf '%s\n' "$log_text" | grep 'deleted exact rule pref=21030' | head -1 | awk '{print $1}')
    recovery_finished=$(printf '%s\n' "$log_text" | grep 'cleanup finished rc=' | tail -1 | awk '{print $1}')
    echo "  timestamps: boundary=$boundary armed=$armed recovery_started=$recovery_started recovery_finished=$recovery_finished independent_absence=$t_absent"
    if [ -z "$boundary" ] || [ -z "$armed" ] || [ -z "$recovery_started" ]; then
        echo "  RI-7 timestamps are incomplete"
        ok=0
    fi

    record controller_loss "$(python3 - "$t_kill" "$t_killed" "$t_absent" "$t_fired" "$boundary" "$armed" \
        "$recovery_started" "$recovery_finished" "$before" "$after" "$at_kill" "$timer_at_kill" \
        "$rc_install" "$rdir_after" "${log:-}" <<'PY'
import json, sys
(t_kill, t_killed, t_absent, t_fired, boundary, armed, started, finished,
 before, after, at_kill, timer_at_kill, rc, rdir, log) = sys.argv[1:]
print(json.dumps({
    "scenario": "controller_loss",
    "injection": "SIGKILL to the controller once the watchdog is armed and four owned objects exist",
    "kernel_before": json.loads(before),
    "kernel_at_injection": {"owned": int(at_kill), "timer": timer_at_kill},
    "kernel_after_recovery": json.loads(after),
    "controller_dead_utc": t_killed,
    "independent_absence_utc": t_absent,
    "timer_finished_utc": t_fired,
    "device_recovery_started_utc": started,
    "device_recovery_finished_utc": finished,
    "mutation_boundary_utc": boundary,
    "watchdog_armed_utc": armed,
    "delayed_install_rc": int(rc),
    "runtime_dir_after": rdir,
    "device_log": log,
}, indent=1))
PY
)"
    if [ "$ok" -eq 1 ]; then pass "W1 controller loss: the device timer alone removed exactly the owned state"; else fail "W1 controller loss"; fi
    reset_injection
}

# ---- W2: the watchdog runs and fails ----------------------------------------
scenario_watchdog_failure() {
    local dir="$WD/watchdog_failure" t0
    reset_injection
    mkdir -p "$dir"
    local deadline=$(( $(date -u +%s) + 300 ))
    install_owned "$deadline" || { fail "W2: cannot install the owned state"; return; }
    kernel_state
    local before_owned=$KS_OWNED
    # The recovery will be unable to delete the terminal rule: the failure is in
    # the kernel, not in the transport, so the deployed cleanup itself reports it.
    printf 'fail_del_terminal' >"$TMP/inj/ipmode"
    local rdir=$RD
    local cmd="sh '$rdir/r2-cleanup.sh' fd42:901::a1 21030 21031 10001 fd42:900::a2 fd42:900::a4 vxlan-t '$rdir/cleanup.log' '$rdir'"
    t0=$(utc)
    WD_LOG="$rdir/cleanup.log"
    WD_LOG_LINES=0
    [ -f "$WD_LOG" ] && WD_LOG_LINES=$(wc -l <"$WD_LOG")
    systemd-run --unit=sadr-r2-wd --on-active=2 --timer-property=AccuracySec=1s \
        "$TMP/timer-wrap.sh" "$cmd" >"$dir/timer.log" 2>&1 ||
        { fail "W2: cannot arm the timer"; return; }
    local grew=0
    for _i in $(seq 1 900); do
        if [ -f "$WD_LOG" ] && [ "$(wc -l <"$WD_LOG")" -gt "$WD_LOG_LINES" ]; then grew=1; break; fi
        sleep 0.1
    done
    [ "$grew" -eq 1 ] || { fail "W2: the one-shot timer never ran the cleanup"; return; }
    local gone=0
    for _i in $(seq 1 300); do
        timer_active sadr-r2-wd.timer || { gone=1; break; }
        sleep 0.1
    done
    [ "$gone" -eq 1 ] || { fail "W2: the timer unit is still active"; return; }
    sleep 1
    kernel_state
    local after=$KS_OWNED timer_after=$KS_TIMER
    local result; result=$(systemctl show sadr-r2-wd.service -p Result 2>/dev/null | cut -d= -f2)
    local exec_status; exec_status=$(systemctl show sadr-r2-wd.service -p ExecMainStatus 2>/dev/null | cut -d= -f2)
    local log="$rdir/cleanup.log" log_text=""
    [ -f "$log" ] && log_text=$(cat "$log")
    local t_fired; t_fired=$(utc)

    echo "--- W2 watchdog_failure (recovery cannot delete the terminal rule)"
    echo "  owned before=$before_owned after=$after timer=$timer_after unit_result=${result:-?} exec_status=${exec_status:-?}"
    echo "  device log tail: $(printf '%s\n' "$log_text" | tail -2 | tr '\n' ' ')"

    local ok=1
    [ "$before_owned" -eq 4 ] || { echo "  injection point: expected 4 owned objects, saw $before_owned"; ok=0; }
    case "$timer_after" in */active) echo "  timer still active although it was a one-shot"; ok=0 ;; esac
    [ "$after" -gt 0 ] || { echo "  expected owned state to survive a failed recovery"; ok=0; }
    printf '%s\n' "$log_text" | grep -qE 'cleanup: final absence verification failed|failed|rc=[1-9]' ||
        { echo "  the device log does not record the failure"; ok=0; }
    [ "$KS_FOREIGN_RULES" -eq 5 ] || { echo "  protected rules changed: $KS_FOREIGN_RULES"; ok=0; }
    # A consumed one-shot must not be presented as armed: nothing will fire again.
    local state_now; state_now=$(timer_state sadr-r2-wd.timer)
    case "$state_now" in */active) echo "  timer re-armed unexpectedly"; ok=0 ;; esac

    # With the fault cleared, the same deployed cleanup recovers the state: the
    # logic is sound, but nothing automatic is left to run it.
    printf 'ok' >"$TMP/inj/ipmode"
    local rc_retry=0
    set +e
    ip netns exec "$TARGET_NS" sh "$rdir/r2-cleanup.sh" fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$rdir/cleanup.log" "$rdir" >>"$dir/retry.log" 2>&1
    rc_retry=$?
    set -e
    kernel_state
    echo "  fault cleared, fresh cleanup rc=$rc_retry owned=$KS_OWNED timer=$KS_TIMER"
    [ "$rc_retry" -eq 0 ] || { echo "  the deployed cleanup did not recover once the fault cleared (rc=$rc_retry)"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain after the fresh cleanup"; ok=0; }

    record watchdog_failure "$(python3 - "$t0" "$t_fired" "$before_owned" "$after" "$timer_after" \
        "${result:-}" "${exec_status:-}" "$rc_retry" "$rdir" <<'PY'
import json, sys
(t0, t_fired, before_owned, after, timer_after, result, exec_status, rc_retry, rdir) = sys.argv[1:]
print(json.dumps({
    "scenario": "watchdog_failure",
    "injection": "the deployed cleanup cannot delete the owned terminal rule when the one-shot timer runs",
    "fired_utc": t_fired,
    "owned_before": int(before_owned),
    "owned_after": int(after),
    "timer_after": timer_after,
    "unit_result": result,
    "unit_exec_status": exec_status,
    "classified_state": "executed and failed; the one-shot timer is consumed and no longer capable of executing",
    "fresh_cleanup_after_fault_cleared_rc": int(rc_retry),
    "runtime_dir": rdir,
}, indent=1))
PY
)"
    if [ "$ok" -eq 1 ]; then
        pass "W2 watchdog failure is reported truthfully and is not presented as armed"
    else
        fail "W2 watchdog failure semantics"
    fi
    systemctl reset-failed sadr-r2-wd.timer sadr-r2-wd.service 2>/dev/null || true
    reset_injection
}

# ---- W3: bounded retry feasibility -----------------------------------------
# Investigation required by the maintainer instruction. This is a harness
# experiment, not a change to the frozen candidate: it demonstrates that a
# bounded device-local retry can satisfy every stated property.
scenario_bounded_retry() {
    local dir="$WD/bounded_retry"
    reset_injection
    mkdir -p "$dir"
    local deadline=$(( $(date -u +%s) + 300 ))
    install_owned "$deadline" || { fail "W3: cannot install the owned state"; return; }
    local rdir=$RD
    # Fail the first attempt only: attempt 2 must then succeed and stop the loop.
    printf 'once:fail_del_terminal' >"$TMP/inj/ipmode"
    cat >"$dir/retry.sh" <<EOF
#!/bin/sh
# Bounded retry: at most 3 idempotent attempts, 2 s apart, stop on success.
# The same deployed script is used, so ownership boundaries are unchanged and
# the closed marker from the first attempt still rejects delayed mutations.
i=1
while [ "\$i" -le 3 ]; do
    if sh '$rdir/r2-cleanup.sh' fd42:901::a1 21030 21031 10001 fd42:900::a2 fd42:900::a4 vxlan-t '$rdir/cleanup.log' '$rdir'; then
        printf 'retry: attempt %s succeeded\n' "\$i" >>'$rdir/retry.log'
        exit 0
    fi
    printf 'retry: attempt %s failed\n' "\$i" >>'$rdir/retry.log'
    i=\$((i + 1))
    sleep 2
done
printf 'retry: all attempts failed\n' >>'$rdir/retry.log'
exit 1
EOF
    chmod +x "$dir/retry.sh"
    systemd-run --unit=sadr-r2-retry --on-active=2 --timer-property=AccuracySec=1s \
        "$TMP/timer-wrap.sh" "sh '$dir/retry.sh'" >"$dir/timer.log" 2>&1 ||
        { fail "W3: cannot arm the retry timer"; return; }
    for _i in $(seq 1 900); do
        owned_state_absent && break
        sleep 0.1
    done
    sleep 3
    kernel_state
    local attempts=""
    [ -f "$rdir/retry.log" ] && attempts=$(cat "$rdir/retry.log")
    echo "--- W3 bounded_retry (3 attempts max, 2 s apart, stop on success)"
    echo "  owned after=$KS_OWNED protected=$KS_FOREIGN_RULES table41913=$KS_41913 timer=$KS_TIMER"
    echo "  attempts: $(printf '%s' "$attempts" | tr '\n' ' ')"
    local ok=1
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain after the bounded retry"; ok=0; }
    if [ "$KS_FOREIGN_RULES" -ne 5 ] || [ "$KS_41913" -ne 2 ]; then echo "  protected state changed"; ok=0; fi
    printf '%s\n' "$attempts" | grep -q 'attempt 1 failed' || { echo "  the first attempt did not fail as injected"; ok=0; }
    printf '%s\n' "$attempts" | grep -q 'attempt 2 succeeded' || { echo "  the retry did not succeed on the second attempt"; ok=0; }
    [ "$(printf '%s\n' "$attempts" | grep -c 'attempt')" -le 3 ] || { echo "  the retry exceeded its bound"; ok=0; }
    record bounded_retry "$(python3 - "$attempts" "$KS_OWNED" <<'PY'
import json, sys
attempts, owned = sys.argv[1:]
print(json.dumps({
    "scenario": "bounded_retry",
    "retry_design": "device-local systemd timer runs at most 3 idempotent attempts of the same deployed cleanup, 2 s apart, stopping on success",
    "attempts": attempts.splitlines(),
    "owned_after": int(owned),
    "properties": {
        "controller_independent": "runs from the device timer, no SSH or controller involvement",
        "ownership_boundaries": "same deployed cleanup script and exact tuples",
        "idempotent": "each attempt is the reviewed idempotent cleanup",
        "rejects_delayed_mutations": "the first attempt writes the closed marker",
        "bounded": "at most 3 attempts, then it stops and reports failure",
        "truthful_deadlines": "each attempt is timestamped in the device log",
        "diagnostic_evidence": "per-attempt cleanup.log lines retained",
    },
}, indent=1))
PY
)"
    if [ "$ok" -eq 1 ]; then pass "W3 bounded device-local retry is feasible with the required properties"; else fail "W3 bounded retry"; fi
    systemctl reset-failed sadr-r2-retry.timer sadr-r2-retry.service 2>/dev/null || true
    reset_injection
}

setup
scenario_controller_loss
scenario_watchdog_failure
scenario_bounded_retry

echo
echo "watchdog qualification: scenarios=$(find "$WD" -maxdepth 1 -name '*.json' | wc -l) failures=$FAILS"
if [ "$FAILS" -eq 0 ]; then
    echo "WATCHDOG QUALIFICATION: PASS"
    exit 0
fi
echo "WATCHDOG QUALIFICATION: FAIL ($FAILS)" >&2
exit 1
