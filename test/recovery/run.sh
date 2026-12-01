#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Disposable real-kernel R2 recovery qualification: environment self-check and
# the full A-F sequence through the real reviewed scripts.
#
# See docs/phase-vi-h/offdevice-qualification.md. Evidence is kept outside the
# repository (SADR_RECOVERY_EVIDENCE, default $TMPDIR/vih-e2e-evidence).
set -euo pipefail
if [ "${SADR_QUAL_LOCKED:-0}" != 1 ]; then
    export SADR_QUAL_LOCKED=1
    exec "$(cd "$(dirname "$0")" && pwd)/lock.sh" bash "$0" "$@"
fi
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

env_prerequisites

# ---- environment self-qualification (Phase VI-H section 2) -------------------
# Nothing below trusts A-F until the harness has demonstrated, with real kernel
# reads, that it can mutate and revert routing state, that the simulated
# transport preserves exit statuses, that the watchdog path runs without the
# controller, and that the host default namespace is untouched.
HOST_FP_BEFORE=""
host_fingerprint() {
    # `expires Nsec` counts down on its own for RA-derived defaults, so it is
    # stripped: the shape must be stable, not the remaining lifetime.
    { ip -6 rule show; echo '##DEFAULTS'; ip -6 route show default; } 2>/dev/null |
        sed -E 's/ expires [0-9]+sec//g; s/[[:space:]]+/ /g; s/ $//' |
        sha256sum | awk '{print $1}'
}
host_owned_objects() {
    { ip -6 rule show; ip -6 route show table all; } 2>/dev/null |
        grep -E '^(2103[0-9]|2104[01]):|fd42:901::a1|proto 194' || true
}

qualify_env() {
    local log="$EVID/env-qualification.log" ok=1 rc=0
    : >"$log"
    q() { printf '%s\n' "$*" | tee -a "$log"; }
    qfail() { q "FAIL: $*"; FAILS=$((FAILS + 1)); ok=0; }

    # 1. Real IPv6 rule create/read/remove in the target namespace.
    ip netns exec "$TARGET_NS" ip -6 rule add from fd42:9f::1 unreachable pref 21040
    if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21040:.*unreachable'; then
        q "rule add observed: $(ip netns exec "$TARGET_NS" ip -6 rule show | grep '^21040:')"
    else
        qfail "rule add not visible in the kernel RPDB"
    fi
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:9f::1 unreachable pref 21040
    if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21040:'; then
        qfail "rule del left the rule behind"
    else
        q "rule remove observed: pref 21040 absent"
    fi

    # 2. Real IPv6 route create/read/remove in a scratch table.
    ip netns exec "$TARGET_NS" ip -6 route add fd42:9f::2/128 dev vxlan-t table 10002
    if ip netns exec "$TARGET_NS" ip -6 route show table 10002 | grep -q 'fd42:9f::2'; then
        q "route add observed: $(ip netns exec "$TARGET_NS" ip -6 route show table 10002)"
    else
        qfail "route add not visible in table 10002"
    fi
    ip netns exec "$TARGET_NS" ip -6 route del fd42:9f::2/128 table 10002
    if [ -n "$(ip netns exec "$TARGET_NS" ip -6 route show table 10002)" ]; then
        qfail "route del left the route behind"
    else
        q "route remove observed: table 10002 empty"
    fi

    # 3. The simulated transport preserves real exit statuses.
    for want in 0 1 42 127; do
        rc=0
        case "$want" in
            0) PATH="$TMP/bin:$PATH" ssh -q ubnt@target true >/dev/null 2>&1 || rc=$? ;;
            1) PATH="$TMP/bin:$PATH" ssh -q ubnt@target false >/dev/null 2>&1 || rc=$? ;;
            42) PATH="$TMP/bin:$PATH" ssh -q ubnt@target 'sh -c "exit 42"' >/dev/null 2>&1 || rc=$? ;;
            127) PATH="$TMP/bin:$PATH" ssh -q ubnt@target 'sadr-no-such-command' >/dev/null 2>&1 || rc=$? ;;
        esac
        if [ "$rc" -eq "$want" ]; then
            q "exit status preserved through the simulated transport: $want"
        else
            qfail "exit status not preserved: want $want got $rc"
        fi
    done
    # A real kernel failure must also survive the transport unchanged.
    rc=0
    PATH="$TMP/bin:$PATH" ssh -q ubnt@target 'ip -6 route show table 19999' >/dev/null 2>&1 || rc=$?
    direct=0
    ip netns exec "$TARGET_NS" ip -6 route show table 19999 >/dev/null 2>&1 || direct=$?
    if [ "$rc" -eq "$direct" ]; then
        q "kernel failure status preserved: exit $rc (direct $direct)"
    else
        qfail "kernel failure status changed: transport $rc direct $direct"
    fi

    # 4. The device-local watchdog path executes with no controller in the loop.
    systemctl reset-failed sadr-r2-canary.timer sadr-r2-canary.service 2>/dev/null || true
    if systemd-run --unit=sadr-r2-canary --on-active=2 \
        --timer-property=AccuracySec=1s "$TMP/timer-wrap.sh" \
        'ip -6 rule add from fd42:9f::3 unreachable pref 21041' >/dev/null 2>&1; then
        local fired=0
        for _ in $(seq 1 40); do
            if ip netns exec "$TARGET_NS" ip -6 rule show | grep -q '^21041:'; then fired=1; break; fi
            sleep 0.5
        done
        if [ "$fired" -eq 1 ]; then
            q "watchdog path fired independently: timer unit ran the target-namespace command"
            ip netns exec "$TARGET_NS" ip -6 rule del from fd42:9f::3 unreachable pref 21041
        else
            qfail "watchdog timer did not run the target-namespace command"
        fi
        systemctl stop sadr-r2-canary.timer 2>/dev/null || true
        systemctl reset-failed sadr-r2-canary.timer sadr-r2-canary.service 2>/dev/null || true
    else
        qfail "cannot arm a transient watchdog timer on this host"
    fi

    # 5. Containment: the host default namespace carries no experiment state and
    #    its RPDB/default routes are byte-identical to the pre-run fingerprint.
    local leaked
    leaked=$(host_owned_objects)
    if [ -n "$leaked" ]; then
        qfail "host default namespace contains experiment state: $(printf '%s' "$leaked" | head -3 | tr '\n' ' ')"
    else
        q "containment: no experiment rule/route/selector/proto-194 in the host default namespace"
    fi
    if [ "$(host_fingerprint)" = "$HOST_FP_BEFORE" ]; then
        q "containment: host RPDB and default routes unchanged ($HOST_FP_BEFORE)"
    else
        qfail "host RPDB/default routes changed: $HOST_FP_BEFORE -> $(host_fingerprint)"
    fi
    # The production router is unreachable from this harness by construction:
    # every "ssh" is the shim and there is no route to any production address.
    q "transport: every device command executes in $TARGET_NS through the shim; no network transport to any router exists"

    [ "$ok" -eq 1 ] && pass "environment self-qualification (kernel mutation, exit status, watchdog, containment)"
}

qualify_captures() {
    local e2_matching e3_matching
    e2_matching=$(tcpdump -nn -r "$EVID/af/e2.pcap" 2>/dev/null | grep -c 'fd42:901::a1' || true)
    e3_matching=$(tcpdump -nn -r "$EVID/af/e3.pcap" 2>/dev/null | grep -c 'fd42:901::a1' || true)
    {
        echo "destination endpoint e2 capture: $e2_matching selector datagram(s)"
        echo "provider endpoint e3 capture:     $e3_matching selector datagram(s)"
    } | tee -a "$EVID/env-qualification.log"
    if [ "$e2_matching" -ge 1 ] && [ "$e3_matching" -ge 1 ]; then
        pass "independent captures show the selector on both forwarding paths (e2=$e2_matching e3=$e3_matching)"
    else
        fail "packet captures do not show both paths (e2=$e2_matching e3=$e3_matching)"
    fi
}

check_af_result() {
    python3 - "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["status"] == "pass", d.get("failure")
assert d["experiment"]["status"] == "pass"
assert d["cleanup"]["device"]["status"] == "pass", d["cleanup"]
assert d["cleanup"]["recovery"]["verdict"] == "PASS", d["cleanup"]["recovery"]
ts = d["cleanup"]["recovery"]["timestamps"]
for k in ("mutation_boundary", "watchdog_armed", "last_mutation", "recovery_started",
          "absence_verified", "watchdog_teardown", "runtime_removed", "final_verification"):
    assert ts.get(k), (k, ts)
stages = {s["stage"]: s for s in d["stages"]}
for s in ("stage_a", "stage_b", "stage_c", "stage_d", "stage_e", "stage_f"):
    assert stages[s]["status"] == "pass", (s, stages[s])
p = d["probes"]
assert p["a_matching"] == 1 and p["a_control"] == 1, p
assert p["b_matching"] == 0 and p["b_control"] == 1, p
assert p["c_matching"] == 0 and p["c_control"] == 1, p
assert p["d_matching"] == 0 and p["d_control"] == 1, p
assert p["e_matching"] == 0 and p["e_control"] == 1, p
assert p["f_matching"] == 1 and p["f_control"] == 1, p
print("A-F result evidence checked")
PY
}

run_af() {
    local out="$EVID/af" rc=0
    set +e
    run_adapter "$out"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        fail "A-F adapter exit=$rc (see $out)"
        return
    fi
    if ! check_af_result "$out/adapter-result.json" >"$EVID/af-check.log" 2>&1; then
        fail "A-F result evidence ($(tail -2 "$EVID/af-check.log" | tr '\n' ' '))"
    fi
    if ! assert_no_owned; then fail "A-F independent kernel state: owned state remains"; fi
    if timer_active sadr-r2-cleanup.timer; then fail "A-F watchdog still active after recovery"; fi
    if grep -q 'recovery attempts rc=' "$out/adapter.log" 2>/dev/null; then
        if [ -s "$out/device-recovery-attempts.log" ]; then
            pass "A-F per-attempt recovery evidence retained"
        else
            fail "A-F per-attempt recovery evidence is missing or empty"
        fi
    fi
    if verifier --post >"$EVID/af-verifier-post.log" 2>&1; then
        pass "A-F main/provider/terminal/restoration and positive absence"
    else
        fail "A-F independent --post verifier failed ($(tail -2 "$EVID/af-verifier-post.log" | tr '\n' ' '))"
    fi
}

# ---- main -------------------------------------------------------------------
HOST_FP_BEFORE=$(host_fingerprint)
setup
qualify_env
run_af
qualify_captures || true
if [ "$FAILS" -eq 0 ]; then
    echo "RECOVERY E2E: PASS"
    exit 0
fi
echo "RECOVERY E2E: FAIL ($FAILS)" >&2
exit 1
