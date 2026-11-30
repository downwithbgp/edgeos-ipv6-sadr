#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Disposable real-kernel R3 qualification: the R2 namespace/VXLAN environment,
# the real R3 reviewed scripts and the real packet paths.
#
# The target and controller are network namespaces on the development host. The
# adapter is the real r3-canary.sh; the device scripts are the real
# r3-install.sh/r3-cleanup.sh/r3-recover.sh. The simulated SSH transport parses
# the real ssh invocations and executes the same commands in the target
# namespace through nsenter, preserving exit statuses. The watchdog is a real
# host systemd transient timer whose target nsenters the target namespace.
#
# Evidence: $SADR_RECOVERY_EVIDENCE/r3-* (default $TMPDIR/vih-e2e-evidence).
# shellcheck disable=SC2317 # functions are invoked by the shared harness or its traps
set -euo pipefail
if [ "${SADR_QUAL_LOCKED:-0}" != 1 ]; then
    export SADR_QUAL_LOCKED=1
    exec "$(cd "$(dirname "$0")" && pwd)/lock.sh" bash "$0" "$@"
fi
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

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

# ---- R3-specific overrides of the shared R2 harness ------------------------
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
        echo "         the lock is free, so no other execution is active; clear them explicitly" >&2
        exit 3
    fi
}

cleanup() {
    set +e
    systemctl stop sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    systemctl stop sadr-r3-cleanup.timer sadr-r3-cleanup.service 2>/dev/null
    systemctl reset-failed sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    systemctl reset-failed sadr-r3-cleanup.timer sadr-r3-cleanup.service 2>/dev/null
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

assert_no_owned_r3() {
    local rules t10000 t10001 proto
    rules=$(ip netns exec "$TARGET_NS" ip -6 rule show 2>/dev/null) || return 1
    printf '%s\n' "$rules" | grep -qE '^(21029|21030|21031):' && return 1
    printf '%s\n' "$rules" | grep -Fq 'fd42:901::a1' && return 1
    [ "$(printf '%s\n' "$rules" | grep -cE '^(1041[0-4]):')" -eq 5 ] || return 1
    t10000=$(ip netns exec "$TARGET_NS" ip -6 route show table 10000 2>/dev/null || true)
    t10001=$(ip netns exec "$TARGET_NS" ip -6 route show table 10001 2>/dev/null || true)
    [ -z "$t10000" ] || return 1
    [ -z "$t10001" ] || return 1
    proto=$(ip netns exec "$TARGET_NS" ip -6 route show table all 2>/dev/null | grep -c 'proto 194' || true)
    [ "$proto" -eq 0 ] || return 1
    [ "$(ip netns exec "$TARGET_NS" ip -6 route show table 41913 2>/dev/null | grep -c .)" -eq 2 ] || return 1
    return 0
}

host_fingerprint() {
    { ip -6 rule show; echo '##DEFAULTS'; ip -6 route show default; } 2>/dev/null |
        sed -E 's/ expires [0-9]+sec//g; s/[[:space:]]+/ /g; s/ $//' |
        sha256sum | awk '{print $1}'
}
host_owned_objects() {
    { ip -6 rule show; ip -6 route show table all; } 2>/dev/null |
        grep -E '^(21029|21030|21031):|fd42:901::a1|proto 194' || true
}

# Patch the generated R2 shim to drive the R3 unit and runtime names. The shim
# is a temporary harness file; the reviewed R3 scripts are not modified.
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
}

run_r3() { # mode out
    local mode=$1 out=$2
    local na
    na=$(date -u -d "@$(( $(date -u +%s) + 600 ))" +%Y-%m-%dT%H:%M:%SZ)
    mkdir -p "$out"
    ip netns exec "$CTRL_NS" env HOME="$HOME" PATH="$TMP/bin:$PATH" \
        SADR_QUAL_ROUTER=ubnt@target \
        SADR_QUAL_DEVICE_FINGERPRINT="$FP" \
        SADR_QUAL_CTRL_IF=vxlan-c SADR_QUAL_GW6=fd42:900::1 \
        SADR_QUAL_SSH_KEY="$TMP/id" SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        SADR_QUAL_TEST_ID=R3-internal-whitelist \
        SADR_QUAL_MAX_DURATION=120 SADR_QUAL_NOT_AFTER="$na" \
        SADR_QUAL_APPROVED_SCOPE="fd42:901::a1 21029 21030 21031 10000 10001 fd42:900::a2 fd42:900::a5 fd42:900::/64" \
        SADR_QUAL_RECOVERY="test-harness" \
        SADR_QUAL_ADAPTER_PATH="$ADAPTER" SADR_QUAL_ADAPTER_SHA256="$ADAPTER_SHA" \
        SADR_QUAL_CLEANUP_PATH="$CLEANUP" SADR_QUAL_CLEANUP_SHA256="$CLEANUP_SHA" \
        SADR_QUAL_INSTALL_PATH="$INSTALL" SADR_QUAL_INSTALL_SHA256="$INSTALL_SHA" \
        SADR_QUAL_RECOVER_PATH="$RECOVER" SADR_QUAL_RECOVER_SHA256="$RECOVER_SHA" \
        SADR_QUAL_VERIFIER_PATH="$VERIFIER" SADR_QUAL_VERIFIER_SHA256="$VERIFIER_SHA" \
        SADR_QUAL_MATCH_PROBES="${SADR_TEST_MATCH:-2}" SADR_QUAL_CONTROL_PROBES="${SADR_TEST_CONTROL:-1}" \
        SADR_QUAL_INTERVAL=0.05 \
        SADR_QUAL_ROUND_TRIP_SECONDS=0.1 SADR_QUAL_BOUNDARY_ROUND_TRIPS=1 SADR_QUAL_RECOVERY_MARGIN=1 \
        SADR_QUAL_DEPLOY_SECONDS=1 SADR_QUAL_TEARDOWN_SECONDS=1 SADR_QUAL_LOCAL_SECONDS=1 \
        SADR_QUAL_MUTATION_CUTOFF_SECONDS="${SADR_TEST_MUTATION_CUTOFF:-60}" \
        SADR_QUAL_WATCHDOG_START_SECONDS="${SADR_TEST_WATCHDOG_START:-80}" \
        SADR_QUAL_ABSENCE_DEADLINE_SECONDS="${SADR_TEST_ABSENCE_DEADLINE:-100}" \
        SADR_QUAL_RECOVERY_BUDGET_SECONDS="${SADR_TEST_RECOVERY_BUDGET:-20}" \
        SADR_QUAL_TEARDOWN_RESERVE_SECONDS="${SADR_TEST_TEARDOWN_RESERVE:-10}" \
        SADR_QUAL_D2="${SADR_TEST_D2:-1}" \
        bash "$ADAPTER" "$mode" --out "$out"
}

check_result() { # result.json match control
    python3 - "$1" "$2" "$3" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
m, c = int(sys.argv[2]), int(sys.argv[3])

def fail(msg):
    raise SystemExit("R3 result check: " + msg)

if d.get("status") != "pass":
    fail(f"status={d.get('status')} failure={d.get('failure')}")
if d.get("experiment", {}).get("status") != "pass":
    fail("experiment status is not pass")
if d.get("cleanup", {}).get("device", {}).get("status") != "pass":
    fail(f"device cleanup={d.get('cleanup', {}).get('device')}")
if d.get("cleanup", {}).get("recovery", {}).get("verdict") != "PASS":
    fail(f"recovery={d.get('cleanup', {}).get('recovery')}")
stages = {s["stage"]: s for s in d.get("stages", [])}
for name in ("stage_a", "stage_b", "stage_c", "stage_d", "stage_e", "stage_f", "stage_g"):
    if stages.get(name, {}).get("status") != "pass":
        fail(f"{name}={stages.get(name)}")
ts = d["cleanup"]["recovery"]["timestamps"]
for k in ("mutation_boundary", "watchdog_armed", "last_mutation", "recovery_started",
          "absence_verified", "watchdog_teardown", "runtime_removed", "final_verification"):
    if not ts.get(k):
        fail(f"missing recovery timestamp {k}: {ts}")
p = d.get("probes", {})
def val(stage, key, want):
    got = p.get(stage, {}).get(key)
    if got != want:
        fail(f"probes.{stage}.{key}={got} want {want}")
def atleast(stage, key, want):
    got = p.get(stage, {}).get(key)
    if got is None or got < want:
        fail(f"probes.{stage}.{key}={got} want >= {want}")

val("a", "i_delivered", m); val("a", "e_delivered", m)
val("a", "control_delivered", c)
atleast("a", "i_main", m); atleast("a", "e_main", m)
val("a", "i_provider", 0); val("a", "e_provider", 0)

val("b", "i_delivered", m); val("b", "e_delivered", m)
val("b", "i_main", 0); val("b", "e_main", 0)
atleast("b", "i_provider", m); atleast("b", "e_provider", m)
atleast("b", "i_provider_to_dest", m); atleast("b", "e_provider_to_dest", m)
val("b", "control_delivered", c)

val("c", "i_delivered", m); atleast("c", "i_main", m); val("c", "i_provider", 0)
val("c", "e_delivered", m); val("c", "e_main", 0)
atleast("c", "e_provider", m); atleast("c", "e_provider_to_dest", m)
val("c", "control_delivered", c)

for stage in ("d", "d2", "e"):
    val(stage, "i_delivered", 0); val(stage, "i_main", 0)
    val(stage, "i_provider", 0); val(stage, "i_provider_to_dest", 0)
    atleast(stage, "e_provider", m); val(stage, "e_main", 0)
    val(stage, "control_delivered", c)

val("f", "i_delivered", m); atleast("f", "i_main", m); val("f", "i_provider", 0)
atleast("f", "e_provider", m); val("f", "e_main", 0)
val("f", "control_delivered", c)

val("g", "i_delivered", m); val("g", "e_delivered", m)
atleast("g", "i_main", m); atleast("g", "e_main", m)
val("g", "i_provider", 0); val("g", "e_provider", 0)
val("g", "control_delivered", c)

gd = d.get("guard_discrimination", {})
if gd.get("offdevice_internal_table_guard_D2") != "pass":
    fail(f"guard discrimination: {gd}")
print("R3 result evidence checked")
PY
}

verifier_r3() { # --owned|--post
    PATH="$TMP/bin:$PATH" SADR_QUAL_ROUTER=ubnt@target SADR_QUAL_SSH_KEY="$TMP/id" \
        SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        bash "$VERIFIER" "$1" fd42:901::a1 21029 21030 21031 10000 10001 fd42:900::a2
}

qualify_kernel_env() {
    local log="$EVID/r3-env-qualification.log" ok=1
    : >"$log"
    q() { printf '%s\n' "$*" | tee -a "$log"; }
    qfail() { q "FAIL: $*"; FAILS=$((FAILS + 1)); ok=0; }

    ip netns exec "$TARGET_NS" ip -6 rule add from fd42:9f::1 unreachable pref 21040
    if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21040:.*unreachable'; then
        q "rule add observed: $(ip netns exec "$TARGET_NS" ip -6 rule show | grep '^21040:')"
    else qfail "rule add not visible"; fi
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:9f::1 unreachable pref 21040
    if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21040:'; then qfail "rule del left the rule"; else
        q "rule remove observed: pref 21040 absent"
    fi

    ip netns exec "$TARGET_NS" ip -6 route add fd42:9f::2/128 dev vxlan-t table 10002
    if ip netns exec "$TARGET_NS" ip -6 route show table 10002 | grep -q 'fd42:9f::2'; then
        q "route add observed: $(ip netns exec "$TARGET_NS" ip -6 route show table 10002)"
    else qfail "route add not visible"; fi
    ip netns exec "$TARGET_NS" ip -6 route del fd42:9f::2/128 table 10002

    local want rc
    for want in 0 1 42 127; do
        rc=0
        case "$want" in
            0) PATH="$TMP/bin:$PATH" ssh -q ubnt@target true >/dev/null 2>&1 || rc=$? ;;
            1) PATH="$TMP/bin:$PATH" ssh -q ubnt@target false >/dev/null 2>&1 || rc=$? ;;
            42) PATH="$TMP/bin:$PATH" ssh -q ubnt@target 'sh -c "exit 42"' >/dev/null 2>&1 || rc=$? ;;
            127) PATH="$TMP/bin:$PATH" ssh -q ubnt@target 'sadr-no-such-command' >/dev/null 2>&1 || rc=$? ;;
        esac
        if [ "$rc" -eq "$want" ]; then q "exit status preserved: $want"; else qfail "exit status want $want got $rc"; fi
    done

    systemctl reset-failed sadr-r3-env.timer sadr-r3-env.service 2>/dev/null || true
    if systemd-run --unit=sadr-r3-env --on-active=2 --timer-property=AccuracySec=1s \
        "$TMP/timer-wrap.sh" 'ip -6 rule add from fd42:9f::3 unreachable pref 21041' >/dev/null 2>&1; then
        local fired=0
        for _ in $(seq 1 40); do
            if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21041:'; then fired=1; break; fi
            sleep 0.5
        done
        if [ "$fired" -eq 1 ]; then
            q "watchdog path fired independently in the target namespace"
            ip netns exec "$TARGET_NS" ip -6 rule del from fd42:9f::3 unreachable pref 21041
        else qfail "watchdog timer did not run the target command"; fi
        systemctl stop sadr-r3-env.timer 2>/dev/null || true
        systemctl reset-failed sadr-r3-env.timer sadr-r3-env.service 2>/dev/null || true
    else qfail "cannot arm a transient watchdog timer"; fi

    [ "$ok" -eq 1 ] && pass "R3 environment self-qualification (real kernel, exit status, watchdog)"
}

# ---- main -------------------------------------------------------------------
HOST_FP_BEFORE=$(host_fingerprint)
env_prerequisites
setup
patch_shim
qualify_kernel_env

BASELINE_OUT="$EVID/r3-baseline"
if run_r3 --baseline "$BASELINE_OUT"; then
    pass "R3 baseline A through the real reviewed adapter"
else
    fail "R3 baseline exit=$? (see $BASELINE_OUT)"
fi
if assert_no_owned_r3; then pass "R3 baseline leaves no owned state"; else fail "R3 baseline left owned state"; fi
if [ "$(runtime_dirs_r3)" -eq 0 ]; then pass "R3 baseline leaves no runtime directory"; else fail "R3 baseline left a runtime directory"; fi
# The baseline created and removed its endpoints; the target can retain stale
# neighbour entries with the old MACs. Clear only the lab interface so the
# execute run's refresh starts from a clean state. This is lab-only harness
# hygiene, not a production mutation.
ip netns exec "$TARGET_NS" ip -6 neigh flush dev vxlan-t 2>/dev/null || true

OUT="$EVID/r3"
rc=0
run_r3 --execute "$OUT" || rc=$?
if [ "$rc" -ne 0 ]; then
    fail "R3 A-G adapter exit=$rc (see $OUT)"
else
    pass "R3 A-G adapter exit=0"
fi
if check_result "$OUT/adapter-result.json" "${SADR_TEST_MATCH:-2}" "${SADR_TEST_CONTROL:-1}" >"$EVID/r3-result-check.log" 2>&1; then
    pass "R3 A-G result evidence, D2 discrimination and recovery verdicts"
else
    fail "R3 A-G result evidence ($(tail -2 "$EVID/r3-result-check.log" | tr '\n' ' '))"
fi
if assert_no_owned_r3; then pass "R3 independent kernel state: no owned rules/routes in either table"; else fail "R3 independent kernel state: owned state remains"; fi
if [ "$(runtime_dirs_r3)" -eq 0 ]; then pass "R3 runtime directory absent"; else fail "R3 runtime directory remains"; fi
if systemctl show sadr-r3-cleanup.timer -p ActiveState 2>/dev/null | grep -q 'ActiveState=active'; then
    fail "R3 watchdog still active after recovery"
else
    pass "R3 watchdog inactive after recovery"
fi
if verifier_r3 --post >"$EVID/r3-verifier-post.log" 2>&1; then
    pass "R3 independent --post verification (both tables, all priorities, protected state)"
else
    fail "R3 independent --post verification failed ($(tail -2 "$EVID/r3-verifier-post.log" | tr '\n' ' '))"
fi

leaked=$(host_owned_objects)
if [ -n "$leaked" ]; then fail "host default namespace contains R3 state: $(printf '%s' "$leaked" | head -2 | tr '\n' ' ')"; else
    pass "host default namespace contains no R3 state"
fi
if [ "$(host_fingerprint)" = "$HOST_FP_BEFORE" ]; then
    pass "host RPDB and default routes unchanged ($HOST_FP_BEFORE)"
else
    fail "host RPDB/default routes changed"
fi

if [ "$FAILS" -eq 0 ]; then
    echo "R3 REAL-KERNEL E2E: PASS"
    exit 0
fi
echo "R3 REAL-KERNEL E2E: FAIL ($FAILS)" >&2
exit 1
