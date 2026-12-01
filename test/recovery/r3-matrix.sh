#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# shellcheck disable=SC1091,SC2317,SC2329 # shared matrix is sourced with its main guarded off; functions are invoked indirectly
#
# R3 recovery fault-injection matrix. It reuses the qualified R2 oracle
# (record/expect/run_adapter_scenario and the adversarial scenario helpers) and
# replaces the binding, state reader and scenarios with the R3 two-table
# envelope.
#
# Evidence: $SADR_RECOVERY_EVIDENCE/r3-matrix/<scenario>/.
set -euo pipefail
if [ "${SADR_QUAL_LOCKED:-0}" != 1 ]; then
    export SADR_QUAL_LOCKED=1
    exec "$(cd "$(dirname "$0")" && pwd)/lock.sh" bash "$0" "$@"
fi

# Load the qualified matrix definitions without running its R2 main block.
export SADR_MATRIX_LIB_ONLY=1
# shellcheck source-path=SCRIPTDIR
# shellcheck source=matrix.sh
. "$(cd "$(dirname "$0")" && pwd)/matrix.sh"

ADAPTER="$ROOT/qualification/adapters/r3-canary.sh"
CLEANUP="$ROOT/qualification/adapters/r3-cleanup.sh"
INSTALL="$ROOT/qualification/adapters/r3-install.sh"
RECOVER="$ROOT/qualification/adapters/r3-recover.sh"
VERIFIER="$ROOT/qualification/adapters/r3-verify-clean.sh"
ADAPTER_SHA=$(sha256sum "$ADAPTER" | awk '{print $1}')
CLEANUP_SHA=$(sha256sum "$CLEANUP" | awk '{print $1}')
INSTALL_SHA=$(sha256sum "$INSTALL" | awk '{print $1}')
RECOVER_SHA=$(sha256sum "$RECOVER" | awk '{print $1}')
VERIFIER_SHA=$(sha256sum "$VERIFIER" | awk '{print $1}')

MATRIX="$EVID/r3-matrix"
RECORDS="$MATRIX/records.jsonl"
mkdir -p "$MATRIX"
: >"$RECORDS"
SNAP_FILE="$TMP/inj/snapshot.txt"

# ---- R3 environment overrides ----------------------------------------------
assert_no_stale_resources() {
    local n stale=""
    for n in "$CTRL_NS" "$TARGET_NS"; do
        if ip netns list 2>/dev/null | awk '{print $1}' | grep -qx "$n"; then stale="$stale namespace:$n"; fi
    done
    for n in /run/sadr-r3-*; do [ -d "$n" ] && stale="$stale dir:$n"; done
    case "$(systemctl show sadr-r3-cleanup.timer -p LoadState 2>/dev/null)" in
        *LoadState=loaded*) stale="$stale unit:sadr-r3-cleanup.timer" ;;
    esac
    if [ -n "$stale" ]; then
        echo "BLOCKED: stale R3 qualification resources:$stale" >&2
        exit 3
    fi
}

cleanup() {
    set +e
    systemctl stop sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    systemctl stop sadr-r3-cleanup.timer sadr-r3-cleanup.service 2>/dev/null
    systemctl stop 'sadr-r3-conc.timer' 'sadr-r3-conc.service' 2>/dev/null
    systemctl reset-failed sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    systemctl reset-failed sadr-r3-cleanup.timer sadr-r3-cleanup.service 2>/dev/null
    systemctl reset-failed sadr-r3-conc.timer sadr-r3-conc.service 2>/dev/null
    # A controller-kill scenario leaves the adapter's endpoint namespaces alive.
    # Delete them so no later scenario has duplicate synthetic addresses or a
    # target entry pointing at a dead endpoint MAC.
    for n in $(ip netns list 2>/dev/null | awk '{print $1}' | grep -E '^sadr-e[123]-'); do
        ip netns del "$n" 2>/dev/null
    done
    for n in ${CREATED_NS[@]+"${CREATED_NS[@]}"}; do ip netns del "$n" 2>/dev/null; done
    [ -n "$TARGET_PID" ] && kill "$TARGET_PID" 2>/dev/null
    rm -rf /run/sadr-r2-* /run/sadr-r3-* 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT

runtime_dirs_r3() {
    local n=0 d
    for d in /run/sadr-r3-*; do [ -d "$d" ] && n=$((n + 1)); done
    printf '%s\n' "$n"
}

patch_shim() {
    python3 - "$TMP/bin/ssh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace("sadr-r2-cleanup", "sadr-r3-cleanup")
s = s.replace("/run/sadr-r2-*/r2-cleanup.sh", "/run/sadr-r3-*/r3-cleanup.sh")
s = s.replace("r2-cleanup.sh", "r3-cleanup.sh")
p.write_text(s)
PY
    grep -q 'sadr-r3-cleanup' "$TMP/bin/ssh" || { echo "FAIL: shim patch did not take" >&2; exit 1; }
    # Add the R3-specific kernel-level injection modes to the target ip wrapper.
    python3 - "$TMP/targetbin/ip" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '''    garbage_route_read:"-6 route show table 10001") echo "not a route"; exit 0 ;;
esac'''
new = '''    garbage_route_read:"-6 route show table 10001") echo "not a route"; exit 0 ;;
    fail_internal_route_read:"-6 route show table 10000") fired=1 ;;
    empty_internal_route_read:"-6 route show table 10000") printf ''; exit 0 ;;
    garbage_internal_route_read:"-6 route show table 10000") echo "not a route"; exit 0 ;;
esac'''
assert old in s
s = s.replace(old, new)
old2 = '''        fail_del_guard) case "$*" in "-6 route del unreachable default"*) fired=1 ;; esac ;;
    esac'''
new2 = '''        fail_del_guard) case "$*" in "-6 route del unreachable default"*) fired=1 ;; esac ;;
        fail_del_internal_lookup) case "$*" in "-6 rule del "*"pref 21029") fired=1 ;; esac ;;
        fail_del_internal_unicast) case "$*" in "-6 route del fd42:900::a2/128 "*"table 10000"*) fired=1 ;; esac ;;
        fail_del_internal_guard) case "$*" in "-6 route del unreachable fd42:900::a2/128 "*"table 10000"*) fired=1 ;; esac ;;
        fail_del_provider_internal_guard) case "$*" in "-6 route del unreachable fd42:900::a2/128 "*"table 10001"*) fired=1 ;; esac ;;
        fail_del_provider_unicast) case "$*" in "-6 route del fd42:900::/64 "*"table 10001"*) fired=1 ;; esac ;;
        fail_del_provider_default) case "$*" in "-6 route del unreachable default "*"table 10001"*) fired=1 ;; esac ;;
    esac'''
assert old2 in s
s = s.replace(old2, new2)
p.write_text(s)
PY
}

reset_injection() {
    rm -f "$TMP/inj/armed" "$TMP/inj/dead" "$TMP/inj/ipmode" "$TMP/inj/failcount" \
        "$TMP/inj/aftercount" "$TMP/inj/snapshot.txt" "$TMP/inj/capture-fail"
    systemctl stop sadr-r3-cleanup.timer sadr-r3-cleanup.service 2>/dev/null || true
    systemctl reset-failed sadr-r3-cleanup.timer sadr-r3-cleanup.service 2>/dev/null || true
    systemctl stop sadr-r3-conc.timer sadr-r3-conc.service 2>/dev/null || true
    systemctl reset-failed sadr-r3-conc.timer sadr-r3-conc.service 2>/dev/null || true
    rm -rf /run/sadr-r3-* 2>/dev/null
    # Remove endpoint namespaces left by a controller-kill scenario. Without
    # this, the next run's duplicate synthetic addresses let the target resolve
    # the old endpoint MAC and the neighbour refresh cannot recover.
    for n in $(ip netns list 2>/dev/null | awk '{print $1}' | grep -E '^sadr-e[123]-'); do
        ip netns del "$n" 2>/dev/null || true
    done
    # Each scenario recreates its controller endpoints with new MACs. Clear the
    # target's lab-interface neighbour entries so the next adapter's refresh
    # starts from a clean state; this is lab-only harness hygiene.
    ip netns exec "$TARGET_NS" ip -6 neigh flush dev vxlan-t 2>/dev/null || true
    local t routes line prefix
    for t in 10000 10001; do
        routes=$(ip netns exec "$TARGET_NS" ip -6 route show table "$t" 2>/dev/null) || routes=""
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            case "$line" in
                "unreachable "*)
                    prefix=${line#unreachable }
                    prefix=${prefix%% *}
                    ip netns exec "$TARGET_NS" ip -6 route del unreachable "$prefix" table "$t" 2>/dev/null || true
                    ;;
                *)
                    prefix=${line%% *}
                    ip netns exec "$TARGET_NS" ip -6 route del "$prefix" table "$t" 2>/dev/null || true
                    ;;
            esac
        done <<< "$routes"
    done
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:901::a1 unreachable pref 21031 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:901::a1 lookup 10001 pref 21030 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:901::a1 lookup 10000 pref 21029 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:befa::1 unreachable pref 21029 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:befa::1 unreachable pref 21030 2>/dev/null || true
    return 0
}

kernel_state() {
    local rules t10000 t10001
    rules=$(ip netns exec "$TARGET_NS" ip -6 rule show 2>/dev/null || true)
    t10000=$(ip netns exec "$TARGET_NS" ip -6 route show table 10000 2>/dev/null || true)
    t10001=$(ip netns exec "$TARGET_NS" ip -6 route show table 10001 2>/dev/null || true)
    KS_INTERNAL=$(printf '%s\n' "$rules" | grep -c '^21029:' || true)
    KS_LOOKUP=$(printf '%s\n' "$rules" | grep -c '^21030:' || true)
    KS_TERMINAL=$(printf '%s\n' "$rules" | grep -c '^21031:' || true)
    KS_FOREIGN_RULES=$(printf '%s\n' "$rules" | grep -cE '^(1041[0-4]):' || true)
    KS_T10000=$(printf '%s\n' "$t10000" | grep -c . || true)
    KS_T10001=$(printf '%s\n' "$t10001" | grep -c . || true)
    KS_PROTO194=$(ip netns exec "$TARGET_NS" ip -6 route show table all 2>/dev/null | grep -c 'proto 194' || true)
    KS_41913=$(ip netns exec "$TARGET_NS" ip -6 route show table 41913 2>/dev/null | grep -c . || true)
    KS_TIMER=$(timer_state sadr-r3-cleanup.timer)
    KS_RUNDIR=$(runtime_dirs_r3)
    KS_OWNED=$((KS_INTERNAL + KS_LOOKUP + KS_TERMINAL + KS_PROTO194))
}

kernel_state_json() {
    printf '{"owned":%s,"internal":%s,"lookup":%s,"terminal":%s,"table10000":%s,"table10001":%s,"proto194":%s,"protected":%s,"table41913":%s,"timer":"%s","rundirs":%s}' \
        "$KS_OWNED" "$KS_INTERNAL" "$KS_LOOKUP" "$KS_TERMINAL" "$KS_T10000" "$KS_T10001" \
        "$KS_PROTO194" "$KS_FOREIGN_RULES" "$KS_41913" "$KS_TIMER" "$KS_RUNDIR"
}

run_adapter() {
    local out=$1; shift
    local na
    na=$(date -u -d "@$(( $(date -u +%s) + 600 ))" +%Y-%m-%dT%H:%M:%SZ)
    mkdir -p "$out"
    # shellcheck disable=SC2086 # SADR_TEST_WRAP is a deliberate word-split prefix
    ip netns exec "$CTRL_NS" ${SADR_TEST_WRAP:-} env HOME="$HOME" PATH="$TMP/bin:$PATH" \
        SADR_QUAL_ROUTER=ubnt@target \
        SADR_QUAL_DEVICE_FINGERPRINT="$FP" \
        SADR_QUAL_CTRL_IF=vxlan-c SADR_QUAL_GW6=fd42:900::1 \
        SADR_QUAL_SSH_KEY="$TMP/id" SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        SADR_QUAL_TEST_ID=R3-internal-whitelist \
        SADR_QUAL_MAX_DURATION="${SADR_TEST_MAXDUR:-120}" SADR_QUAL_NOT_AFTER="$na" \
        SADR_QUAL_APPROVED_SCOPE="fd42:901::a1 21029 21030 21031 10000 10001 fd42:900::a2 fd42:900::a5 fd42:900::/64" \
        SADR_QUAL_RECOVERY="test-harness" \
        SADR_QUAL_ADAPTER_PATH="${SADR_TEST_ADAPTER_PATH:-$ADAPTER}" \
        SADR_QUAL_ADAPTER_SHA256="${SADR_TEST_ADAPTER_SHA:-$ADAPTER_SHA}" \
        SADR_QUAL_CLEANUP_PATH="$CLEANUP" SADR_QUAL_CLEANUP_SHA256="$CLEANUP_SHA" \
        SADR_QUAL_INSTALL_PATH="$INSTALL" SADR_QUAL_INSTALL_SHA256="$INSTALL_SHA" \
        SADR_QUAL_RECOVER_PATH="$RECOVER" SADR_QUAL_RECOVER_SHA256="$RECOVER_SHA" \
        SADR_QUAL_VERIFIER_PATH="$VERIFIER" \
        SADR_QUAL_VERIFIER_SHA256="${SADR_TEST_VERIFIER_SHA:-$VERIFIER_SHA}" \
        SADR_QUAL_MATCH_PROBES="${SADR_TEST_MATCH:-1}" SADR_QUAL_CONTROL_PROBES="${SADR_TEST_CONTROL:-1}" \
        SADR_QUAL_INTERVAL=0.05 \
        SADR_QUAL_ROUND_TRIP_SECONDS=0.1 SADR_QUAL_BOUNDARY_ROUND_TRIPS=1 SADR_QUAL_RECOVERY_MARGIN=1 \
        SADR_QUAL_DEPLOY_SECONDS=1 SADR_QUAL_TEARDOWN_SECONDS=1 SADR_QUAL_LOCAL_SECONDS=1 \
        SADR_QUAL_MUTATION_CUTOFF_SECONDS="${SADR_TEST_MUTATION_CUTOFF:-40}" \
        SADR_QUAL_WATCHDOG_START_SECONDS="${SADR_TEST_WATCHDOG_START:-70}" \
        SADR_QUAL_ABSENCE_DEADLINE_SECONDS="${SADR_TEST_ABSENCE_DEADLINE:-90}" \
        SADR_QUAL_RECOVERY_BUDGET_SECONDS="${SADR_TEST_RECOVERY_BUDGET:-20}" \
        SADR_QUAL_TEARDOWN_RESERVE_SECONDS="${SADR_TEST_TEARDOWN_RESERVE:-10}" \
        SADR_QUAL_D2="${SADR_TEST_D2:-0}" \
        "$@" bash "${SADR_TEST_ADAPTER_PATH:-$ADAPTER}" --execute --out "$out"
}

r3_envelope=(fd42:901::a1 21029 21030 21031 10000 10001 fd42:900::a2/128 fd42:900::/64 fd42:900::a4 vxlan-t vxlan-t)

install_owned() { # deadline [steps...]
    local deadline=$1; shift
    local steps="${*:-terminal provider-default provider-unicast provider-lookup provider-internal-guard internal-guard internal-unicast internal-lookup}"
    local uptime
    uptime=$(ip netns exec "$TARGET_NS" cut -d' ' -f1 /proc/uptime | cut -d. -f1)
    uptime=$((uptime + 600))
    RD="/run/sadr-r3-$(date -u +%s)-$$"
    ip netns exec "$TARGET_NS" install -d -m 0700 -o root -g root "$RD" || return 1
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$INSTALL" "$RD/r3-install.sh" || return 1
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$CLEANUP" "$RD/r3-cleanup.sh" || return 1
    local step
    for step in $steps; do
        ip netns exec "$TARGET_NS" sh "$RD/r3-install.sh" "$step" "${r3_envelope[@]}" \
            "$deadline" "$RD" "$uptime" >>"$TMP/install.log" 2>&1 || return 1
    done
    return 0
}

run_cleanup() {
    ip netns exec "$TARGET_NS" sh "$RD/r3-cleanup.sh" "${r3_envelope[@]}" "$RD/cleanup.log" "$RD"
}

run_cleanup_step() {
    ip netns exec "$TARGET_NS" sh "$RD/r3-cleanup.sh" --step "$1" "${r3_envelope[@]}" "$RD/cleanup.log" "$RD"
}

run_cleanup_verify() {
    ip netns exec "$TARGET_NS" sh "$RD/r3-cleanup.sh" --verify "${r3_envelope[@]}" "$RD/cleanup.log" "$RD"
}

verifier() {
    PATH="$TMP/bin:$PATH" SADR_QUAL_ROUTER=ubnt@target SADR_QUAL_SSH_KEY="$TMP/id" \
        SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        bash "$VERIFIER" "$1" fd42:901::a1 21029 21030 21031 10000 10001 fd42:900::a2/128
}

# ---- R3 adversarial scenarios ----------------------------------------------
scenario_sigpipe_r3() {
    only_selected sigpipe || return 0
    local dir="$MATRIX/sigpipe" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    local job=$! seen=0
    for _i in $(seq 1 1200); do
        ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21029:' && { seen=1; break; }
        sleep 0.1
    done
    pkill -PIPE -f "r3-canary.sh --execute --out $dir" 2>/dev/null || true
    set +e; wait "$job"; rc=$?; set -e
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" failure.message)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    echo "--- sigpipe (R3; seen=$seen)"
    echo "  before: $before"; echo "  after:  $after"; echo "  adapter rc=$rc verdict=${VERDICT:-<none>}"
    local ok=1
    assert_protected || ok=0
    expect_clean "$rc" || ok=0
    record sigpipe clean "R3 controller stdout closed after the internal lookup appeared (SIGPIPE)" "$rc" \
        "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass sigpipe; else fail sigpipe; fi
    reset_injection
}

scenario_controller_kill_r3() {
    only_selected controller_kill || return 0
    local dir="$MATRIX/controller_kill" before after t0 t1
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    local job=$! seen=0
    for _i in $(seq 1 400); do
        ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21029:' && { seen=1; break; }
        sleep 0.1
    done
    pkill -9 -f "r3-canary.sh --execute --out $dir" 2>/dev/null || true
    wait "$job" 2>/dev/null || true
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    echo "--- controller_kill (R3; seen=$seen)"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$seen" -eq 1 ] || { echo "  the internal lookup was never observed"; ok=0; }
    [ "$KS_OWNED" -gt 0 ] || { echo "  expected owned state to survive a SIGKILL"; ok=0; }
    timer_armed_state || { echo "  watchdog not armed after SIGKILL ($KS_TIMER)"; ok=0; }
    [ "$KS_RUNDIR" -ge 1 ] || { echo "  runtime directory gone after SIGKILL"; ok=0; }
    record controller_kill retained "R3 SIGKILL after the internal lookup appeared" 137 \
        "$before" "$after" "" "" "controller killed; no verdict possible" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass controller_kill; else fail controller_kill; fi
    reset_injection
}

scenario_partial_cleanup_r3() {
    only_selected partial_cleanup || return 0
    local dir="$MATRIX/partial_cleanup" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    install_owned "$(( $(date -u +%s) + 120 ))" || { fail partial_cleanup; return; }
    run_cleanup_step internal-unicast >>"$dir/step.log" 2>&1 || true
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e; run_cleanup >>"$dir/cleanup.log" 2>&1; rc=$?; set -e
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    echo "--- partial_cleanup (R3 internal unicast already withdrawn) rc=$rc"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$(ks_field "$before" table10000)" -lt 2 ] || { echo "  the pre-state was not actually partial"; ok=0; }
    [ "$rc" -eq 0 ] || { echo "  cleanup exit=$rc (want 0)"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    record partial_cleanup recovered "R3 internal unicast withdrawn out of band before the real cleanup" "$rc" \
        "$before" "$after" "" "" "" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass partial_cleanup; else fail partial_cleanup; fi
    reset_injection
}

scenario_concurrent_cleanup_r3() {
    only_selected concurrent_cleanup || return 0
    local dir="$MATRIX/concurrent_cleanup" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    install_owned "$(( $(date -u +%s) + 120 ))" || { fail concurrent_cleanup; return; }
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    local cmd="sh '$RD/r3-cleanup.sh' ${r3_envelope[*]} '$RD/cleanup.log' '$RD'"
    ip netns exec "$TARGET_NS" flock -x "$RD/lock" -c 'sleep 3' &
    local holder=$!
    sleep 0.3
    systemd-run --unit=sadr-r3-conc --on-active=1 --timer-property=AccuracySec=1s \
        "$TMP/timer-wrap.sh" "$cmd" >"$dir/timer.log" 2>&1 || { fail concurrent_cleanup; return; }
    local c0 c1
    c0=$(date -u +%s)
    set +e; run_cleanup >>"$dir/controller.log" 2>&1; rc=$?; set -e
    c1=$(date -u +%s)
    wait "$holder" 2>/dev/null || true
    sleep 2
    t1=$(date -u +%s); echo "  controller cleanup waited $((c1 - c0))s on the lock"
    kernel_state; after=$(kernel_state_json)
    local result
    result=$(systemctl show sadr-r3-conc.service -p Result 2>/dev/null | cut -d= -f2)
    systemctl stop sadr-r3-conc.timer sadr-r3-conc.service 2>/dev/null || true
    systemctl reset-failed sadr-r3-conc.timer sadr-r3-conc.service 2>/dev/null || true
    echo "--- concurrent_cleanup (R3) controller rc=$rc timer result=${result:-<none>}"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    record concurrent_cleanup recovered "R3 device watchdog and controller cleanup run concurrently" "$rc" \
        "$before" "$after" "" "" "timer result=${result:-none}" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass concurrent_cleanup; else fail concurrent_cleanup; fi
    reset_injection
}

scenario_foreign_objects_r3() { # name mode
    local name=$1 kind=$2
    only_selected "$name" || return 0
    local dir="$MATRIX/$name" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    install_owned "$(( $(date -u +%s) + 120 ))" || { fail "$name"; return; }
    if [ "$kind" = rule ]; then
        ip netns exec "$TARGET_NS" ip -6 rule add from fd42:befa::1 unreachable pref 21029
    else
        ip netns exec "$TARGET_NS" ip -6 route add fd42:900::a2/128 via fd42:900::ff dev vxlan-t metric 2048 proto 194 table 10000
    fi
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e; run_cleanup >>"$dir/cleanup.log" 2>&1; rc=$?; set -e
    ip netns exec "$TARGET_NS" cat "$RD/cleanup.log" >"$dir/device-cleanup.log" 2>/dev/null || true
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    local foreign_now
    if [ "$kind" = rule ]; then
        foreign_now=$(ip netns exec "$TARGET_NS" ip -6 rule show | grep -c 'fd42:befa::1' || true)
    else
        foreign_now=$(ip netns exec "$TARGET_NS" ip -6 route show table 10000 | grep -c 'fd42:900::ff' || true)
    fi
    echo "--- $name (R3 foreign $kind at an owned prefix) cleanup rc=$rc preserved=$foreign_now"
    echo "  before: $before"; echo "  after:  $after"
    local ok=1
    assert_protected || ok=0
    [ "$rc" -eq 3 ] || { echo "  cleanup exit=$rc (want 3: foreign refused)"; ok=0; }
    [ "$foreign_now" -eq 1 ] || { echo "  the foreign $kind was not preserved"; ok=0; }
    [ "$KS_TERMINAL" -eq 1 ] || { echo "  the terminal guard was removed while an owned object remained"; ok=0; }
    record "$name" failed "R3 foreign $kind installed at an owned prefix" "$rc" \
        "$before" "$after" "" "" "cleanup refused (3) and preserved the foreign object" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass "$name"; else fail "$name"; fi
    if [ "$kind" = rule ]; then
        ip netns exec "$TARGET_NS" ip -6 rule del from fd42:befa::1 unreachable pref 21029 2>/dev/null || true
    else
        ip netns exec "$TARGET_NS" ip -6 route del fd42:900::a2/128 table 10000 2>/dev/null || true
    fi
    reset_injection
}

scenario_independent_verifier_failure_r3() {
    only_selected independent_verifier_failure || return 0
    local dir="$MATRIX/independent_verifier_failure" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    SADR_TEST_VERIFIER_SHA=0000000000000000000000000000000000000000000000000000000000000000 \
        run_adapter "$dir" SADR_INJ_AFTER="r3-install.sh' 'internal-lookup'" SADR_INJ_AFTER_ACTION=fail \
        >"$dir/console.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" cleanup.recovery.failure)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    echo "--- independent_verifier_failure (R3 device-local passes, independent unavailable)"
    echo "  before: $before"; echo "  after:  $after"
    echo "  adapter rc=$rc verdict=${VERDICT:-<none>} failure=${FAILURE:-<none>}"
    local ok=1
    assert_protected || ok=0
    [ "$rc" -ne 0 ] || { echo "  adapter exit=0 although the independent verifier was unavailable"; ok=0; }
    printf '%s' "$FAILURE" | grep -qi 'verifier\|independent\|verification\|hash' ||
        { echo "  the failure does not name the independent verification"; ok=0; }
    expect_failed_retained || ok=0
    record independent_verifier_failure failed_retained \
        "R3 independent verifier hash unavailable while device-local verification passes" \
        "$rc" "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass independent_verifier_failure; else fail independent_verifier_failure; fi
    reset_injection
}

scenario_capture_read_failure_r3() {
    only_selected capture_read_failure || return 0
    local dir="$MATRIX/capture_read_failure" before after t0 t1 rc=0 fired=0 job
    reset_injection; mkdir -p "$dir"
    rm -f "$dir/stages.jsonl" "$dir/adapter-result.json"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    run_adapter "$dir" >"$dir/console.log" 2>&1 &
    job=$!
    for _i in $(seq 1 1600); do
        grep -q 'stage_c' "$dir/stages.jsonl" 2>/dev/null && { fired=1; break; }
        sleep 0.05
    done
    : >"$TMP/inj/capture-fail"
    set +e; wait "$job"; rc=$?; set -e
    rm -f "$TMP/inj/capture-fail"
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" failure.message)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    STAGE=$(result_field "$dir/adapter-result.json" failure.stage)
    local ctl
    ctl=$(tcpdump -nn -r "$dir/e2.pcap" 2>/dev/null | grep -c 'fd42:900::a3' || true)
    echo "--- capture_read_failure (R3 zero-delivery phase C)"
    echo "  before: $before"; echo "  after:  $after"
    echo "  adapter rc=$rc class=${CLASS:-<none>} stage=${STAGE:-<none>} verdict=${VERDICT:-<none>} control=$ctl"
    local ok=1
    assert_protected || ok=0
    [ "$fired" -eq 1 ] || { echo "  phase C was never reached"; ok=0; }
    [ "$rc" -ne 0 ] || { echo "  the adapter accepted an invalid matching-flow observation"; ok=0; }
    [ "$CLASS" = "dataplane_evidence" ] || { echo "  the failure is not a dataplane evidence failure"; ok=0; }
    printf '%s' "$FAILURE" | grep -qi 'capture' || { echo "  the failure does not name the capture"; ok=0; }
    [ "$STAGE" = "stage_c" ] || { echo "  the failure is not attributed to stage C"; ok=0; }
    [ "$ctl" -ge 1 ] || { echo "  the positive control was not delivered"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    timer_armed_state && { echo "  watchdog still armed"; ok=0; }
    [ "$KS_RUNDIR" -eq 0 ] || { echo "  runtime directories remain: $KS_RUNDIR"; ok=0; }
    record capture_read_failure failed "R3 matching capture read fails in zero-delivery phase C" "$rc" \
        "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass capture_read_failure; else fail capture_read_failure; fi
    reset_injection
}

scenario_deadline_breach_r3() {
    only_selected deadline_breach_verdict || return 0
    local dir="$MATRIX/deadline_breach_verdict" before after t0 t1 rc=0
    reset_injection; mkdir -p "$dir"
    rm -f "$dir/stages.jsonl" "$dir/adapter-result.json"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    set +e
    run_adapter "$dir" SADR_TEST_DEADLINE_SKEW=120 >"$dir/console.log" 2>&1
    rc=$?
    set -e
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    VERDICT=$(result_field "$dir/adapter-result.json" cleanup.recovery.verdict)
    FAILURE=$(result_field "$dir/adapter-result.json" failure.message)
    CLASS=$(result_field "$dir/adapter-result.json" failure.class)
    STAGE=$(result_field "$dir/adapter-result.json" failure.stage)
    local breach status late
    breach=$(result_field "$dir/adapter-result.json" cleanup.recovery.deadline_breach_seconds)
    status=$(result_field "$dir/adapter-result.json" status)
    late=$(grep -c 'late=1' "$dir/device-recovery-attempts.log" 2>/dev/null || true)
    echo "--- deadline_breach_verdict (R3 late verified recovery)"
    echo "  before: $before"; echo "  after:  $after"
    echo "  adapter rc=$rc status=${status:-<none>} class=${CLASS:-<none>} stage=${STAGE:-<none>} verdict=${VERDICT:-<none>}"
    echo "  deadline_breach_seconds=${breach:-<none>} late attempts=$late"
    local ok=1
    assert_protected || ok=0
    [ "$rc" -ne 0 ] || { echo "  a late verified recovery was reported as a pass"; ok=0; }
    [ "$status" = "fail" ] || { echo "  the result status is not fail"; ok=0; }
    [ "$VERDICT" = "PASS" ] || { echo "  the recovery verdict is not separately PASS"; ok=0; }
    [ "$CLASS" = "deadline_breach" ] || { echo "  the failure class is not deadline_breach"; ok=0; }
    case "$breach" in ''|*[!0-9]*) ok=0 ;; *) [ "$breach" -gt 0 ] || ok=0 ;; esac
    [ "$late" -ge 1 ] || { echo "  the late attempt is not recorded"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    timer_armed_state && { echo "  watchdog still armed"; ok=0; }
    [ "$KS_RUNDIR" -eq 0 ] || { echo "  runtime directories remain: $KS_RUNDIR"; ok=0; }
    record deadline_breach_verdict failed_retained_capture \
        "R3 verified recovery after the device deadline must fail the qualification while reporting recovery separately" \
        "$rc" "$before" "$after" "$VERDICT" "$CLASS" "$FAILURE" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass deadline_breach_verdict; else fail deadline_breach_verdict; fi
    reset_injection
}

scenario_deadline_and_closed_r3() {
    only_selected deadline_and_closed || return 0
    local dir="$MATRIX/deadline_and_closed" before after t0 t1
    reset_injection; mkdir -p "$dir"
    kernel_state; before=$(kernel_state_json)
    t0=$(date -u +%s)
    local rd_expired past rc_deadline=0 rc_closed=0
    rd_expired="/run/sadr-r3-$(date -u +%s)-$$"
    past=$(( $(date -u +%s) - 5 ))
    ip netns exec "$TARGET_NS" install -d -m 0700 -o root -g root "$rd_expired"
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$INSTALL" "$rd_expired/r3-install.sh"
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$CLEANUP" "$rd_expired/r3-cleanup.sh"
    set +e
    ip netns exec "$TARGET_NS" sh "$rd_expired/r3-install.sh" terminal "${r3_envelope[@]}" \
        "$past" "$rd_expired" >>"$dir/install.log" 2>&1
    rc_deadline=$?
    set -e
    kernel_state
    local owned_after_deadline=$KS_OWNED
    install_owned "$(( $(date -u +%s) + 120 ))" || { fail deadline_and_closed; return; }
    run_cleanup >>"$dir/cleanup.log" 2>&1 || true
    set +e
    ip netns exec "$TARGET_NS" sh "$RD/r3-install.sh" terminal "${r3_envelope[@]}" \
        "$(( $(date -u +%s) + 120 ))" "$RD" >>"$dir/install.log" 2>&1
    rc_closed=$?
    set -e
    t1=$(date -u +%s); kernel_state; after=$(kernel_state_json)
    echo "--- deadline_and_closed (R3): expired rc=$rc_deadline (want 5), closed rc=$rc_closed (want 4)"
    echo "  before: $before"; echo "  after:  $after (owned after expired attempt: $owned_after_deadline)"
    local ok=1
    assert_protected || ok=0
    [ "$rc_deadline" -eq 5 ] || { echo "  expired install rc=$rc_deadline (want 5)"; ok=0; }
    [ "$owned_after_deadline" -eq 0 ] || { echo "  a mutation happened after the deadline"; ok=0; }
    [ "$rc_closed" -eq 4 ] || { echo "  closed install rc=$rc_closed (want 4)"; ok=0; }
    [ "$KS_OWNED" -eq 0 ] || { echo "  owned objects remain: $KS_OWNED"; ok=0; }
    record deadline_and_closed clean \
        "R3 expired device deadline, then a delayed install after the cleanup closed the window" \
        "$rc_deadline" "$before" "$after" "" "" "closed-window install rc=$rc_closed" "$t0" "$t1"
    if [ "$ok" -eq 1 ]; then pass deadline_and_closed; else fail deadline_and_closed; fi
    reset_injection
}

# ---- main -------------------------------------------------------------------
env_prerequisites
setup
patch_shim

# New R3 mutation boundaries: after deployment, after watchdog, after every
# install step, and at the new withdrawal/restoration boundaries.
run_adapter_scenario after_runtime_deploy recovered \
    "device command fails right after the runtime directory is deployed" \
    SADR_INJ_AFTER=sha256sum SADR_INJ_AFTER_N=2
run_adapter_scenario after_watchdog_activation recovered \
    "device command fails right after the watchdog unit is active" \
    SADR_INJ_AFTER=AccuracyUSec
run_adapter_scenario after_terminal_install recovered \
    "device command fails after install terminal" \
    SADR_INJ_AFTER="r3-install.sh' 'terminal'"
run_adapter_scenario after_provider_default_install recovered \
    "device command fails after install provider-default" \
    SADR_INJ_AFTER="r3-install.sh' 'provider-default'"
run_adapter_scenario after_provider_unicast_install recovered \
    "device command fails after install provider-unicast" \
    SADR_INJ_AFTER="r3-install.sh' 'provider-unicast'"
run_adapter_scenario after_provider_lookup_install recovered \
    "device command fails after install provider-lookup" \
    SADR_INJ_AFTER="r3-install.sh' 'provider-lookup'"
run_adapter_scenario after_provider_internal_guard_install recovered \
    "device command fails after install provider-internal-guard" \
    SADR_INJ_AFTER="r3-install.sh' 'provider-internal-guard'"
run_adapter_scenario after_internal_guard_install recovered \
    "device command fails after install internal-guard" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-guard'"
run_adapter_scenario after_internal_unicast_install recovered \
    "device command fails after install internal-unicast" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'"
run_adapter_scenario after_internal_lookup_install recovered \
    "device command fails after install internal-lookup (all eight R3 objects present)" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-lookup'"

run_adapter_scenario during_internal_unicast_withdrawal recovered \
    "the kernel refuses the internal-unicast withdrawal in stage D (one shot)" \
    SADR_TEST_IP_MODE=once:fail_del_internal_unicast
run_adapter_scenario during_d2_provider_guard_withdrawal recovered \
    "the kernel refuses the provider internal-prefix guard withdrawal in D2 (one shot)" \
    SADR_QUAL_D2=1 SADR_TEST_IP_MODE=once:fail_del_provider_internal_guard
run_adapter_scenario during_internal_lookup_withdrawal recovered \
    "the kernel refuses the internal-lookup withdrawal in stage E (one shot)" \
    SADR_TEST_IP_MODE=once:fail_del_internal_lookup
run_adapter_scenario during_internal_lookup_restoration recovered \
    "a device command fails after the internal lookup is withdrawn in stage E, before its restoration" \
    SADR_INJ_AFTER="r3-cleanup.sh' --step 'internal-lookup'"
run_adapter_scenario during_internal_unicast_restoration recovered \
    "a device command fails after the internal unicast is restored in stage F" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2

# The affected historical recovery scenarios, re-run against the R3 binding.
run_adapter_scenario during_final_removal failed \
    "the owned terminal rule cannot be deleted during the stage G cleanup" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=ipmode:fail_del_terminal
run_adapter_scenario during_runtime_teardown teardown_failed \
    "runtime-directory removal fails after the routing state was verified absent" \
    SADR_INJ_FAIL="--runtime-dir" SADR_INJ_FAIL2="stat -c '%u %a'"
run_adapter_scenario failed_rpdb_inspection failed \
    "RPDB inspection fails during recovery" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=ipmode:fail_rule_read
run_adapter_scenario malformed_rpdb_inspection failed \
    "RPDB inspection returns malformed output during recovery" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=ipmode:garbage_rule_read
run_adapter_scenario empty_rpdb_inspection failed \
    "RPDB inspection returns empty output during recovery" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=ipmode:empty_rule_read
run_adapter_scenario failed_internal_table_inspection failed \
    "internal table 10000 inspection fails during recovery" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=ipmode:fail_internal_route_read
run_adapter_scenario failed_provider_table_inspection failed \
    "provider table 10001 inspection fails during recovery" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=ipmode:fail_route_read
run_adapter_scenario recovery_command_failure failed \
    "the deployed R3 cleanup script itself fails during recovery" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=breakcleanup
run_adapter_scenario transport_loss failed \
    "the SSH transport dies after the internal unicast restoration" \
    SADR_INJ_AFTER="r3-install.sh' 'internal-unicast'" SADR_INJ_AFTER_N=2 SADR_INJ_AFTER_ACTION=dead
run_adapter_scenario empty_recovery_vars clean \
    "empty RECOVERY_STATE/RULE_ABSENT/DEVICE_CLEANED/TIMER_ARMED/RUNDIR exported into the R3 adapter" \
    RECOVERY_STATE= RULE_ABSENT= RULE_DELETED= DEVICE_CLEANED= TIMER_ARMED= RUNDIR=

export SADR_TEST_WRAP="timeout -s TERM 12"
run_adapter_scenario controller_timeout recovered \
    "SIGTERM to the controller 12 s into the R3 run (mid-experiment)"
unset SADR_TEST_WRAP

scenario_sigpipe_r3
scenario_controller_kill_r3
scenario_partial_cleanup_r3
scenario_concurrent_cleanup_r3
scenario_foreign_objects_r3 foreign_rule rule
scenario_foreign_objects_r3 foreign_route route
scenario_independent_verifier_failure_r3
scenario_capture_read_failure_r3
scenario_deadline_breach_r3
scenario_deadline_and_closed_r3

echo
echo "R3 injection matrix: scenarios=$(wc -l <"$RECORDS") failures=$FAILS"
if [ "$FAILS" -eq 0 ]; then
    echo "R3 INJECTION MATRIX: PASS"
    exit 0
fi
echo "R3 INJECTION MATRIX: FAIL ($FAILS)" >&2
exit 1
