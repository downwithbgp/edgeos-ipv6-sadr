#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Disposable real-kernel R2 recovery qualification.
#
# The target and controller sides are network namespaces on the development
# host. The adapter and device-local scripts are the real reviewed files. The
# simulated SSH transport parses the real ssh invocations and executes the real
# commands in the target namespace/controller namespace, preserving exit
# statuses. The watchdog is a real host systemd transient timer whose target
# nsenters the target namespace. Nothing reaches the production router or the
# host default routing namespace.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
CTRL_NS=sadr-r2-c
TARGET_NS=sadr-r2-t
# Protected foreign RPDB shape replayed from the target: five source-qualified
# rules on a Route64-like prefix and one host address. None matches the
# synthetic selector, so the SADR priorities are actually reached.
PROTECTED_PREFIX=2001:db8:6400::/56
PROTECTED_HOST=2001:db8:6400::13
TMP=$(mktemp -d "${TMPDIR:-/tmp}/vih-e2e.XXXXXX")
EVID=${SADR_RECOVERY_EVIDENCE:-${TMPDIR:-/tmp}/vih-e2e-evidence}
mkdir -p "$EVID"
TARGET_PID=""
FAILS=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }

# shellcheck disable=SC2317 # invoked by the EXIT trap
cleanup() {
    set +e
    systemctl stop sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    systemctl reset-failed sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    for n in $(ip netns list 2>/dev/null | awk '{print $1}' | grep -E '^sadr-(e|r2)'); do
        ip netns del "$n" 2>/dev/null
    done
    [ -n "$TARGET_PID" ] && kill "$TARGET_PID" 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT

[ "$(id -u)" -eq 0 ] || { echo "recovery E2E must run as root" >&2; exit 2; }
for t in ip nsenter systemd-run systemctl tcpdump python3 sha256sum; do
    command -v "$t" >/dev/null 2>&1 || { echo "recovery E2E missing tool: $t" >&2; exit 2; }
done
# The watchdog must be a real systemd timer; fail loudly rather than fake it.
if [ ! -d /run/systemd/system ]; then
    echo "RECOVERY E2E: BLOCKED (no host systemd for the watchdog)" >&2
    exit 2
fi
systemd_state=$(systemctl is-system-running 2>/dev/null || true)
case "$systemd_state" in
    running|degraded) ;;
    *) echo "RECOVERY E2E: BLOCKED (host systemd state: ${systemd_state:-unknown})" >&2; exit 2 ;;
esac

FP=$(printf 'Test Model\n02:00:00:00:00:01\n' | sha256sum | awk '{print $1}')
ADAPTER="$ROOT/qualification/adapters/r2-canary.sh"
CLEANUP="$ROOT/qualification/adapters/r2-cleanup.sh"
INSTALL="$ROOT/qualification/adapters/r2-install.sh"
ADAPTER_SHA=$(sha256sum "$ADAPTER" | awk '{print $1}')
CLEANUP_SHA=$(sha256sum "$CLEANUP" | awk '{print $1}')
INSTALL_SHA=$(sha256sum "$INSTALL" | awk '{print $1}')
NA=$(date -u -d "@$(( $(date -u +%s) + 600 ))" +%Y-%m-%dT%H:%M:%SZ)

setup() {
    ip netns add "$CTRL_NS"
    ip netns add "$TARGET_NS"
    ip netns exec "$CTRL_NS" ip link add veth-c type veth peer name veth-t
    ip netns exec "$CTRL_NS" ip link set veth-t netns "$TARGET_NS"
    ip netns exec "$CTRL_NS" ip link set veth-c up
    ip netns exec "$CTRL_NS" ip -4 addr add 10.200.0.2/30 dev veth-c
    ip netns exec "$CTRL_NS" ip link set lo up
    ip netns exec "$TARGET_NS" ip link set veth-t up
    ip netns exec "$TARGET_NS" ip -4 addr add 10.200.0.1/30 dev veth-t
    ip netns exec "$TARGET_NS" ip link set lo up
    ip netns exec "$TARGET_NS" sysctl -qw net.ipv6.conf.all.forwarding=1
    ip netns exec "$TARGET_NS" ip link add vxlan-t type vxlan id 900 local 10.200.0.1 remote 10.200.0.2 dev veth-t dstport 4789
    ip netns exec "$TARGET_NS" ip link set vxlan-t up
    ip netns exec "$TARGET_NS" ip -6 addr add fd42:900::1/64 dev vxlan-t nodad
    ip netns exec "$TARGET_NS" sysctl -qw net.ipv6.conf.vxlan-t.accept_ra=0
    ip netns exec "$CTRL_NS" ip link add vxlan-c type vxlan id 900 local 10.200.0.2 remote 10.200.0.1 dev veth-c dstport 4789
    ip netns exec "$CTRL_NS" ip link set vxlan-c up
    ip netns exec "$CTRL_NS" ip -6 addr add fd42:900::2/64 dev vxlan-c nodad
    # Protected foreign state, replayed from the recorded target shape: five
    # source-qualified rules that never match the synthetic selector, two of
    # them terminal, plus two table 41913 routes.
    ip netns exec "$TARGET_NS" ip -6 rule add from "$PROTECTED_PREFIX" lookup main suppress_prefixlength 0 pref 10410
    ip netns exec "$TARGET_NS" ip -6 rule add from "$PROTECTED_PREFIX" lookup 41913 pref 10411
    ip netns exec "$TARGET_NS" ip -6 rule add from "$PROTECTED_PREFIX" unreachable pref 10412
    ip netns exec "$TARGET_NS" ip -6 rule add from "$PROTECTED_HOST" lookup 41913 pref 10413
    ip netns exec "$TARGET_NS" ip -6 rule add from "$PROTECTED_HOST" unreachable pref 10414
    ip netns exec "$TARGET_NS" ip -6 route add blackhole 2001:db8:13::/64 table 41913
    ip netns exec "$TARGET_NS" ip -6 route add blackhole 2001:db8:14::/64 table 41913
    ip netns exec "$TARGET_NS" sleep infinity & TARGET_PID=$!
    sleep 0.3

    mkdir -p "$TMP/bin" "$TMP/targetbin"
    cat >"$TMP/targetbin/ip" <<'EOF'
#!/bin/bash
REAL=/usr/sbin/ip
mode=${SADR_TEST_IP_MODE:-ok}
case "$mode:$*" in
    fail_rule_read:"-6 rule show") exit 2 ;;
    garbage_rule_read:"-6 rule show") echo "not a rule"; exit 0 ;;
    fail_route_read:"-6 route show table 10001") exit 2 ;;
    garbage_route_read:"-6 route show table 10001") echo "not a route"; exit 0 ;;
    fail_del:"-6 route del "*|fail_del:"-6 rule del "*) exit 2 ;;
esac
exec "$REAL" "$@"
EOF
    cat >"$TMP/targetbin/vtysh" <<'EOF'
#!/bin/sh
printf 'Total number of neighbors 0\nTotal number of Established sessions 0\n'
EOF
    chmod +x "$TMP/targetbin/ip" "$TMP/targetbin/vtysh"

    cat >"$TMP/timer-wrap.sh" <<EOF
#!/bin/sh
exec env PATH="$TMP/targetbin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \\
    SADR_TEST_IP_MODE=ok nsenter -t $TARGET_PID -n -m /bin/sh -c "\$1"
EOF
    chmod +x "$TMP/timer-wrap.sh"

    cat >"$TMP/bin/ssh" <<EOF
#!/bin/bash
host=""; cmd=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -q|-4|-6|-T|-n|-N|-v) shift ;;
        -o|-i|-p|-l|-F|-E) shift; shift ;;
        -*) shift ;;
        *) host=\$1; shift; cmd=\${1:-}; shift; break ;;
    esac
done
case "\$cmd" in
    *__SADR_ID_BEGIN__*)
        printf '__SADR_ID_BEGIN__ 1\nversion=EdgeRouter.ER-e50.v3.0.1.5862409.test\nkernel=4.14.54-UBNT\nmodel=Test Model\nmac=02:00:00:00:00:01\n__SADR_ID_END__ 1\n'
        exit 0 ;;
esac
case "\$cmd" in "sudo -n "*) cmd=\${cmd#sudo -n } ;; esac
case "\$cmd" in
    systemd-run\ --unit=sadr-r2-cleanup*)
        on=\$(printf '%s' "\$cmd" | sed -n 's/.*--on-active=\([0-9][0-9]*\).*/\1/p')
        rest=\$(printf '%s' "\$cmd" | sed 's/^systemd-run --unit=[^ ]* --on-active=[^ ]* --timer-property=[^ ]* //')
        exec systemd-run --unit=sadr-r2-cleanup --on-active="\$on" --timer-property=AccuracySec=1s "$TMP/timer-wrap.sh" "\$rest" ;;
    systemctl\ *)
        exec systemctl \${cmd#systemctl } ;;
esac
exec env PATH="$TMP/targetbin:\$PATH" SADR_TEST_IP_MODE="\${SADR_TEST_IP_MODE:-ok}" \\
    nsenter -t $TARGET_PID -n -m /bin/sh -c "\$cmd"
EOF
    chmod +x "$TMP/bin/ssh"
}

run_adapter() { # out-dir [extra env ...]
    local out=$1; shift
    mkdir -p "$out"
    ip netns exec "$CTRL_NS" env HOME="$HOME" PATH="$TMP/bin:$PATH" \
        SADR_QUAL_ROUTER=ubnt@target \
        SADR_QUAL_DEVICE_FINGERPRINT="$FP" \
        SADR_QUAL_CTRL_IF=vxlan-c SADR_QUAL_GW6=fd42:900::1 \
        SADR_QUAL_SSH_KEY="$TMP/id" SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        SADR_QUAL_TEST_ID=R2-provider-table \
        SADR_QUAL_MAX_DURATION=120 SADR_QUAL_NOT_AFTER="$NA" \
        SADR_QUAL_APPROVED_SCOPE="fd42:901::a1 21030 21031 10001" \
        SADR_QUAL_RECOVERY="test-harness" \
        SADR_QUAL_ADAPTER_PATH="$ADAPTER" SADR_QUAL_ADAPTER_SHA256="$ADAPTER_SHA" \
        SADR_QUAL_CLEANUP_PATH="$CLEANUP" SADR_QUAL_CLEANUP_SHA256="$CLEANUP_SHA" \
        SADR_QUAL_INSTALL_PATH="$INSTALL" SADR_QUAL_INSTALL_SHA256="$INSTALL_SHA" \
        SADR_QUAL_MATCH_PROBES=1 SADR_QUAL_CONTROL_PROBES=1 SADR_QUAL_INTERVAL=0.05 \
        SADR_QUAL_ROUND_TRIP_SECONDS=0.1 SADR_QUAL_BOUNDARY_ROUND_TRIPS=1 SADR_QUAL_RECOVERY_MARGIN=1 \
        SADR_QUAL_DEPLOY_SECONDS=1 SADR_QUAL_TEARDOWN_SECONDS=1 SADR_QUAL_LOCAL_SECONDS=1 \
        "$@" bash "$ADAPTER" --execute --out "$out"
}

assert_no_owned() {
    ip netns exec "$TARGET_NS" ip -6 rule show | grep -qE '^(21030|21031):' && return 1
    [ -z "$(ip netns exec "$TARGET_NS" ip -6 route show table 10001 2>/dev/null)" ] || return 1
    ! ip netns exec "$TARGET_NS" ip -6 route show table all | grep -q 'proto 194' || return 1
    [ "$(ip netns exec "$TARGET_NS" ip -6 rule show | grep -cE '^(1041[0-4]):')" -eq 5 ] || return 1
    [ "$(ip netns exec "$TARGET_NS" ip -6 route show table 41913 | grep -c .)" -eq 2 ] || return 1
    return 0
}

timer_active() {
    systemctl show sadr-r2-cleanup.timer -p ActiveState 2>/dev/null | grep -q 'ActiveState=active'
}

verifier() { # --owned|--post
    PATH="$TMP/bin:$PATH" SADR_QUAL_ROUTER=ubnt@target SADR_QUAL_SSH_KEY="$TMP/id" \
        SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        bash "$ROOT/qualification/adapters/r2-verify-clean.sh" "$1"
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

    # 6. Independent packet observation is checked after A-F, once the
    #    per-endpoint captures exist (qualify_captures).

    [ "$ok" -eq 1 ] && pass "environment self-qualification (kernel mutation, exit status, watchdog, containment)"
}

qualify_captures() {
    local e2_matching e3_matching ok=1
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
        ok=0
    fi
    return $((1 - ok))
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
    if timer_active; then fail "A-F watchdog still active after recovery"; fi
    if verifier --post >"$EVID/af-verifier-post.log" 2>&1; then
        pass "A-F main/provider/terminal/restoration and positive absence"
    else
        fail "A-F independent --post verifier rc=$? ($(tail -2 "$EVID/af-verifier-post.log" | tr '\n' ' '))"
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
