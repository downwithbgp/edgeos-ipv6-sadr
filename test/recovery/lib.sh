#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Shared environment for the disposable real-kernel R2 recovery qualification.
#
# The target and controller sides are network namespaces on the development
# host. The adapter and device-local scripts are the real reviewed files. The
# simulated SSH transport parses the real ssh invocations and executes the real
# commands in the target namespace, preserving exit statuses. The watchdog is a
# real host systemd transient timer whose target nsenters the target namespace.
# Nothing reaches the production router or the host default routing namespace.

# The exclusive execution lock is taken by the entry scripts (lock.sh) before
# this file is sourced, so a conflicting invocation never reaches this code.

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
CREATED_NS=()
FAILS=0
RD=""
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }

# shellcheck disable=SC2317 # invoked by the EXIT trap
cleanup() {
    set +e
    systemctl stop sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    systemctl reset-failed sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null
    for n in ${CREATED_NS[@]+"${CREATED_NS[@]}"}; do
        ip netns del "$n" 2>/dev/null
    done
    [ -n "$TARGET_PID" ] && kill "$TARGET_PID" 2>/dev/null
    rm -rf /run/sadr-r2-* 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT

env_prerequisites() {
    [ "$(id -u)" -eq 0 ] || { echo "recovery E2E must run as root" >&2; exit 2; }
    local t
    for t in ip nsenter systemd-run systemctl tcpdump python3 sha256sum; do
        command -v "$t" >/dev/null 2>&1 || { echo "recovery E2E missing tool: $t" >&2; exit 2; }
    done
    # The watchdog must be a real systemd timer; fail loudly rather than fake it.
    if [ ! -d /run/systemd/system ]; then
        echo "RECOVERY E2E: BLOCKED (no host systemd for the watchdog)" >&2
        exit 2
    fi
    case "$(systemctl is-system-running 2>/dev/null || true)" in
        running|degraded) ;;
        *) echo "RECOVERY E2E: BLOCKED (host systemd not usable)" >&2; exit 2 ;;
    esac
}

FP=$(printf 'Test Model\n02:00:00:00:00:01\n' | sha256sum | awk '{print $1}')
ADAPTER="$ROOT/qualification/adapters/r2-canary.sh"
CLEANUP="$ROOT/qualification/adapters/r2-cleanup.sh"
INSTALL="$ROOT/qualification/adapters/r2-install.sh"
RECOVER="$ROOT/qualification/adapters/r2-recover.sh"
ADAPTER_SHA=$(sha256sum "$ADAPTER" | awk '{print $1}')
CLEANUP_SHA=$(sha256sum "$CLEANUP" | awk '{print $1}')
INSTALL_SHA=$(sha256sum "$INSTALL" | awk '{print $1}')
RECOVER_SHA=$(sha256sum "$RECOVER" | awk '{print $1}')

# A free lock proves no other execution is active, so anything left behind is
# dead evidence from an earlier run. It is never silently deleted: the operator
# is told exactly what to clear.
assert_no_stale_resources() {
    local n stale=""
    for n in "$CTRL_NS" "$TARGET_NS"; do
        if ip netns list 2>/dev/null | awk '{print $1}' | grep -qx "$n"; then stale="$stale namespace:$n"; fi
    done
    for n in /run/sadr-r2-*; do
        [ -d "$n" ] && stale="$stale dir:$n"
    done
    case "$(systemctl show sadr-r2-cleanup.timer -p LoadState 2>/dev/null)" in
        *LoadState=loaded*) stale="$stale unit:sadr-r2-cleanup.timer" ;;
    esac
    if [ -n "$stale" ]; then
        echo "BLOCKED: stale qualification resources:$stale" >&2
        echo "         the lock is free, so no other execution is active; clear them explicitly" >&2
        exit 3
    fi
}

setup() {
    assert_no_stale_resources
    ip netns add "$CTRL_NS" && CREATED_NS+=("$CTRL_NS")
    ip netns add "$TARGET_NS" && CREATED_NS+=("$TARGET_NS")
    ip netns exec "$CTRL_NS" ip link add veth-c type veth peer name veth-t
    ip netns exec "$CTRL_NS" ip link set veth-t netns "$TARGET_NS"
    ip netns exec "$CTRL_NS" ip link set veth-c up
    ip netns exec "$CTRL_NS" ip -4 addr add 192.0.2.2/30 dev veth-c
    ip netns exec "$CTRL_NS" ip link set lo up
    ip netns exec "$TARGET_NS" ip link set veth-t up
    ip netns exec "$TARGET_NS" ip -4 addr add 192.0.2.1/30 dev veth-t
    ip netns exec "$TARGET_NS" ip link set lo up
    ip netns exec "$TARGET_NS" sysctl -qw net.ipv6.conf.all.forwarding=1
    ip netns exec "$TARGET_NS" ip link add vxlan-t type vxlan id 900 local 192.0.2.1 remote 192.0.2.2 dev veth-t dstport 4789
    ip netns exec "$TARGET_NS" ip link set vxlan-t up
    ip netns exec "$TARGET_NS" ip -6 addr add fd42:900::1/64 dev vxlan-t nodad
    ip netns exec "$TARGET_NS" sysctl -qw net.ipv6.conf.vxlan-t.accept_ra=0
    ip netns exec "$CTRL_NS" ip link add vxlan-c type vxlan id 900 local 192.0.2.2 remote 192.0.2.1 dev veth-c dstport 4789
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

    mkdir -p "$TMP/bin" "$TMP/targetbin" "$TMP/inj"
    # Target-side `ip`: injection seam. SADR_TEST_IP_MODE applies for the whole
    # run; a delayed mode file ($TMP/inj/ipmode) corrupts only the recovery
    # reads, after the experiment has been installed.
    # Modes: fail_rule_read / empty_rule_read / garbage_rule_read /
    # fail_route_read / empty_route_read / garbage_route_read / fail_del /
    # fail_del_lookup / fail_del_terminal / fail_del_unicast.
    # A "once:" prefix injects the failure once and then returns to normal, so a
    # boundary failure does not also disable the recovery path that follows it.
    cat >"$TMP/targetbin/ip" <<EOF
#!/bin/bash
REAL=/usr/sbin/ip
[ "\${SADR_SNAPSHOT:-}" = 1 ] && exec "\$REAL" "\$@"
mode=\${SADR_TEST_IP_MODE:-ok}
[ -f "$TMP/inj/ipmode" ] && mode=\$(cat "$TMP/inj/ipmode")
once=0
case "\$mode" in once:*) once=1; mode=\${mode#once:} ;; esac
fired=0
case "\$mode:\$*" in
    fail_rule_read:"-6 rule show") fired=1 ;;
    empty_rule_read:"-6 rule show") printf ''; exit 0 ;;
    garbage_rule_read:"-6 rule show") echo "not a rule"; exit 0 ;;
    fail_route_read:"-6 route show table 10001") fired=1 ;;
    empty_route_read:"-6 route show table 10001") printf ''; exit 0 ;;
    garbage_route_read:"-6 route show table 10001") echo "not a route"; exit 0 ;;
esac
if [ "\$fired" -eq 0 ]; then
    case "\$mode" in
        fail_del) case "\$*" in "-6 route del "*|"-6 rule del "*) fired=1 ;; esac ;;
        fail_del_lookup) case "\$*" in "-6 rule del "*"pref 21030") fired=1 ;; esac ;;
        fail_del_terminal) case "\$*" in "-6 rule del "*"pref 21031") fired=1 ;; esac ;;
        fail_del_unicast) case "\$*" in "-6 route del fd42:900::a2"*) fired=1 ;; esac ;;
        fail_del_guard) case "\$*" in "-6 route del unreachable default"*) fired=1 ;; esac ;;
    esac
fi
if [ "\$fired" -eq 1 ]; then
    [ "\$once" -eq 1 ] && printf 'ok' > "$TMP/inj/ipmode"
    /bin/sh "$TMP/snapshot.sh" 2>/dev/null || true
    exit 2
fi
exec "\$REAL" "\$@"
EOF
    cat >"$TMP/targetbin/vtysh" <<'EOF'
#!/bin/sh
printf 'Total number of neighbors 0\nTotal number of Established sessions 0\n'
EOF
    chmod +x "$TMP/targetbin/ip" "$TMP/targetbin/vtysh"

    # Independent snapshot at the injection point: plain kernel reads from the
    # target namespace, taken by the shim (outside) or the ip wrapper (inside).
    cat >"$TMP/snapshot.sh" <<EOF
#!/bin/sh
export SADR_SNAPSHOT=1
out="$TMP/inj/snapshot.txt"
{
    printf 'utc=%s\n' "\$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'rules=%s\n' "\$(ip -6 rule show 2>/dev/null | tr '\n' '|')"
    printf 'table10001=%s\n' "\$(ip -6 route show table 10001 2>/dev/null | tr '\n' '|')"
    printf 'proto194=%s\n' "\$(ip -6 route show table all 2>/dev/null | grep -c 'proto 194')"
    printf 'protected=%s\n' "\$(ip -6 rule show 2>/dev/null | grep -cE '^(1041[0-4]):')"
    printf 'table41913=%s\n' "\$(ip -6 route show table 41913 2>/dev/null | grep -c .)"
} >>"\$out"
EOF
    chmod +x "$TMP/snapshot.sh"

    cat >"$TMP/timer-wrap.sh" <<EOF
#!/bin/sh
exec env PATH="$TMP/targetbin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \\
    SADR_TEST_IP_MODE=ok nsenter -t $TARGET_PID -n -m /bin/sh -c "\$1"
EOF
    chmod +x "$TMP/timer-wrap.sh"

    # SSH transport shim: parses the real ssh invocation and executes the real
    # command in the target namespace, preserving the exit status. Injection
    # seams (all optional, read from the environment of the adapter):
    #   SADR_INJ_FAIL        substring; a matching command fails before running
    #   SADR_INJ_FAIL_N      only that occurrence (default 1)
    #   SADR_INJ_AFTER       substring; after a matching command succeeds, arm
    #                        the next command with SADR_INJ_AFTER_ACTION
    #   SADR_INJ_AFTER_N     only that occurrence (default 1)
    #   SADR_INJ_AFTER_ACTION  fail (default) | dead | ipmode:<mode> |
    #                        breakcleanup (make the deployed cleanup script fail)
    #   SADR_INJ_FAIL2       a second substring that always fails
    #   SADR_INJ_STATUS      status for the injected failure (default 1)
    #   SADR_TEST_WRAP       command prefix, e.g. "timeout -s TERM 9"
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
occ() { # counter-name -> prints the new count
    n=\$(cat "$TMP/inj/\$1" 2>/dev/null || echo 0); n=\$((n + 1))
    printf '%s' "\$n" > "$TMP/inj/\$1"; printf '%s' "\$n"
}
matches() { case "\$cmd" in *"\$1"*) return 0 ;; esac; return 1; }


snap() { SADR_SNAPSHOT=1 nsenter -t $TARGET_PID -n -m /bin/sh "$TMP/snapshot.sh" 2>/dev/null || true; }
if [ -f "$TMP/inj/dead" ]; then snap; echo "ssh: connect to host target port 22: Connection timed out" >&2; exit 255; fi
# The monotonic clock read is not a mutation and must neither consume an armed
# injection nor shift the scenario's command sequence. It runs after the dead
# transport check, so a lost target also loses its clock read.
case "\$cmd" in
    *"/proc/uptime"*) nsenter -t $TARGET_PID -n -m /bin/sh -c "\$cmd"; exit \$? ;;
esac
if [ -f "$TMP/inj/armed" ]; then
    act=\$(cat "$TMP/inj/armed"); rm -f "$TMP/inj/armed"
    case "\$act" in
        dead) : >"$TMP/inj/dead"; snap; echo "ssh: connection reset by peer" >&2; exit 255 ;;
        ipmode:*) printf '%s' "\${act#ipmode:}" >"$TMP/inj/ipmode"; snap ;;
        breakcleanup)
            for f in /run/sadr-r2-*/r2-cleanup.sh; do
                [ -f "\$f" ] && printf '#!/bin/sh\nexit 1\n' >"\$f"
            done ;;
        fail) snap; echo "ssh: injected failure at the boundary" >&2; exit "\${SADR_INJ_STATUS:-1}" ;;
    esac
fi
if [ -n "\${SADR_INJ_FAIL:-}" ] && matches "\$SADR_INJ_FAIL"; then
    if [ "\$(occ failcount)" -ge "\${SADR_INJ_FAIL_N:-1}" ]; then
        snap; echo "ssh: injected failure" >&2; exit "\${SADR_INJ_STATUS:-1}"
    fi
fi
if [ -n "\${SADR_INJ_FAIL2:-}" ] && matches "\$SADR_INJ_FAIL2"; then
    snap; echo "ssh: injected failure (second seam)" >&2; exit "\${SADR_INJ_STATUS:-1}"
fi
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
        systemd-run --unit=sadr-r2-cleanup --on-active="\$on" --timer-property=AccuracySec=1s "$TMP/timer-wrap.sh" "\$rest"
        rc=\$? ;;
    systemctl\ *) systemctl \${cmd#systemctl }; rc=\$? ;;
    *)
        env PATH="$TMP/targetbin:\$PATH" SADR_TEST_IP_MODE="\${SADR_TEST_IP_MODE:-ok}" \\
            nsenter -t $TARGET_PID -n -m /bin/sh -c "\$cmd"
        rc=\$? ;;
esac
if [ "\$rc" -eq 0 ] && [ -n "\${SADR_INJ_AFTER:-}" ] && matches "\$SADR_INJ_AFTER"; then
    if [ "\$(occ aftercount)" -ge "\${SADR_INJ_AFTER_N:-1}" ]; then
        printf '%s' "\${SADR_INJ_AFTER_ACTION:-fail}" > "$TMP/inj/armed"
    fi
fi
exit \$rc
EOF
    chmod +x "$TMP/bin/ssh"

    # Capture-read injection seam. Live captures (-w) pass through; a read (-r)
    # fails while the marker exists, which is how the zero-delivery capture
    # regression is driven.
    cat >"$TMP/bin/tcpdump" <<EOF
#!/bin/bash
case " \$* " in
    *" -w "*) exec /usr/bin/tcpdump "\$@" ;;
esac
# Only the endpoint evidence captures are injectable; the source capture and
# live captures pass through.
case "\$*" in
    *"/e2.pcap"*|*"/e3.pcap"*) ;;
    *) exec /usr/bin/tcpdump "\$@" ;;
esac
if [ -f "$TMP/inj/capture-fail" ]; then
    echo "tcpdump: error reading dump file: Invalid argument" >&2
    exit 1
fi
exec /usr/bin/tcpdump "\$@"
EOF
    chmod +x "$TMP/bin/tcpdump"
}

# reset_injection: clear injection state and any leftover device state, so each
# scenario starts from the same protected baseline A-F started from.
reset_injection() {
    rm -f "$TMP/inj/armed" "$TMP/inj/dead" "$TMP/inj/ipmode" "$TMP/inj/failcount" "$TMP/inj/aftercount" \
        "$TMP/inj/snapshot.txt"
    systemctl stop sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null || true
    systemctl reset-failed sadr-r2-cleanup.timer sadr-r2-cleanup.service 2>/dev/null || true
    rm -rf /run/sadr-r2-* 2>/dev/null
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:901::a1 unreachable pref 21031 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 rule del from fd42:901::a1 lookup 10001 pref 21030 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 route del unreachable default metric 4096 proto 194 table 10001 2>/dev/null || true
    ip netns exec "$TARGET_NS" ip -6 route del fd42:900::a2 via fd42:900::a4 dev vxlan-t metric 1024 proto 194 table 10001 2>/dev/null || true
    return 0
}

run_adapter() { # out-dir [extra env ...]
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
        SADR_QUAL_TEST_ID=R2-provider-table \
        SADR_QUAL_MAX_DURATION="${SADR_TEST_MAXDUR:-120}" SADR_QUAL_NOT_AFTER="$na" \
        SADR_QUAL_APPROVED_SCOPE="fd42:901::a1 21030 21031 10001" \
        SADR_QUAL_RECOVERY="test-harness" \
        SADR_QUAL_ADAPTER_PATH="${SADR_TEST_ADAPTER_PATH:-$ADAPTER}" \
        SADR_QUAL_ADAPTER_SHA256="${SADR_TEST_ADAPTER_SHA:-$ADAPTER_SHA}" \
        SADR_QUAL_CLEANUP_PATH="$CLEANUP" SADR_QUAL_CLEANUP_SHA256="$CLEANUP_SHA" \
        SADR_QUAL_INSTALL_PATH="$INSTALL" SADR_QUAL_INSTALL_SHA256="$INSTALL_SHA" \
        SADR_QUAL_RECOVER_PATH="$RECOVER" SADR_QUAL_RECOVER_SHA256="$RECOVER_SHA" \
        SADR_QUAL_MATCH_PROBES=1 SADR_QUAL_CONTROL_PROBES=1 SADR_QUAL_INTERVAL=0.05 \
        SADR_QUAL_ROUND_TRIP_SECONDS=0.1 SADR_QUAL_BOUNDARY_ROUND_TRIPS=1 SADR_QUAL_RECOVERY_MARGIN=1 \
        SADR_QUAL_DEPLOY_SECONDS=1 SADR_QUAL_TEARDOWN_SECONDS=1 SADR_QUAL_LOCAL_SECONDS=1 \
        SADR_QUAL_MUTATION_CUTOFF_SECONDS="${SADR_TEST_MUTATION_CUTOFF:-40}" \
        SADR_QUAL_WATCHDOG_START_SECONDS="${SADR_TEST_WATCHDOG_START:-70}" \
        SADR_QUAL_ABSENCE_DEADLINE_SECONDS="${SADR_TEST_ABSENCE_DEADLINE:-90}" \
        SADR_QUAL_RECOVERY_BUDGET_SECONDS="${SADR_TEST_RECOVERY_BUDGET:-20}" \
        SADR_QUAL_TEARDOWN_RESERVE_SECONDS="${SADR_TEST_TEARDOWN_RESERVE:-10}" \
        "$@" bash "${SADR_TEST_ADAPTER_PATH:-$ADAPTER}" --execute --out "$out"
}

assert_no_owned() {
    ip netns exec "$TARGET_NS" ip -6 rule show | grep -qE '^(21030|21031):' && return 1
    [ -z "$(ip netns exec "$TARGET_NS" ip -6 route show table 10001 2>/dev/null)" ] || return 1
    ! ip netns exec "$TARGET_NS" ip -6 route show table all | grep -q 'proto 194' || return 1
    [ "$(ip netns exec "$TARGET_NS" ip -6 rule show | grep -cE '^(1041[0-4]):')" -eq 5 ] || return 1
    [ "$(ip netns exec "$TARGET_NS" ip -6 route show table 41913 | grep -c .)" -eq 2 ] || return 1
    return 0
}

timer_active() { # [unit]
    systemctl show "${1:-sadr-r2-cleanup.timer}" -p ActiveState 2>/dev/null | grep -q 'ActiveState=active'
}

# systemd prints LoadState before ActiveState regardless of the request order,
# so the snapshot is "loaded/active", "loaded/inactive" or "not-found/inactive".
timer_state() { # [unit]
    systemctl show "${1:-sadr-r2-cleanup.timer}" -p ActiveState -p LoadState 2>/dev/null |
        sed 's/^ActiveState=//; s/^LoadState=//' | tr '\n' '/' | sed 's|/$||; s|^/||'
}

runtime_dirs() {
    local n=0 d
    for d in /run/sadr-r2-*; do [ -d "$d" ] && n=$((n + 1)); done
    printf '%s\n' "$n"
}

# Independent kernel-state snapshot: plain `ip` reads in the target namespace
# plus systemd state. It never goes through the adapter or the device scripts.
kernel_state() {
    local rules table
    rules=$(ip netns exec "$TARGET_NS" ip -6 rule show 2>/dev/null || true)
    table=$(ip netns exec "$TARGET_NS" ip -6 route show table 10001 2>/dev/null || true)
    KS_LOOKUP=$(printf '%s\n' "$rules" | grep -c '^21030:' || true)
    KS_TERMINAL=$(printf '%s\n' "$rules" | grep -c '^21031:' || true)
    KS_FOREIGN_RULES=$(printf '%s\n' "$rules" | grep -cE '^(1041[0-4]):' || true)
    KS_TABLE_LINES=$(printf '%s\n' "$table" | grep -c . || true)
    KS_PROTO194=$(ip netns exec "$TARGET_NS" ip -6 route show table all 2>/dev/null | grep -c 'proto 194' || true)
    KS_41913=$(ip netns exec "$TARGET_NS" ip -6 route show table 41913 2>/dev/null | grep -c . || true)
    KS_TIMER=$(timer_state sadr-r2-cleanup.timer)
    KS_RUNDIR=$(runtime_dirs)
    KS_OWNED=$((KS_LOOKUP + KS_TERMINAL + KS_PROTO194))
}

kernel_state_json() {
    printf '{"owned":%s,"lookup":%s,"terminal":%s,"table10001":%s,"proto194":%s,"protected":%s,"table41913":%s,"timer":"%s","rundirs":%s}' \
        "$KS_OWNED" "$KS_LOOKUP" "$KS_TERMINAL" "$KS_TABLE_LINES" "$KS_PROTO194" \
        "$KS_FOREIGN_RULES" "$KS_41913" "$KS_TIMER" "$KS_RUNDIR"
}

# install_owned: deploy the real scripts into a root-owned runtime directory and
# install owned objects with the real installer, in the reviewed order.
install_owned() { # deadline-epoch [step ...]
    local deadline=$1; shift
    local steps="${*:-terminal guard unicast lookup}"
    local deadline_uptime
    # Exercise the monotonic admission path in the real kernel too.
    deadline_uptime=$(ip netns exec "$TARGET_NS" cut -d' ' -f1 /proc/uptime | cut -d. -f1)
    deadline_uptime=$((deadline_uptime + 600))
    RD="/run/sadr-r2-$(date -u +%s)-$$"
    ip netns exec "$TARGET_NS" install -d -m 0700 -o root -g root "$RD" || return 1
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$INSTALL" "$RD/r2-install.sh" || return 1
    ip netns exec "$TARGET_NS" install -m 0755 -o root -g root "$CLEANUP" "$RD/r2-cleanup.sh" || return 1
    local step
    # shellcheck disable=SC2086 # the step list is deliberately word-split
    for step in $steps; do
        ip netns exec "$TARGET_NS" sh "$RD/r2-install.sh" "$step" fd42:901::a1 21030 21031 10001 \
            fd42:900::a2 fd42:900::a4 vxlan-t "$deadline" "$RD" "$deadline_uptime" >>"$TMP/install.log" 2>&1 || return 1
    done
    return 0
}

run_cleanup() { # full cleanup
    ip netns exec "$TARGET_NS" sh "$RD/r2-cleanup.sh" fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$RD/cleanup.log" "$RD"
}

run_cleanup_step() { # unicast|guard
    ip netns exec "$TARGET_NS" sh "$RD/r2-cleanup.sh" --step "$1" fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$RD/cleanup.log" "$RD"
}

run_cleanup_verify() {
    ip netns exec "$TARGET_NS" sh "$RD/r2-cleanup.sh" --verify fd42:901::a1 21030 21031 10001 \
        fd42:900::a2 fd42:900::a4 vxlan-t "$RD/cleanup.log" "$RD"
}

verifier() { # --owned|--post
    PATH="$TMP/bin:$PATH" SADR_QUAL_ROUTER=ubnt@target SADR_QUAL_SSH_KEY="$TMP/id" \
        SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
        bash "$ROOT/qualification/adapters/r2-verify-clean.sh" "$1"
}
