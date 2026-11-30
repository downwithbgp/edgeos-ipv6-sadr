#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# R2 provider-table adapter: one bounded session, stages A-F.
#
# Envelope (maintainer decision, Phase VI-E §3):
#   source        fd42:901::a1/128       (one synthetic source)
#   provider table 10001                 (one table; 10000 is never populated)
#   lookup rule    21030                 from S lookup 10001
#   terminal rule  21031                 from S unreachable
#   table 10001    one unicast route for DEST via a distinguishable synthetic
#                  provider next hop + one unreachable default
# No main-table change, no second provider table, no new router interface or
# VXLAN tunnel. The provider next hop is a controller-side endpoint (E3), so the
# provider path differs from the main-table path by next-hop MAC and by which
# endpoint observes the packet.
#
# Stages:
#   A baseline      matching + control through the existing configuration
#   B selection     terminal installed first, then guard, unicast, lookup
#   C withdrawal    remove only the owned unicast route
#   D terminal      remove only the unreachable default, terminal RPDB remains
#   E restoration   restore the default and the unicast route
#   F restoration   provider lookup and table routes removed, terminal last
#
# Result handling follows the Phase VI-E §2 corrections: stage results are
# durable, the result is written atomically, SIGPIPE cannot interrupt recovery,
# and the experiment, orchestration and cleanup verdicts are independent.
# shellcheck disable=SC2317,SC2329 # trap/fallback functions invoked indirectly
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=/dev/null
. "$ROOT/qualification/lib/identity.sh"
# shellcheck source=/dev/null
. "$ROOT/qualification/lib/controller.sh"
# shellcheck source=/dev/null
. "$ROOT/qualification/lib/probes.sh"

SELECTOR=${SADR_QUAL_SELECTOR:-fd42:901::a1}
LOOKUP_PREF=${SADR_QUAL_LOOKUP_PREF:-21030}
TERMINAL_PREF=${SADR_QUAL_TERMINAL_PREF:-21031}
TABLE=${SADR_QUAL_TABLE:-10001}
PORT=${SADR_QUAL_PORT:-54321}
MATCH_N=${SADR_QUAL_MATCH_PROBES:-10}
CONTROL_N=${SADR_QUAL_CONTROL_PROBES:-5}
INTERVAL=${SADR_QUAL_INTERVAL:-0.2}
HOPLIMIT=${SADR_QUAL_HOPLIMIT:-64}
MIN_MEM_MB=${SADR_QUAL_MIN_AVAILABLE_MB:-32}
ROUTER=${SADR_QUAL_ROUTER:-}
TEST_ID=${SADR_QUAL_TEST_ID:-}
SCOPE=${SADR_QUAL_APPROVED_SCOPE:-}
NOT_AFTER=${SADR_QUAL_NOT_AFTER:-}
MAXDUR=${SADR_QUAL_MAX_DURATION:-}
CONTROLLER_DEADLINE=${SADR_QUAL_CONTROLLER_DEADLINE:-300}
FINGERPRINT=${SADR_QUAL_DEVICE_FINGERPRINT:-}
DEVICE_ID=${SADR_QUAL_DEVICE_ID:-}
ADAPTER_SHA=${SADR_QUAL_ADAPTER_SHA256:-}
CLEANUP_PATH=${SADR_QUAL_CLEANUP_PATH:-}
CLEANUP_SHA=${SADR_QUAL_CLEANUP_SHA256:-}
INSTALL_PATH=${SADR_QUAL_INSTALL_PATH:-}
INSTALL_SHA=${SADR_QUAL_INSTALL_SHA256:-}
RECOVER_PATH=${SADR_QUAL_RECOVER_PATH:-$ROOT/qualification/adapters/r2-recover.sh}
RECOVER_SHA=${SADR_QUAL_RECOVER_SHA256:-}
CTRL_IF=${SADR_QUAL_CTRL_IF:-}
CTRL_GW6=${SADR_QUAL_GW6:-}
SSH_KEY=${SADR_QUAL_SSH_KEY:-$HOME/.ssh/id_ed25519}
MODE=plan
OUT=${SADR_QUAL_OUT:-}
SSH_OPTS=(-q -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=yes -o UserKnownHostsFile="${SADR_QUAL_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}")

usage() {
    cat >&2 <<'EOF'
usage: r2-canary.sh --plan|--preflight|--baseline|--execute --out DIR
Requires the R1 harness environment plus:
  SADR_QUAL_LOOKUP_PREF (21030), SADR_QUAL_TERMINAL_PREF (21031),
  SADR_QUAL_TABLE (10001), SADR_QUAL_INSTALL_PATH/SHA256 (r2-install.sh),
  SADR_QUAL_CLEANUP_PATH/SHA256 (r2-cleanup.sh),
  SADR_QUAL_CTRL_IF and SADR_QUAL_GW6 for the lab VXLAN path.
--baseline runs Stage 0, Stage 1 and stage A only; it never deploys a device
runtime file, arms a device timer or changes the target RPDB.
EOF
    exit 2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --plan) MODE=plan; shift ;;
        --preflight) MODE=preflight; shift ;;
        --baseline) MODE=baseline; shift ;;
        --execute) MODE=execute; shift ;;
        --out) [ $# -ge 2 ] || usage; OUT=$2; shift 2 ;;
        -h|--help) usage ;;
        *) usage ;;
    esac
done
[ -n "$OUT" ] || usage
mkdir -p "$OUT"

RESULT_FILE="$OUT/adapter-result.json"
STAGES_FILE="$OUT/stages.jsonl"
DIAG_FILE="$OUT/diagnostics.jsonl"
SSHLOG="$OUT/ssh.stderr.log"
SUBLOG="$OUT/subprocess.log"
CTRLERR="$OUT/controller.err"
: >"$STAGES_FILE"
: >"$DIAG_FILE"
: >"$SSHLOG"
: >"$SUBLOG"
: >"$CTRLERR"

utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# Monotonic seconds on the controller. /proc/uptime is unaffected by a
# wall-clock step; `date` is only a fallback for a non-Linux controller.
mono_now() {
    if [ -r /proc/uptime ]; then
        cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1
    else
        date -u +%s
    fi
}
MONO_START=$(mono_now)

# valid_rundir PATH: the exact expected directory identity. Absolute, no "..",
# directly under the approved runtime root, the reviewed name shape, and not a
# symlink. Used before any removal decision.
valid_rundir() {
    local p=${1:-} b
    case "$p" in /*) ;; *) return 1 ;; esac
    case "$p" in *..*) return 1 ;; esac
    [ "$(dirname "$p")" = "/run" ] || return 1
    b=$(basename "$p")
    printf '%s' "$b" | grep -Eq '^sadr-r2-[0-9]+-[0-9]+$' || return 1
    [ -L "$p" ] && return 1
    return 0
}

trap '' PIPE

# ---- timing model ----------------------------------------------------------
# Measured on the target 2026-11-28 rather than assumed. Ten samples of
# `ssh ... true` gave 1129-1357 ms (median 1175 ms) and a batched three-command
# read cost the same 1160-1191 ms, so nearly all of the cost is connection
# setup: the budget scales with ROUND TRIPS, not with the number of commands
# inside one call. 1.4 s is used as the conservative per-round-trip figure.
#
# The post-boundary sequence makes 44 SSH round trips. Sixteen of them are
# already inside the measured VI-D deploy (11 s) and teardown (8 s) times, so
# only the remaining 28 are charged separately here. The three added reads are
# the boundary, arming and post-recovery monotonic clock reads.
#
# Window relationship for the Phase VII-A 240 s authorization, resolved
# explicitly so no margin is doubled or omitted:
#   MAXDUR               240 s  final authorization boundary
#   MUTATION_CUTOFF      110 s  last admitted install (installer cutoff)
#   WATCHDOG_START       120 s  watchdog activation, not the 210 s value
#   ABSENCE_DEADLINE     210 s  verified-absence / lateness deadline
#   RECOVERY_BUDGET       85 s  conservative 3-attempt recovery + overhead
#   TEARDOWN_RESERVE      30 s  final controller reserve inside 240 s
#   RECOVERY_MARGIN       15 s  normal-sequence margin before the cutoff
# The installer receives CUTOFF_*; the recovery wrapper receives DEADLINE_*
# (the absence deadline); the timer offset is computed from WATCHDOG_UPTIME.
# The gate below requires model + margin <= MUTATION_CUTOFF and
# WATCHDOG_START + RECOVERY_BUDGET <= ABSENCE_DEADLINE, with
# ABSENCE_DEADLINE + TEARDOWN_RESERVE <= MAXDUR.
ROUND_TRIP_SECONDS=${SADR_QUAL_ROUND_TRIP_SECONDS:-1.4}
RECOVERY_MARGIN=${SADR_QUAL_RECOVERY_MARGIN:-15}
BOUNDARY_ROUND_TRIPS=${SADR_QUAL_BOUNDARY_ROUND_TRIPS:-28}
DEPLOY_SECONDS=${SADR_QUAL_DEPLOY_SECONDS:-11}
TEARDOWN_SECONDS=${SADR_QUAL_TEARDOWN_SECONDS:-8}
LOCAL_SECONDS=${SADR_QUAL_LOCAL_SECONDS:-2}
MUTATION_CUTOFF=${SADR_QUAL_MUTATION_CUTOFF_SECONDS:-110}
WATCHDOG_START=${SADR_QUAL_WATCHDOG_START_SECONDS:-120}
ABSENCE_DEADLINE=${SADR_QUAL_ABSENCE_DEADLINE_SECONDS:-210}
RECOVERY_BUDGET=${SADR_QUAL_RECOVERY_BUDGET_SECONDS:-85}
TEARDOWN_RESERVE=${SADR_QUAL_TEARDOWN_RESERVE_SECONDS:-30}

# phase_seconds: one probe phase sends MATCH_N matching and CONTROL_N control
# datagrams concurrently, then settles. No SSH is involved.
phase_seconds() {
    awk -v m="$MATCH_N" -v c="$CONTROL_N" -v i="$INTERVAL" \
        'BEGIN { n = (m > c ? m : c); printf "%d", n * i + 1.5 }'
}

r2_timing_model() { # prints "<seconds> <breakdown>"
    # awk, not $(( )): the per-round-trip charge is fractional.
    awk -v d="$DEPLOY_SECONDS" -v p="$(phase_seconds)" -v rt="$BOUNDARY_ROUND_TRIPS" \
        -v s="$ROUND_TRIP_SECONDS" -v t="$TEARDOWN_SECONDS" -v l="$LOCAL_SECONDS" \
        -v m="$RECOVERY_MARGIN" \
        'BEGIN {
            total = d + 5 * p + rt * s + t + l
            printf "%.0f deploy=%s probes=5x%s round_trips=%sx%s teardown=%s local=%s margin=%s\n",
                   total, d, p, rt, s, t, l, m
        }'
}
r2_timing_model_text() { r2_timing_model; }

# timing_window / timing_required: the model plus the recovery margin must fit
# before the mutation-admission cutoff, so normal execution finishes before the
# watchdog start. The absence deadline and final boundary are separate.
timing_window() { r2_timing_model | awk '{print $1;}'; }
timing_required() { printf '%s\n' "$(( $(timing_window) + RECOVERY_MARGIN ))"; }

if [ "$MODE" = "plan" ]; then
    cat <<EOF || true
R2 plan (no device contact, no local change):
  source:        $SELECTOR/128 (synthetic ULA, verified unused)
  provider table $TABLE; lookup pref $LOOKUP_PREF; terminal pref $TERMINAL_PREF
  lookup precedes terminal: $([ "$LOOKUP_PREF" -lt "$TERMINAL_PREF" ] && echo yes || echo no)
  table $TABLE:  one unicast route for DEST via the synthetic provider next hop,
                 plus one unreachable default (metric 4096, proto 194)
  not touched:   main, table 10000, any second provider table, any interface
                 or VXLAN tunnel, rules 10410-10414, table 41913
  probes:        A-F, $MATCH_N matching + $CONTROL_N control per phase, interval ${INTERVAL}s
  timing model:  $(r2_timing_model_text)
  schedule:      cutoff ${MUTATION_CUTOFF}s, watchdog ${WATCHDOG_START}s, absence ${ABSENCE_DEADLINE}s, final ${MAXDUR:-<unset>}s, recovery budget ${RECOVERY_BUDGET}s, teardown reserve ${TEARDOWN_RESERVE}s
  limits:        max ${MAXDUR:-<unset>}s, not_after ${NOT_AFTER:-<unset>}
EOF
    exit 0
fi

# The console is best-effort: the stage and result files are authoritative, and
# neither a broken console pipe nor a closed stdout may interrupt recovery or
# cleanup. Guard both duplications so a dead console cannot abort the run.
if ! exec 3>&1 2>/dev/null; then exec 3>/dev/null; fi
exec >>"$OUT/adapter.log" 2>&1 || true

STARTED_UTC=$(utc)
CURRENT_STAGE=startup
RESULT_STATUS=running
RESULT_CLASS=""
RESULT_MESSAGE=""
FAILURE_STAGE=""
FAILING_COMMAND=""
FAILING_STATUS=""
FAILING_SOURCE=""
EXPERIMENT_STATUS=running
ORCH_STATUS=running
ORCH_EXIT=""
ORCH_SIGNAL=""
DEADLINE_TRIPPED=0
IN_EXIT=0

RUN_TAG=""
NS_E1=""
NS_E2=""
NS_E3=""
MV1=""
MV2=""
MV3=""
IF=""
GW6=""
V6=""
PREFIX=""
DEST=""
CTRLSRC=""
PROVIDER_VIA=""
PREFIX_IF=""
ROUTER_MAC=""
E1_MAC=""
E2_MAC=""
E3_MAC=""
LISTEN_LOG=""
LISTENER_PID=""
E1_PCAP=""
E2_PCAP=""
E3_PCAP=""
RUNDIR=""
DEADLINE=0
DEADLINE_EPOCH=0
DEADLINE_UPTIME=0
CUTOFF_EPOCH=0
CUTOFF_UPTIME=0
WATCHDOG_UPTIME=0
FINAL_BOUNDARY_EPOCH=0
CUTOFF_UTC=""
WATCHDOG_UTC=""
FINAL_BOUNDARY_UTC=""
TIMER_ARMED=0
BOUNDARY=0
BOUNDARY_UTC=""
BOUNDARY_EPOCH=0
BOUNDARY_UPTIME=0
DEVICE_CLEANED=0
RECOVERY_STATE=idle
DEADLINE_BREACH_SECONDS=0
RECOVERY_FAILURE=""
RECOVERY_DETAIL=""
TS_WATCHDOG_ARMED_UTC=""
TS_LAST_MUTATION_UTC=""
TS_RECOVERY_STARTED_UTC=""
TS_ABSENCE_VERIFIED_UTC=""
TS_WATCHDOG_TEARDOWN_UTC=""
TS_RUNTIME_REMOVED_UTC=""
TS_FINAL_VERIFIED_UTC=""
DEVICE_CLEANUP_STATUS=not_attempted
DEVICE_CLEANUP_DETAIL=""
LOCAL_CLEANED=0
LOCAL_CLEANUP_STATUS=not_attempted
LOCAL_CLEANUP_DETAIL=""
RULE_DELETED=""
RULE_ABSENT=0
RULE_CLEANUP_DETAIL=""
TIMER_TEARDOWN_STATUS="not_attempted"
TIMER_TEARDOWN_DETAIL=""
RUNDIR_CLEANUP_STATUS="not_attempted"
RUNDIR_CLEANUP_DETAIL=""
TIMER_ACCURACY=""
VERSION=""
KERNEL=""
PROTECTED_BEFORE=""
T41913_BEFORE=""
BGP_BEFORE=""
DEFAULTS_BEFORE=""
MEM_AVAIL_BEFORE=""
LOOKUP_BEFORE=""
TERMINAL_BEFORE=""
TABLE_BEFORE=""
A_MATCH=0
A_CONTROL=0
B_MATCH=0
B_CONTROL=0
C_MATCH=0
C_CONTROL=0
D_MATCH=0
D_CONTROL=0
E_MATCH=0
E_CONTROL=0
F_MATCH=0
F_CONTROL=0

json_append() { # file event stage status detail [command] [exit_status] [source]
    python3 - "$@" <<'PY'
import datetime, json, sys
path, event, stage, status, detail = sys.argv[1:6]
command = sys.argv[6] if len(sys.argv) > 6 else ""
exit_status = sys.argv[7] if len(sys.argv) > 7 else ""
source = sys.argv[8] if len(sys.argv) > 8 else ""
record = {
    "event": event,
    "stage": stage,
    "status": status,
    "detail": detail,
    "utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
if command:
    record["command"] = command
if exit_status != "":
    record["exit_status"] = exit_status
if source:
    record["source"] = source
with open(path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(record, sort_keys=True) + "\n")
PY
}

stage_enter() { # stage detail
    CURRENT_STAGE=$1
    json_append "$STAGES_FILE" enter "$1" running "$2"
    say "stage $1: $2"
    deadline_check
}

stage_done() { # stage status detail
    local event="done"
    json_append "$STAGES_FILE" "$event" "$1" "$2" "$3"
    say "stage $1: $2"
}

# The controller deadline bounds the whole run. It must never fire from the exit
# path, or the final result would be lost just as it is written.
deadline_check() {
    [ "$IN_EXIT" -eq 0 ] || return 0
    [ "$DEADLINE_TRIPPED" -eq 0 ] || return 0
    local now_mono elapsed
    now_mono=$(mono_now)
    case "$now_mono" in
        ''|*[!0-9]*) elapsed=$SECONDS ;;
        *)
            elapsed=$((now_mono - MONO_START))
            [ "$elapsed" -ge 0 ] || elapsed=$SECONDS
            ;;
    esac
    [ "$elapsed" -le "$CONTROLLER_DEADLINE" ] && return 0
    DEADLINE_TRIPPED=1
    fail controller_deadline "controller execution deadline exceeded (${elapsed}s > ${CONTROLLER_DEADLINE}s)"
}

diag() { # detail [command] [exit_status] [source]
    json_append "$DIAG_FILE" diag "$CURRENT_STAGE" info "$1" "${2:-}" "${3:-}" "${4:-}"
}

class_for_stage() {
    case "$1" in
        privilege) echo controller_prerequisite ;;
        stage0) echo controller_preparation ;;
        stage1) echo target_preflight ;;
        stage_a) echo dataplane_baseline ;;
        boundary|deploy|stage_b|stage_c|stage_d|stage_e) echo device_mutation ;;
        stage_f|cleanup|device_cleanup|controller_cleanup|exit_cleanup|device_teardown) echo cleanup ;;
        *) echo harness ;;
    esac
}

say() { printf '%s %s\n' "$(utc)" "$*" >>"$OUT/adapter.log" 2>/dev/null || true; }

fail() { # class message [exit_status]
    local class=$1 msg=$2 status=${3:-1}
    RESULT_STATUS=fail
    RESULT_CLASS=$class
    RESULT_MESSAGE=$msg
    FAILURE_STAGE=$CURRENT_STAGE
    FAILING_COMMAND=${4:-}
    FAILING_STATUS=$status
    FAILING_SOURCE=${BASH_LINENO[0]:-}
    case "$class" in
        cleanup|controller_cleanup) ;;
        *) EXPERIMENT_STATUS=fail ;;
    esac
    say "FAIL: $msg"
    stage_done "$CURRENT_STAGE" fail "$msg"
    diag "$msg" "${4:-}" "$status" "${BASH_LINENO[0]:-}"
    exit "$status"
}

IN_ERR=0
err_trap() { # status command source-line
    local rc=$1 cmd=$2 line=$3
    [ "$IN_ERR" -eq 1 ] && return 0
    IN_ERR=1
    trap - ERR
    set +e
    RESULT_STATUS=fail
    RESULT_CLASS=$(class_for_stage "$CURRENT_STAGE")
    RESULT_MESSAGE="uncaught command failed (exit $rc): $cmd"
    FAILURE_STAGE=$CURRENT_STAGE
    FAILING_COMMAND=$cmd
    FAILING_STATUS=$rc
    FAILING_SOURCE=$line
    say "FAIL: $RESULT_MESSAGE"
    stage_done "$CURRENT_STAGE" fail "$RESULT_MESSAGE"
    diag "$RESULT_MESSAGE" "$cmd" "$rc" "$line"
    exit "$rc"
}
trap 'err_trap $? "$BASH_COMMAND" "${BASH_LINENO[0]}"' ERR

controller_fail() { # message
    if grep -qiE 'operation not permitted|permission denied' "$CTRLERR" 2>/dev/null; then
        fail controller_prerequisite "$1 (controller privilege)"
    else
        fail controller_preparation "$1"
    fi
}

rssh() { ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "$ROUTER" "$@" 2>>"$SSHLOG"; }
rssh_err() { ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "$ROUTER" "$@" 2>&1; }
rsudo() { rssh "sudo -n $*"; }
rsudo_err() { rssh_err "sudo -n $*"; }

# Monotonic seconds on the target. A failure is a hard failure for every
# caller that is about to mutate: UTC-only enforcement is not accepted when the
# target clock is available, because a wall-clock step could move the window.
device_mono() {
    local out
    out=$(rssh "cut -d' ' -f1 /proc/uptime" 2>/dev/null) || return 1
    out=$(printf '%s' "$out" | cut -d. -f1)
    case "$out" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$out"
}

rule_body_at() { # pref
    local out
    out=$(rssh "ip -6 rule show") || return 1
    printf '%s\n' "$out" | awk -F'\t' -v p="$1:" '$1 == p { body = $2; sub(/[[:space:]]+$/, "", body); print body }'
}
rule_count_at() { # pref
    local out
    out=$(rssh "ip -6 rule show") || return 1
    printf '%s\n' "$out" | awk -F'\t' -v p="$1:" '$1 == p {n++} END {print n+0}'
}
table_routes_now() { rssh "ip -6 route show table $TABLE"; }
table41913_count() {
    local out
    out=$(rssh "ip -6 route show table 41913") || return 1
    printf '%s\n' "$out" | grep -c . || true
}
bgp_counts() {
    local out neighbors established
    out=$(rssh "vtysh -c 'show ip bgp summary' 2>/dev/null") || return 1
    neighbors=$(printf '%s\n' "$out" | awk '/^Total number of neighbors / {print $NF; exit}')
    established=$(printf '%s\n' "$out" | awk '/^Total number of Established sessions / {print $NF; exit}')
    if [ -z "$neighbors" ] || [ -z "$established" ]; then
        return 1
    fi
    printf 'neighbors=%s established=%s\n' "$neighbors" "$established"
}
defaults_now() {
    rssh "ip -4 route show default; ip -6 route show default" |
        sed -E 's/ expires [0-9]+sec//g; s/[[:space:]]+/ /g; s/^ //; s/ $//'
}


# ---- Stage 0: controller preparation ---------------------------------------
derive_local_path() {
    if [ -z "$CTRL_IF" ] || [ -z "$CTRL_GW6" ]; then
        fail controller_preparation "SADR_QUAL_CTRL_IF and SADR_QUAL_GW6 are required for the lab VXLAN path"
    fi
    IF=$CTRL_IF
    GW6=$CTRL_GW6
    ip link show dev "$IF" >/dev/null 2>&1 ||
        fail controller_preparation "controller interface $IF does not exist"
    ip -d link show dev "$IF" 2>/dev/null | grep -q "vxlan id" ||
        fail controller_preparation "controller interface $IF is not a VXLAN device"
    V6=$(ip -6 -o addr show dev "$IF" scope global 2>/dev/null | awk '$4 ~ /\/64$/ {print $4; exit}')
    [ -n "$V6" ] || fail controller_preparation "controller interface $IF has no global /64"
    python3 - "$V6" "$GW6" <<'PY' || fail controller_preparation "SADR_QUAL_GW6 is not inside the controller /64"
import ipaddress, sys
net = ipaddress.ip_network(sys.argv[1], strict=False)
addr = ipaddress.ip_address(sys.argv[2])
raise SystemExit(0 if addr in net else 1)
PY
    local gw_route
    gw_route=$(ip -6 route get "$GW6" oif "$IF" 2>/dev/null) ||
        fail controller_preparation "cannot resolve SADR_QUAL_GW6 on $IF"
    printf '%s' "$gw_route" | grep -q "dev $IF" ||
        fail controller_preparation "SADR_QUAL_GW6 does not resolve on $IF: $gw_route"

    read -r PREFIX DEST CTRLSRC PROVIDER_VIA <<<"$(python3 - "$V6" <<'PY'
import ipaddress, sys
net = ipaddress.ip_network(sys.argv[1], strict=False)
print(net.network_address, net.network_address + 0xa2,
      net.network_address + 0xa3, net.network_address + 0xa4)
PY
)"
    if [ -z "$DEST" ] || [ -z "$CTRLSRC" ] || [ -z "$PROVIDER_VIA" ]; then
        fail controller_preparation "cannot derive the test addresses"
    fi
}

stage0_prepare() {
    stage_enter stage0 "controller preparation"
    derive_local_path
    RUN_TAG=$(sadr_controller_unique_tag)
    printf '%s' "$RUN_TAG" | grep -Eq '^[0-9a-f]{4}$' || fail controller_preparation "cannot generate a unique run tag"
    NS_E1="sadr-e1-$RUN_TAG"
    NS_E2="sadr-e2-$RUN_TAG"
    NS_E3="sadr-e3-$RUN_TAG"
    MV1="mv1-$RUN_TAG"
    MV2="mv2-$RUN_TAG"
    MV3="mv3-$RUN_TAG"
    local n
    for n in "$NS_E1" "$NS_E2" "$NS_E3"; do
        if sadr_controller_ns_exists "$n"; then
            fail controller_preparation "controller namespace collision for $n"
        fi
    done
    local l
    for l in "$MV1" "$MV2" "$MV3"; do
        if ip link show "$l" >/dev/null 2>&1; then
            fail controller_preparation "controller link collision for $l"
        fi
    done
    for n in "$NS_E1" "$NS_E2" "$NS_E3"; do
        if ! ip netns add "$n" 2>"$CTRLERR"; then
            fail controller_prerequisite "cannot create controller namespace $n (CAP_NET_ADMIN?)"
        fi
    done
    local pair
    for pair in "$MV1:$NS_E1" "$MV2:$NS_E2" "$MV3:$NS_E3"; do
        if ! ip link add "${pair%%:*}" link "$IF" type macvlan mode private 2>"$CTRLERR"; then
            controller_fail "cannot create macvlan ${pair%%:*}"
        fi
        ip link set "${pair%%:*}" netns "${pair#*:}" 2>"$CTRLERR" ||
            controller_fail "cannot move ${pair%%:*} into ${pair#*:}"
    done
    ip netns exec "$NS_E1" ip link set lo up
    ip netns exec "$NS_E2" ip link set lo up
    ip netns exec "$NS_E3" ip link set lo up
    ip netns exec "$NS_E1" ip link set "$MV1" up 2>"$CTRLERR" || controller_fail "cannot raise $MV1"
    ip netns exec "$NS_E2" ip link set "$MV2" up 2>"$CTRLERR" || controller_fail "cannot raise $MV2"
    ip netns exec "$NS_E3" ip link set "$MV3" up 2>"$CTRLERR" || controller_fail "cannot raise $MV3"
    if ! sadr_controller_disable_redirects "$MV1" >/dev/null 2>&1; then :; fi
    ip netns exec "$NS_E1" ip -6 addr add "$SELECTOR/128" dev "$MV1" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the selector address"
    ip netns exec "$NS_E1" ip -6 addr add "$CTRLSRC/128" dev "$MV1" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the control source"
    ip netns exec "$NS_E2" ip -6 addr add "$DEST/128" dev "$MV2" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the destination address"
    ip netns exec "$NS_E3" ip -6 addr add "$PROVIDER_VIA/128" dev "$MV3" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the synthetic provider next hop"
    # Wait for the destination's DAD: a tentative address would silently break
    # every probe phase and look like a dataplane failure.
    local dad=""
    for _ in $(seq 1 20); do
        dad=$(ip netns exec "$NS_E2" ip -6 addr show dev "$MV2" 2>"$CTRLERR")
        printf '%s' "$dad" | grep -q 'tentative' || break
        sleep 0.25
    done
    if printf '%s' "$dad" | grep -q 'tentative'; then fail controller_preparation "destination DAD did not complete"; fi
    if printf '%s' "$dad" | grep -q 'dadfailed'; then fail controller_preparation "destination DAD failed (address in use)"; fi
    # A connected route for the controller /64 makes the global next hop
    # resolvable inside the namespaces. The specific DEST/128 route added after
    # it still wins, so the source reaches DEST through the router and never at
    # Layer 2 — that is what makes the two forwarding paths distinguishable.
    ip netns exec "$NS_E1" ip -6 route add "$PREFIX/64" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the controller /64 route in $NS_E1"
    ip netns exec "$NS_E2" ip -6 route add "$PREFIX/64" dev "$MV2" 2>"$CTRLERR" ||
        controller_fail "cannot add the controller /64 route in $NS_E2"
    ip netns exec "$NS_E3" ip -6 route add "$PREFIX/64" dev "$MV3" 2>"$CTRLERR" ||
        controller_fail "cannot add the controller /64 route in $NS_E3"
    ip netns exec "$NS_E1" ip -6 route add "$DEST/128" via "$GW6" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the router path for DEST in $NS_E1"
    ip netns exec "$NS_E1" ip -6 route add default via "$GW6" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the source default route"
    # The destination must not try to reach the synthetic source directly.
    ip netns exec "$NS_E2" ip -6 route add unreachable fd42:901::/64 2>"$CTRLERR" ||
        controller_fail "cannot add the destination blackhole in $NS_E2"
    local e1_route
    e1_route=$(ip netns exec "$NS_E1" ip -6 route get "$DEST" 2>"$CTRLERR") ||
        controller_fail "cannot resolve DEST from the source endpoint"
    printf '%s' "$e1_route" | grep -q "via $GW6" ||
        fail controller_preparation "source route to DEST does not use the router: $e1_route"
    printf '%s' "$e1_route" | grep -q "dev $MV1" ||
        fail controller_preparation "source route to DEST does not use $MV1: $e1_route"
    E1_MAC=$(ip netns exec "$NS_E1" cat "/sys/class/net/$MV1/address" 2>"$CTRLERR") ||
        controller_fail "cannot read $MV1 MAC"
    E2_MAC=$(ip netns exec "$NS_E2" cat "/sys/class/net/$MV2/address" 2>"$CTRLERR") ||
        controller_fail "cannot read $MV2 MAC"
    E3_MAC=$(ip netns exec "$NS_E3" cat "/sys/class/net/$MV3/address" 2>"$CTRLERR") ||
        controller_fail "cannot read $MV3 MAC"
    local m
    for m in "$E1_MAC" "$E2_MAC" "$E3_MAC"; do
        printf '%s' "$m" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' ||
            fail controller_preparation "invalid endpoint MAC: $m"
    done
    [ "$E2_MAC" != "$E3_MAC" ] ||
        fail controller_preparation "the provider next hop is not distinguishable (same MAC as DEST)"

    cat >"$OUT/send.py" <<'PY'
import socket, sys, time
src, dst, port, count, interval, tag, hops = (sys.argv[1], sys.argv[2], int(sys.argv[3]),
    int(sys.argv[4]), float(sys.argv[5]), sys.argv[6], int(sys.argv[7]))
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_UNICAST_HOPS, hops)
s.bind((src, 0))
for i in range(count):
    s.sendto(f"r2 {tag} {i}".encode(), (dst, port))
    time.sleep(interval)
PY
    cat >"$OUT/listener.py" <<'PY'
import socket, sys, time
addr, port, duration, logfile = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.bind((addr, port))
s.settimeout(0.2)
end = time.time() + duration
with open(logfile, "a", encoding="utf-8") as fh:
    while time.time() < end:
        try:
            _, peer = s.recvfrom(2048)
            fh.write(f"SRC {peer[0]}\n")
            fh.flush()
        except socket.timeout:
            pass
PY

    LISTEN_LOG="$OUT/listener.log"
    : >"$LISTEN_LOG"
    ip netns exec "$NS_E2" timeout $((DEADLINE + 20)) python3 "$OUT/listener.py" \
        "$DEST" "$PORT" $((DEADLINE + 20)) "$LISTEN_LOG" >>"$SUBLOG" 2>&1 &
    LISTENER_PID=$!
    ip netns exec "$NS_E1" tcpdump -U -s 0 -i "$MV1" -n -e -v -w "$OUT/e1.pcap" \
        "ip6 and (src host $SELECTOR or src host $CTRLSRC)" >>"$SUBLOG" 2>&1 &
    E1_PCAP=$!
    ip netns exec "$NS_E2" tcpdump -U -s 0 -i "$MV2" -n -e -v -w "$OUT/e2.pcap" \
        "ip6 and dst host $DEST and udp port $PORT" >>"$SUBLOG" 2>&1 &
    E2_PCAP=$!
    ip netns exec "$NS_E3" tcpdump -U -s 0 -i "$MV3" -n -e -v -w "$OUT/e3.pcap" \
        "ip6 and dst host $DEST and udp port $PORT" >>"$SUBLOG" 2>&1 &
    E3_PCAP=$!
    sleep 1
    local pid name
    for pair in "listener:$LISTENER_PID" "e1-capture:$E1_PCAP" "e2-capture:$E2_PCAP" "e3-capture:$E3_PCAP"; do
        name=${pair%%:*}
        pid=${pair#*:}
        if ! kill -0 "$pid" 2>/dev/null; then
            if [ "$name" = "listener" ]; then
                fail controller_prerequisite "controller listener failed to start"
            fi
            fail controller_prerequisite "controller packet capture $name failed to start (CAP_NET_RAW?)"
        fi
    done
    stage_done stage0 pass "namespaces $NS_E1/$NS_E2/$NS_E3; source $SELECTOR/128; dest $DEST/128; provider next hop $PROVIDER_VIA/128 ($E3_MAC) distinguishable from $E2_MAC"
}

# ---- device state, batched into one round trip ------------------------------
# Every stage needs the same three reads. Batching them keeps the run inside the
# authorized window without dropping a single check.
RULES_NOW=""
TABLE_NOW=""
ROUTEGET_NOW=""
device_snapshot() {
    local out rules_rc table_rc
    out=$(rssh_err "printf '##RULES\n'; ip -6 rule show; printf '##RULES_RC=%s\n' \"\$?\"; printf '##TABLE\n'; t=\$(ip -6 route show table $TABLE 2>&1); trc=\$?; if [ \$trc -ne 0 ]; then case \"\$t\" in *'FIB table does not exist'*) trc=0; t=\"\" ;; esac; fi; printf '%s\n' \"\$t\"; printf '##TABLE_RC=%s\n' \"\$trc\"; printf '##GET\n'; ip -6 route get $DEST from $SELECTOR iif $PREFIX_IF 2>&1; printf '##GET_RC=%s\n' \"\$?\"; printf '##END\n'") ||
        return 1
    case "$out" in *"##END"*) ;; *) return 1 ;; esac
    rules_rc=$(printf '%s\n' "$out" | sed -n 's/^##RULES_RC=//p' | head -1)
    table_rc=$(printf '%s\n' "$out" | sed -n 's/^##TABLE_RC=//p' | head -1)
    [ "$rules_rc" = "0" ] || return 1
    [ "$table_rc" = "0" ] || return 1
    RULES_NOW=$(printf '%s\n' "$out" | sed -n '/^##RULES$/,/^##RULES_RC=/p' | sed '1d;$d')
    TABLE_NOW=$(printf '%s\n' "$out" | sed -n '/^##TABLE$/,/^##TABLE_RC=/p' | sed '1d;$d')
    ROUTEGET_NOW=$(printf '%s\n' "$out" | sed -n '/^##GET$/,/^##GET_RC=/p' | sed '1d;$d')
    return 0
}

body_at() { # pref, from RULES_NOW
    printf '%s\n' "$RULES_NOW" | awk -F'\t' -v p="$1:" '$1 == p { body = $2; sub(/[[:space:]]+$/, "", body); print body }'
}
count_at() { # pref, from RULES_NOW
    printf '%s\n' "$RULES_NOW" | awk -F'\t' -v p="$1:" '$1 == p {n++} END {print n+0}'
}

# ---- Stage 1: read-only target preflight -----------------------------------
stage1_preflight() {
    stage_enter stage1 "read-only target preflight"
    # shellcheck disable=SC2034 # consumed by the sourced identity helper
    SADR_SSH_OPTS=("${SSH_OPTS[@]}")
    # shellcheck disable=SC2034
    SADR_SSH_KEY="$SSH_KEY"
    # shellcheck disable=SC2034
    SADR_ID_STDERR="$SSHLOG"
    if ! sadr_identity_acquire "$ROUTER"; then
        fail target_preflight "identity acquisition failed (transport or malformed response)"
    fi
    if ! sadr_identity_validate "" "4.14.54-UBNT" "$FINGERPRINT" "$DEVICE_ID"; then
        fail target_preflight "identity validation/fingerprint mismatch"
    fi
    VERSION=$SADR_ID_VERSION
    KERNEL=$SADR_ID_KERNEL

    PREFIX_IF=$(rssh "ip -6 route get $DEST") || fail target_preflight "cannot determine the target egress interface"
    PREFIX_IF=$(printf '%s\n' "$PREFIX_IF" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ -n "$PREFIX_IF" ] || fail target_preflight "cannot determine the target egress interface for DEST"
    ROUTER_MAC=$(rssh "cat /sys/class/net/$PREFIX_IF/address") ||
        fail target_preflight "cannot read the target interface MAC"
    printf '%s' "$ROUTER_MAC" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' ||
        fail target_preflight "invalid target interface MAC"

    RULES_BEFORE=$(rssh "ip -6 rule show") || fail target_preflight "rule read failed"
    PROTECTED_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | grep -E '^(1041[0-4]):' || true)
    [ "$(printf '%s\n' "$PROTECTED_BEFORE" | grep -c .)" -eq 5 ] ||
        fail target_preflight "protected rules 10410-10414 are not in the expected state"
    LOOKUP_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | awk -F'\t' -v p="${LOOKUP_PREF}:" '$1 == p {n++} END {print n+0}')
    TERMINAL_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | awk -F'\t' -v p="${TERMINAL_PREF}:" '$1 == p {n++} END {print n+0}')
    [ "$LOOKUP_BEFORE" -eq 0 ] || fail target_preflight "lookup priority $LOOKUP_PREF already occupied"
    [ "$TERMINAL_BEFORE" -eq 0 ] || fail target_preflight "terminal priority $TERMINAL_PREF already occupied"
    if printf '%s\n' "$RULES_BEFORE" | grep -Fq "$SELECTOR"; then
        fail target_preflight "selector already present in the RPDB"
    fi
    local addr_routes
    addr_routes=$(rssh "ip -6 addr show; ip -6 route show table all") ||
        fail target_preflight "address/route read failed"
    if printf '%s\n' "$addr_routes" | grep -Fq "$SELECTOR"; then
        fail target_preflight "selector already present in addresses/routes"
    fi
    TABLE_BEFORE=$(rssh_err "ip -6 route show table $TABLE") || {
        case "$TABLE_BEFORE" in
            *"FIB table does not exist"*) TABLE_BEFORE="" ;;
            *) fail target_preflight "provider table read failed" ;;
        esac
    }
    if [ -n "$TABLE_BEFORE" ]; then
        fail target_preflight "provider table $TABLE is not empty before the experiment"
    fi
    if printf '%s\n' "$addr_routes" | grep -q 'proto 194'; then
        fail target_preflight "proto 194 routes already present on the target"
    fi
    T41913_BEFORE=$(table41913_count) || fail target_preflight "table 41913 read failed"
    BGP_BEFORE=$(bgp_counts) || fail target_preflight "BGP summary read failed"
    DEFAULTS_BEFORE=$(defaults_now) || fail target_preflight "default route read failed"

    local help
    help=$(rssh 'systemd-run --help') || fail target_preflight "systemd-run help read failed"
    printf '%s\n' "$help" | grep -q -- '--on-active' || fail target_preflight "systemd-run --on-active unsupported"
    printf '%s\n' "$help" | grep -q -- '--timer-property' || fail target_preflight "systemd-run --timer-property unsupported"
    rsudo 'systemd-run --version' >/dev/null 2>&1 || fail target_preflight "passwordless sudo/systemd-run unavailable"
    local timer_state
    timer_state=$(rssh 'systemctl show sadr-r2-cleanup.timer -p LoadState' 2>/dev/null || true)
    case "$timer_state" in *"LoadState=loaded"*) fail target_preflight "cleanup timer already exists" ;; esac
    local mem
    mem=$(rssh 'free -m') || fail target_preflight "memory read failed"
    MEM_AVAIL_BEFORE=$(printf '%s\n' "$mem" | awk '/^Mem:/ {print $7}')
    if [ -z "$MEM_AVAIL_BEFORE" ] || [ "$MEM_AVAIL_BEFORE" -lt "$MIN_MEM_MB" ]; then
        fail target_preflight "insufficient available memory"
    fi
    containment_check
    neighbour_refresh_all
    stage_done stage1 pass "version=$VERSION kernel=$KERNEL fingerprint=$FINGERPRINT egress_if=$PREFIX_IF protected=5 lookup=$LOOKUP_BEFORE terminal=$TERMINAL_BEFORE table$TABLE=0 table41913=$T41913_BEFORE containment=pass neighbours=refreshed"
}

# An IPv6 neighbour entry left by an earlier run stays STALE with a MAC that no
# longer exists; the first phase would then spend its whole window probing the
# dead MAC. E1's gateway NS proved that a solicitation sourced from the
# endpoint's own global address refreshes the target's entry immediately, so
# prime both paths with one ICMPv6 exchange and verify the result read-only.
neighbour_refresh() {
    local ns=$1 addr=$2 mac=$3 label=$4 entry
    ip netns exec "$ns" ping -6 -c 1 -W 2 -I "$addr" "$GW6" >/dev/null 2>"$CTRLERR" ||
        fail target_preflight "$label endpoint cannot exchange ND with the target from $addr"
    entry=$(rssh "ip -6 neigh show $addr dev $PREFIX_IF") ||
        fail target_preflight "$label neighbour read failed"
    printf '%s' "$entry" | grep -Fqi "lladdr $mac" ||
        fail target_preflight "$label neighbour entry was not refreshed to $mac: $entry"
}

neighbour_refresh_all() {
    neighbour_refresh "$NS_E2" "$DEST" "$E2_MAC" destination
    neighbour_refresh "$NS_E3" "$PROVIDER_VIA" "$E3_MAC" provider
}

containment_check() {
    local s_route c_route state
    s_route=$(rssh_err "ip -6 route get $DEST from $SELECTOR iif $PREFIX_IF") ||
        fail target_preflight "ingress-aware lookup failed for the matching flow: $s_route"
    if printf '%s' "$s_route" | grep -q ' via '; then
        fail target_preflight "matching flow is not on-link on the target: $s_route"
    fi
    printf '%s' "$s_route" | grep -q " dev $PREFIX_IF" ||
        fail target_preflight "matching flow does not egress $PREFIX_IF: $s_route"
    c_route=$(rssh_err "ip -6 route get $DEST from $CTRLSRC iif $PREFIX_IF") ||
        fail target_preflight "ingress-aware lookup failed for the control flow: $c_route"
    printf '%s' "$c_route" | grep -q " dev $PREFIX_IF" ||
        fail target_preflight "control flow does not egress $PREFIX_IF: $c_route"
    state=$(rssh "ip -6 addr show; ip -6 rule show; ip -6 route show table all") ||
        fail target_preflight "containment read failed"
    if printf '%s\n' "$state" | grep -Fq "$SELECTOR"; then
        fail target_preflight "selector appeared in production state"
    fi
}

# ---- probes ----------------------------------------------------------------
count_listener() { sadr_count_src "$LISTEN_LOG" "$1"; }
# A capture read is evidence, never a best-effort count. A missing, empty,
# unparseable or no-longer-running capture is a qualification failure: otherwise
# a failed read is indistinguishable from a genuine zero-packet observation
# (the acknowledged Phase VI-H defect).
CAPTURE_ERROR=""
pcap_read() { # capture-name -> prints the decoded capture; non-zero when untrusted
    local cap=$1 file="$OUT/$1.pcap" out rc=0 pid=""
    CAPTURE_ERROR=""
    if [ ! -f "$file" ]; then CAPTURE_ERROR="capture $cap is missing"; return 5; fi
    if [ ! -s "$file" ]; then CAPTURE_ERROR="capture $cap is empty"; return 5; fi
    out=$(tcpdump -nn -r "$file" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
        CAPTURE_ERROR="capture $cap is unparseable (rc=$rc): $(printf '%s' "$out" | tail -c 200)"
        return 5
    fi
    case "$cap" in
        e1) pid=${E1_PCAP:-} ;;
        e2) pid=${E2_PCAP:-} ;;
        e3) pid=${E3_PCAP:-} ;;
    esac
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        CAPTURE_ERROR="capture $cap process is no longer running"
        return 5
    fi
    printf '%s\n' "$out"
}
pcap_count() { # capture-name pattern
    local out n
    out=$(pcap_read "$1") || return 5
    n=$(printf '%s\n' "$out" | grep -c "$2" || true)
    printf '%s\n' "$n"
}
CAPTURE_COUNT=""
CAPTURE_OUT=""
# Both the decoded capture and the error are communicated through globals: a
# fail() — or a variable assignment — inside "$( ... )" only affects the
# subshell, so an evidence failure would otherwise be lost or arrive empty.
pcap_collect() { # capture-name: sets CAPTURE_OUT, or CAPTURE_ERROR and rc 5
    local file="$OUT/$1.pcap" out rc=0 pid=""
    CAPTURE_ERROR=""
    CAPTURE_OUT=""
    if [ ! -f "$file" ]; then CAPTURE_ERROR="capture $1 is missing"; return 5; fi
    if [ ! -s "$file" ]; then CAPTURE_ERROR="capture $1 is empty"; return 5; fi
    out=$(tcpdump -nn -r "$file" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
        CAPTURE_ERROR="capture $1 is unparseable (rc=$rc): $(printf '%s' "$out" | tail -c 200)"
        return 5
    fi
    case "$1" in
        e1) pid=${E1_PCAP:-} ;;
        e2) pid=${E2_PCAP:-} ;;
        e3) pid=${E3_PCAP:-} ;;
    esac
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        CAPTURE_ERROR="capture $1 process is no longer running"
        return 5
    fi
    CAPTURE_OUT=$out
}
require_capture_count() { # capture-name pattern: sets CAPTURE_COUNT or fails
    pcap_collect "$1" || fail dataplane_evidence "$CAPTURE_ERROR"
    CAPTURE_COUNT=$(printf '%s\n' "$CAPTURE_OUT" | grep -c "$2" || true)
}
phase() { # tag match_n control_n
    local e1_before e1_after expected
    [ -f "$LISTEN_LOG" ] || fail dataplane_evidence "phase $1: the listener log is missing"
    kill -0 "$LISTENER_PID" 2>/dev/null ||
        fail dataplane_evidence "phase $1: the listener process is no longer running"
    # The baseline is not evidence: a capture that has not flushed yet is
    # treated as zero so the delta only grows. The post-phase read is strict.
    e1_before=0
    if pcap_collect e1; then
        e1_before=$(printf '%s\n' "$CAPTURE_OUT" | grep -c '^[0-9]' || true)
    fi
    ( ip netns exec "$NS_E1" python3 "$OUT/send.py" "$SELECTOR" "$DEST" "$PORT" \
        "$2" "$INTERVAL" "m-$1" "$HOPLIMIT" ) &
    local mpid=$!
    ip netns exec "$NS_E1" python3 "$OUT/send.py" "$CTRLSRC" "$DEST" "$PORT" \
        "$3" "$INTERVAL" "c-$1" "$HOPLIMIT"
    wait "$mpid"
    sleep 1
    # Sender observation: the phase's datagrams must be visible at the source
    # capture. Without it, a zero at the destination could just mean nothing was
    # sent, which is not evidence of rejection.
    require_capture_count e1 '^[0-9]'
    e1_after=$CAPTURE_COUNT
    expected=$(( $2 + $3 ))
    [ $((e1_after - e1_before)) -ge "$expected" ] ||
        fail dataplane_evidence \
            "phase $1: the source capture saw $((e1_after - e1_before)) of $expected sent datagrams"
}

verify_ingress() { # label
    local e1_out
    e1_out=$(tcpdump -nn -e -v -r "$OUT/e1.pcap" 2>/dev/null) ||
        fail dataplane_baseline "$1: E1 capture unreadable"
    printf '%s\n' "$e1_out" | grep -Fq "$E1_MAC > $ROUTER_MAC" ||
        fail dataplane_baseline "$1: source frames do not target the router MAC"
    printf '%s\n' "$e1_out" | grep -q "hlim $HOPLIMIT" ||
        fail dataplane_baseline "$1: source hop limit is not $HOPLIMIT"
}

# The provider path must be observable as frames from the router to the
# synthetic next hop's MAC, and the main path as frames to DEST's own MAC.
verify_provider_path() { # label min-count
    local e3_out count
    e3_out=$(tcpdump -nn -e -v -r "$OUT/e3.pcap" 2>/dev/null) ||
        fail dataplane_provider "$1: E3 capture unreadable"
    printf '%s\n' "$e3_out" | grep -Fq "$ROUTER_MAC > $E3_MAC" ||
        fail dataplane_provider "$1: provider frames do not target the synthetic next-hop MAC"
    printf '%s\n' "$e3_out" | grep -q "hlim $((HOPLIMIT - 1))" ||
        fail dataplane_provider "$1: provider hop limit was not decremented"
    printf '%s\n' "$e3_out" | grep -Fq "$SELECTOR" ||
        fail dataplane_provider "$1: matching flow missing from the provider path"
    count=$(printf '%s\n' "$e3_out" | grep -Fc "$SELECTOR" || true)
    [ "$count" -ge "$2" ] ||
        fail dataplane_provider "$1: provider path delivered $count < $2"
}

verify_main_path() { # label min-count
    local e2_out count
    e2_out=$(tcpdump -nn -e -v -r "$OUT/e2.pcap" 2>/dev/null) ||
        fail dataplane_baseline "$1: E2 capture unreadable"
    printf '%s\n' "$e2_out" | grep -Fq "$ROUTER_MAC > $E2_MAC" ||
        fail dataplane_baseline "$1: main-path frames do not target the router MAC"
    count=$(printf '%s\n' "$e2_out" | grep -Fc "$SELECTOR" || true)
    [ "$count" -ge "$2" ] || fail dataplane_baseline "$1: main path delivered $count < $2"
}

# ---- Stage A: baseline through the existing configuration -------------------
stage_a() {
    stage_enter stage_a "A baseline through the existing main-table path"
    local l0 c0
    l0=$(count_listener "$SELECTOR")
    c0=$(count_listener "$CTRLSRC")
    phase a "$MATCH_N" "$CONTROL_N"
    A_MATCH=$(( $(count_listener "$SELECTOR") - l0 ))
    A_CONTROL=$(( $(count_listener "$CTRLSRC") - c0 ))
    say "A matching=$A_MATCH control=$A_CONTROL"
    [ "$A_MATCH" -eq "$MATCH_N" ] || fail dataplane_baseline "A matching flow not delivered ($A_MATCH/$MATCH_N)"
    [ "$A_CONTROL" -eq "$CONTROL_N" ] || fail dataplane_baseline "A control flow not delivered ($A_CONTROL/$CONTROL_N)"
    verify_ingress A
    verify_main_path A 1
    stage_done stage_a pass "matching=$A_MATCH/$MATCH_N control=$A_CONTROL/$CONTROL_N via the main table (E2)"
}


# ---- device mutation helpers ------------------------------------------------
deploy_runtime() {
    stage_enter deploy "device-local runtime deployment"
    RUNDIR="/run/sadr-r2-$(date -u +%s)-$$"
    rsudo "install -d -m 0700 -o root -g root '$RUNDIR'" ||
        fail device_mutation "cannot create the device runtime directory"
    transfer "$INSTALL_PATH" "$RUNDIR/r2-install.sh"
    transfer "$CLEANUP_PATH" "$RUNDIR/r2-cleanup.sh"
    transfer "$RECOVER_PATH" "$RUNDIR/r2-recover.sh"
    stage_done deploy pass "runtime directory $RUNDIR; install/cleanup hash-verified"
}

transfer() { # local remote
    local tmp="/tmp/.sadr-r2.$$.$RANDOM" remote_sha
    ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "$ROUTER" "cat > $tmp" <"$1" 2>>"$SSHLOG" ||
        fail device_mutation "transfer of $(basename "$1") failed"
    # Install, drop the staging copy and read the installed hash in ONE round
    # trip. The whole chain must run inside one privileged shell: rsudo()
    # prefixes only the first command with sudo, so a bare `install && rm &&
    # sha256sum` chain runs the hash read as the unprivileged user and fails on
    # the root-only 0700 runtime directory (the Phase VI-F deploy failure).
    remote_sha=$(rsudo_err "sh -c 'install -m 0755 -o root -g root \"$tmp\" \"$2\" && rm -f \"$tmp\" && sha256sum \"$2\"'") ||
        fail device_mutation "root install/hash of $(basename "$1") failed: $remote_sha"
    # rssh_err merges stderr into stdout; extract the hash line explicitly so a
    # benign warning cannot turn a successful install into a hash mismatch.
    remote_sha=$(printf '%s\n' "$remote_sha" | awk '/^[0-9a-f]{64}[[:space:]]/{print $1; exit}')
    [ "$remote_sha" = "$(sha256sum "$1" | awk '{print $1}')" ] ||
        fail device_mutation "transferred $(basename "$1") hash mismatch"
}

install_step() { # step
    local out
    out=$(rsudo_err "sh '$RUNDIR/r2-install.sh' '$1' '$SELECTOR' '$LOOKUP_PREF' '$TERMINAL_PREF' '$TABLE' '$DEST' '$PROVIDER_VIA' '$PREFIX_IF' '$CUTOFF_EPOCH' '$RUNDIR' '$CUTOFF_UPTIME'") ||
        fail device_mutation "device-local install of '$1' refused or failed: $out"
    TS_LAST_MUTATION_UTC=$(utc)
}

withdraw_step() { # family (unicast|guard)
    local out
    out=$(rsudo_err "sh '$RUNDIR/r2-cleanup.sh' --step '$1' '$SELECTOR' '$LOOKUP_PREF' '$TERMINAL_PREF' '$TABLE' '$DEST' '$PROVIDER_VIA' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR'") ||
        fail device_mutation "withdrawal of the owned $1 object failed: $out"
    TS_LAST_MUTATION_UTC=$(utc)
}

arm_timer() {
    local arm_out state now_mono left
    now_mono=$(device_mono) || now_mono=0
    [ "$now_mono" -gt 0 ] ||
        fail device_mutation "device monotonic clock unavailable; refusing to arm recovery"
    [ "$now_mono" -ge "$BOUNDARY_UPTIME" ] ||
        fail device_mutation "device monotonic clock moved backwards (reboot?); refusing to arm recovery"
    [ "$WATCHDOG_UPTIME" -gt 0 ] ||
        fail device_mutation "device watchdog start unavailable; refusing to arm recovery"
    [ "$DEADLINE_UPTIME" -gt 0 ] ||
        fail device_mutation "device absence deadline unavailable; refusing to arm recovery"
    # The offset is derived from the target monotonic clock and the dedicated
    # watchdog-start point, not from the controller wall clock or the absence
    # deadline. This leaves the whole bounded recovery budget before 210 s.
    left=$((WATCHDOG_UPTIME - now_mono - 2))
    [ "$left" -ge 60 ] || fail device_mutation "only ${left}s remain to the watchdog start; refusing to arm recovery"
    arm_out=$(rsudo_err "systemd-run --unit=sadr-r2-cleanup --on-active=$left --timer-property=AccuracySec=1s /bin/sh '$RUNDIR/r2-recover.sh' '$SELECTOR' '$LOOKUP_PREF' '$TERMINAL_PREF' '$TABLE' '$DEST' '$PROVIDER_VIA' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR' '$DEADLINE_EPOCH' 3 2 12 8 '$DEADLINE_UPTIME' '$BOUNDARY_UPTIME'") ||
        fail device_mutation "device timer could not be armed: $arm_out"
    TIMER_ARMED=1
    state=$(rssh "systemctl show sadr-r2-cleanup.timer -p ActiveState" 2>/dev/null | cut -d= -f2 || true)
    [ "$state" = "active" ] || fail device_mutation "device cleanup timer is not active ($state)"
    TS_WATCHDOG_ARMED_UTC=$(utc)
    TIMER_ACCURACY=$(rssh "systemctl show sadr-r2-cleanup.timer -p AccuracyUSec" 2>/dev/null | cut -d= -f2 || true)
    say "timer active accuracy=$TIMER_ACCURACY fires_in=${left}s watchdog=$WATCHDOG_UTC watchdog_mono=$WATCHDOG_UPTIME absence=$DEADLINE_UTC absence_mono=$DEADLINE_UPTIME armed=$TS_WATCHDOG_ARMED_UTC"
}

# ---- Stage B: provider-table selection --------------------------------------
stage_b() {
    stage_enter stage_b "B provider-table selection (terminal protection first)"
    # Terminal protection exists before any lookup can steer traffic.
    install_step terminal
    device_snapshot || fail device_mutation "state read failed after the terminal rule"
    [ "$(count_at "$TERMINAL_PREF")" -eq 1 ] || fail device_mutation "terminal rule not installed"
    [ "$(body_at "$TERMINAL_PREF")" = "from $SELECTOR unreachable" ] ||
        fail device_mutation "unexpected terminal rule body: $(body_at "$TERMINAL_PREF")"
    local guarded grc=0
    guarded=$(rssh_err "ip -6 route get $DEST from $SELECTOR iif $PREFIX_IF") || grc=$?
    case "$grc" in
        0|2) ;;
        *) fail device_mutation "terminal-guarded lookup read failed (rc=$grc): $guarded" ;;
    esac
    if printf '%s' "$guarded" | grep -q ' via '; then
        fail device_mutation "terminal-guarded lookup still resolves via a gateway: $guarded"
    fi
    printf '%s' "$guarded" | grep -qiE 'unreachable|No route' ||
        fail device_mutation "terminal-guarded lookup is not terminal: $guarded"

    # Provider table: guard first, then the one scoped unicast route.
    install_step guard
    install_step unicast
    # Activate the source-specific lookup before the source-specific route-get:
    # the terminal rule installed above would otherwise reject the probe.
    install_step lookup
    device_snapshot || fail device_mutation "state read failed after the provider routes and lookup"
    printf '%s\n' "$TABLE_NOW" | grep -q "proto 194" ||
        fail device_mutation "table $TABLE does not show proto 194 routes"
    printf '%s\n' "$ROUTEGET_NOW" | grep -q " via $PROVIDER_VIA" ||
        fail device_mutation "lookup does not resolve via the synthetic provider next hop: $ROUTEGET_NOW"
    printf '%s\n' "$ROUTEGET_NOW" | grep -q "table $TABLE" ||
        fail device_mutation "lookup does not name table $TABLE: $ROUTEGET_NOW"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "lookup rule not installed"
    [ "$(body_at "$LOOKUP_PREF")" = "from $SELECTOR lookup $TABLE" ] ||
        fail device_mutation "unexpected lookup rule body: $(body_at "$LOOKUP_PREF")"
    [ "$(count_at "$TERMINAL_PREF")" -eq 1 ] ||
        fail device_mutation "terminal rule not retained after the lookup activation"

    local l0 c0 e3_before e2_before
    l0=$(count_listener "$SELECTOR")
    c0=$(count_listener "$CTRLSRC")
    require_capture_count e3 "$SELECTOR"
    e3_before=$CAPTURE_COUNT
    require_capture_count e2 "$SELECTOR"
    e2_before=$CAPTURE_COUNT
    phase b "$MATCH_N" "$CONTROL_N"
    B_MATCH=$(( $(count_listener "$SELECTOR") - l0 ))
    B_CONTROL=$(( $(count_listener "$CTRLSRC") - c0 ))
    local e3_delta e2_delta
    require_capture_count e3 "$SELECTOR"
    e3_delta=$((CAPTURE_COUNT - e3_before))
    require_capture_count e2 "$SELECTOR"
    e2_delta=$((CAPTURE_COUNT - e2_before))
    say "B matching-delivered=$B_MATCH control=$B_CONTROL provider=$e3_delta at-dest=$e2_delta"

    # The provider path is proven by the next-hop MAC and the endpoint capture;
    # a route-get naming the table is corroboration, never the evidence alone.
    [ "$e3_delta" -ge "$MATCH_N" ] ||
        fail device_provider "matching traffic did not traverse the synthetic provider next hop ($e3_delta/$MATCH_N)"
    [ "$B_MATCH" -eq 0 ] ||
        fail device_provider "$B_MATCH matching packet(s) reached DEST instead of the provider next hop"
    [ "$e2_delta" -eq 0 ] ||
        fail device_provider "$e2_delta matching packet(s) appeared on the main-table path"
    [ "$B_CONTROL" -eq "$CONTROL_N" ] ||
        fail device_provider "control flow was disturbed by provider selection ($B_CONTROL/$CONTROL_N)"
    verify_ingress B
    verify_provider_path B "$MATCH_N"
    stage_done stage_b pass "matching via provider next hop $PROVIDER_VIA ($e3_delta/$MATCH_N); delivered at DEST=$B_MATCH; main path=$e2_delta; control=$B_CONTROL/$CONTROL_N"
}

# ---- Stage C: provider route withdrawal -------------------------------------
stage_c() {
    stage_enter stage_c "C provider route withdrawal (terminal and table guard retained)"
    withdraw_step unicast
    device_snapshot || fail device_mutation "state read failed after the unicast withdrawal"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "the lookup rule was lost"
    [ "$(count_at "$TERMINAL_PREF")" -eq 1 ] || fail device_mutation "the terminal rule was lost"
    printf '%s\n' "$TABLE_NOW" | grep -q '^unreachable default' ||
        fail device_mutation "the table guard was lost with the unicast route"
    printf '%s\n' "$TABLE_NOW" | grep -q "^$(printf '%s' "$DEST" | sed 's|/128||')" &&
        fail device_mutation "the owned unicast route is still installed"

    local l0 c0 e3_before e2_before
    l0=$(count_listener "$SELECTOR")
    c0=$(count_listener "$CTRLSRC")
    require_capture_count e3 "$SELECTOR"
    e3_before=$CAPTURE_COUNT
    require_capture_count e2 "$SELECTOR"
    e2_before=$CAPTURE_COUNT
    phase c "$MATCH_N" "$CONTROL_N"
    C_MATCH=$(( $(count_listener "$SELECTOR") - l0 ))
    C_CONTROL=$(( $(count_listener "$CTRLSRC") - c0 ))
    local e3_delta e2_delta
    require_capture_count e3 "$SELECTOR"
    e3_delta=$((CAPTURE_COUNT - e3_before))
    require_capture_count e2 "$SELECTOR"
    e2_delta=$((CAPTURE_COUNT - e2_before))
    say "C matching-delivered=$C_MATCH control=$C_CONTROL provider=$e3_delta at-dest=$e2_delta"
    [ "$C_MATCH" -eq 0 ] || fail device_mutation "matching traffic was delivered after the provider route withdrawal"
    [ "$e2_delta" -eq 0 ] || fail device_mutation "matching traffic fell through to the main-table path ($e2_delta)"
    [ "$e3_delta" -eq 0 ] || fail device_mutation "matching traffic still reached the withdrawn provider path ($e3_delta)"
    [ "$C_CONTROL" -eq "$CONTROL_N" ] || fail device_mutation "the control flow was disturbed by the withdrawal"
    stage_done stage_c pass "matching rejected at the table guard (0 delivered, 0 on main); control=$C_CONTROL/$CONTROL_N"
}

# ---- Stage D: independent terminal RPDB protection --------------------------
stage_d() {
    stage_enter stage_d "D independent terminal RPDB protection (table guard removed)"
    withdraw_step guard
    device_snapshot || fail device_mutation "state read failed after the table-guard withdrawal"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "the lookup rule was lost"
    [ "$(count_at "$TERMINAL_PREF")" -eq 1 ] || fail device_mutation "the terminal rule was lost"
    if printf '%s\n' "$TABLE_NOW" | grep -qv '^$'; then
        fail device_mutation "table $TABLE is not empty: $TABLE_NOW"
    fi

    local l0 c0 e2_before
    l0=$(count_listener "$SELECTOR")
    c0=$(count_listener "$CTRLSRC")
    require_capture_count e2 "$SELECTOR"
    e2_before=$CAPTURE_COUNT
    phase d "$MATCH_N" "$CONTROL_N"
    D_MATCH=$(( $(count_listener "$SELECTOR") - l0 ))
    D_CONTROL=$(( $(count_listener "$CTRLSRC") - c0 ))
    local e2_delta
    require_capture_count e2 "$SELECTOR"
    e2_delta=$((CAPTURE_COUNT - e2_before))
    say "D matching-delivered=$D_MATCH control=$D_CONTROL at-dest=$e2_delta"
    [ "$D_MATCH" -eq 0 ] || fail device_mutation "matching traffic was delivered with an empty provider table"
    [ "$e2_delta" -eq 0 ] ||
        fail device_mutation "an empty provider-table lookup fell through to main instead of the terminal guard ($e2_delta)"
    [ "$D_CONTROL" -eq "$CONTROL_N" ] || fail device_mutation "the control flow was disturbed"
    local rejection rrc=0
    rejection=$(rssh_err "ip -6 route get $DEST from $SELECTOR iif $PREFIX_IF") || rrc=$?
    case "$rrc" in
        0|2) ;;
        *) fail device_mutation "terminal rejection read failed (rc=$rrc): $rejection" ;;
    esac
    printf '%s' "$rejection" | grep -qiE 'unreachable|No route' ||
        fail device_mutation "the lookup is not terminal with an empty provider table: $rejection"
    stage_done stage_d pass "empty table $TABLE falls through to the terminal RPDB rule: 0 delivered, 0 on main; control=$D_CONTROL/$CONTROL_N"
}

# ---- Stage E: provider restoration ------------------------------------------
stage_e() {
    stage_enter stage_e "E provider restoration"
    install_step guard
    install_step unicast
    device_snapshot || fail device_mutation "state read failed after the restoration"
    printf '%s\n' "$ROUTEGET_NOW" | grep -q " via $PROVIDER_VIA" ||
        fail device_mutation "the restored lookup does not resolve via the provider next hop: $ROUTEGET_NOW"

    local l0 c0 e3_before
    l0=$(count_listener "$SELECTOR")
    c0=$(count_listener "$CTRLSRC")
    require_capture_count e3 "$SELECTOR"
    e3_before=$CAPTURE_COUNT
    phase e "$MATCH_N" "$CONTROL_N"
    E_MATCH=$(( $(count_listener "$SELECTOR") - l0 ))
    E_CONTROL=$(( $(count_listener "$CTRLSRC") - c0 ))
    local e3_delta
    require_capture_count e3 "$SELECTOR"
    e3_delta=$((CAPTURE_COUNT - e3_before))
    say "E provider=$e3_delta delivered-at-dest=$E_MATCH control=$E_CONTROL"
    [ "$e3_delta" -ge "$MATCH_N" ] ||
        fail device_mutation "restored forwarding did not use the provider next hop ($e3_delta/$MATCH_N)"
    [ "$E_MATCH" -eq 0 ] || fail device_mutation "restored traffic reached DEST directly instead of the provider next hop"
    [ "$E_CONTROL" -eq "$CONTROL_N" ] || fail device_mutation "the control flow was disturbed by the restoration"
    verify_provider_path E "$MATCH_N"
    stage_done stage_e pass "forwarding restored through $PROVIDER_VIA ($e3_delta/$MATCH_N); control=$E_CONTROL/$CONTROL_N"
}

# ---- Stage F: full restoration ----------------------------------------------
stage_f() {
    stage_enter stage_f "F full restoration (terminal protection retained to the last)"
    # Test-only seam: move the device deadline into the past *after* the last
    # mutation so the late-recovery verdict is exercised deterministically.
    # Never set in a real execution; only the off-device harness sets it.
    if [ -n "${SADR_TEST_DEADLINE_SKEW:-}" ]; then
        DEADLINE_EPOCH=$((DEADLINE_EPOCH - SADR_TEST_DEADLINE_SKEW))
        if [ "$DEADLINE_UPTIME" -gt 0 ]; then
            DEADLINE_UPTIME=$((DEADLINE_UPTIME - SADR_TEST_DEADLINE_SKEW))
        fi
        say "TEST SEAM: device deadline skewed into the past by ${SADR_TEST_DEADLINE_SKEW}s"
    fi

    # The ordered cleanup and the positive absence verification are one path.
    # The independent owned verification still runs with the watchdog and
    # runtime present; the disarm happens only after both pass.
    recovery_cleanup_and_verify ||
        fail cleanup "RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
    RULE_ABSENT=1
    RULE_DELETED=1
    RULE_CLEANUP_DETAIL="owned objects verified absent (device-local + independent owned verification)"
    rsudo "cat '$RUNDIR/cleanup.log'" >"$OUT/device-cleanup.log" 2>/dev/null || true
    capture_attempts_log

    local l0 c0 e2_before
    l0=$(count_listener "$SELECTOR")
    c0=$(count_listener "$CTRLSRC")
    require_capture_count e2 "$SELECTOR"
    e2_before=$CAPTURE_COUNT
    phase f "$MATCH_N" "$CONTROL_N"
    F_MATCH=$(( $(count_listener "$SELECTOR") - l0 ))
    F_CONTROL=$(( $(count_listener "$CTRLSRC") - c0 ))
    local e2_delta
    require_capture_count e2 "$SELECTOR"
    e2_delta=$((CAPTURE_COUNT - e2_before))
    say "F matching=$F_MATCH control=$F_CONTROL at-dest=$e2_delta"
    [ "$F_MATCH" -eq "$MATCH_N" ] ||
        fail cleanup "original forwarding was not restored ($F_MATCH/$MATCH_N)"
    [ "$F_CONTROL" -eq "$CONTROL_N" ] || fail cleanup "the control flow was not restored"
    [ "$e2_delta" -ge "$MATCH_N" ] || fail cleanup "restored traffic did not return to the main path"
    verify_main_path F "$MATCH_N"
    recovery_disarm ||
        fail cleanup "RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
    recovery_independent_verify post ||
        fail cleanup "RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
    RECOVERY_STATE=verified_final
    TS_FINAL_VERIFIED_UTC=$(utc)
    stage_done stage_f pass "lookup, table routes and terminal rule removed in order; matching=$F_MATCH/$MATCH_N via the main path; control=$F_CONTROL/$CONTROL_N; recovery=verified_final"
}

# ---- teardown and local cleanup --------------------------------------------
capture_attempts_log() {
    local tmp="$OUT/device-recovery-attempts.log.tmp"
    [ -n "$RUNDIR" ] || return 0
    rsudo "test -f '$RUNDIR/recovery-attempts.log'" >/dev/null 2>&1 || return 0
    rsudo "cat '$RUNDIR/recovery-attempts.log'" >"$tmp" 2>/dev/null || true
    # Never replace a captured log with an empty read: the runtime directory may
    # already be gone, and a 0-byte file destroys the per-attempt evidence.
    if [ -s "$tmp" ]; then mv "$tmp" "$OUT/device-recovery-attempts.log"; fi
    rm -f "$tmp"
    return 0
}

cleanup_local() {
    [ "$LOCAL_CLEANED" -eq 1 ] && return 0
    local had_e=0 rc=0 ns pid
    case $- in *e*) had_e=1 ;; esac
    set +e
    for pid in "$LISTENER_PID" "$E1_PCAP" "$E2_PCAP" "$E3_PCAP"; do
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
    done
    wait 2>/dev/null
    # Kernel drop counters are recorded with the evidence where the capture
    # tool reports them (tcpdump prints its statistics when it exits).
    CAPTURE_STATS=$(grep -hE 'packets (captured|received by filter|dropped by kernel)' "$SUBLOG" 2>/dev/null |
        tr '\n' ';' || true)
    for ns in "$NS_E1" "$NS_E2" "$NS_E3"; do
        [ -n "$ns" ] || continue
        ip netns del "$ns" 2>"$CTRLERR"
        if ip netns list 2>/dev/null | awk '{print $1}' | grep -qx "$ns"; then
            rc=1
        fi
    done
    for pid in "$LISTENER_PID" "$E1_PCAP" "$E2_PCAP" "$E3_PCAP"; do
        [ -n "$pid" ] || continue
        if kill -0 "$pid" 2>/dev/null; then
            rc=1
        fi
    done
    if [ -z "$NS_E1" ] && [ -z "$NS_E2" ] && [ -z "$NS_E3" ]; then
        LOCAL_CLEANUP_STATUS=pass
        LOCAL_CLEANUP_DETAIL="no controller resources were created"
    elif [ "$rc" -eq 0 ]; then
        LOCAL_CLEANUP_STATUS=pass
        LOCAL_CLEANUP_DETAIL="namespaces $NS_E1/$NS_E2/$NS_E3 absent; capture/listener processes stopped"
    else
        LOCAL_CLEANUP_STATUS=fail
        LOCAL_CLEANUP_DETAIL="residual controller namespace or process"
    fi
    [ "$rc" -eq 0 ] && LOCAL_CLEANED=1
    [ "$had_e" -eq 1 ] && set -e
    return "$rc"
}

# Script-independent, validated removal of the exact runtime directory. Used
# when the deployed cleanup script is missing or fails; never follows symlinks
# and never recurses.
safe_runtime_dir_remove() {
    local meta rc=0
    valid_rundir "$RUNDIR" || return 2
    meta=$(rsudo "stat -c '%u %a' '$RUNDIR'" 2>/dev/null) || return 3
    [ "$meta" = "0 700" ] || return 3
    rsudo "find '$RUNDIR' -mindepth 1 -maxdepth 1 -type f -exec rm -f {} +" >/dev/null 2>&1 || rc=4
    rsudo "find '$RUNDIR' -mindepth 1 -maxdepth 1 -type l -exec rm -f {} +" >/dev/null 2>&1 || rc=4
    if [ -n "$(rsudo "find '$RUNDIR' -mindepth 1 -maxdepth 1 -print -quit" 2>/dev/null)" ]; then
        rc=4
    fi
    if [ "$rc" -eq 0 ]; then
        rsudo "rmdir '$RUNDIR'" >/dev/null 2>&1 || rc=4
    fi
    if [ "$rc" -eq 0 ] && rsudo "test -e '$RUNDIR'" >/dev/null 2>&1; then
        rc=4
    fi
    return "$rc"
}

recovery_device_verify() {
    local out vrc=0
    if [ -z "$RUNDIR" ] || ! rsudo "test -f '$RUNDIR/r2-cleanup.sh'" >/dev/null 2>&1; then
        RECOVERY_FAILURE="DEVICE_VERIFIER_UNAVAILABLE"
        RECOVERY_DETAIL="the deployed cleanup/verifier script is not available"
        return 5
    fi
    out=$(rsudo_err "sh '$RUNDIR/r2-cleanup.sh' --verify '$SELECTOR' '$LOOKUP_PREF' '$TERMINAL_PREF' '$TABLE' '$DEST' '$PROVIDER_VIA' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR'" 2>&1) || vrc=$?
    vrc=${vrc:-0}
    if [ "$vrc" -eq 0 ]; then
        RECOVERY_DETAIL="device-local positive verification passed"
        return 0
    fi
    RECOVERY_DETAIL="device-local positive verification rc=$vrc: $out"
    case "$vrc" in
        1) RECOVERY_FAILURE="OWNED_OBJECT_PRESENT" ;;
        3) RECOVERY_FAILURE="FOREIGN_OR_PROTECTED_OBJECT" ;;
        *) RECOVERY_FAILURE="UNTRUSTWORTHY_ABSENCE" ;;
    esac
    return "$vrc"
}

recovery_independent_verify() { # owned|post
    local mode=${1:-post} vrc=0 verifier manifest want got
    verifier="$ROOT/qualification/adapters/r2-verify-clean.sh"
    manifest="$ROOT/docs/r1-execution-manifest.json"
    if [ ! -f "$verifier" ]; then
        RECOVERY_FAILURE="INDEPENDENT_VERIFIER_MISSING"
        RECOVERY_DETAIL="$verifier not found"
        return 5
    fi
    want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["files"]["qualification/adapters/r2-verify-clean.sh"])' "$manifest" 2>/dev/null) || {
        RECOVERY_FAILURE="MANIFEST_UNREADABLE"; RECOVERY_DETAIL="cannot read the verifier binding from $manifest"; return 5; }
    got=$(sha256sum "$verifier" | awk '{print $1}')
    if [ "$want" != "$got" ]; then
        RECOVERY_FAILURE="INDEPENDENT_VERIFIER_HASH_MISMATCH"
        RECOVERY_DETAIL="manifest=$want actual=$got"
        return 5
    fi
    SADR_QUAL_ROUTER="$ROUTER" SADR_QUAL_SSH_KEY="$SSH_KEY" \
        SADR_QUAL_KNOWN_HOSTS="${SADR_QUAL_KNOWN_HOSTS:-}" \
        bash "$verifier" "--$mode" "$SELECTOR" "$LOOKUP_PREF" "$TERMINAL_PREF" "$TABLE" "$DEST" \
        >"$OUT/recovery-verify-$mode.log" 2>&1 || vrc=$?
    vrc=${vrc:-0}
    if [ "$vrc" -eq 0 ]; then
        RECOVERY_DETAIL="independent $mode verification passed"
        return 0
    fi
    RECOVERY_DETAIL="independent $mode verification rc=$vrc: $(tail -c 600 "$OUT/recovery-verify-$mode.log" 2>/dev/null)"
    RECOVERY_FAILURE="INDEPENDENT_VERIFICATION_FAILED"
    return "$vrc"
}

recovery_cleanup_and_verify() {
    case "$RECOVERY_STATE" in
        verified|disarmed|verified_final) return 0 ;;
    esac
    [ -n "$TS_RECOVERY_STARTED_UTC" ] || TS_RECOVERY_STARTED_UTC=$(utc)
    RECOVERY_STATE=recovering
    local out crc=0 vrc=0 irc=0
    if [ -n "$RUNDIR" ] && rsudo "test -f '$RUNDIR/r2-recover.sh'" >/dev/null 2>&1; then
        out=$(rsudo_err "sh '$RUNDIR/r2-recover.sh' '$SELECTOR' '$LOOKUP_PREF' '$TERMINAL_PREF' '$TABLE' '$DEST' '$PROVIDER_VIA' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR' '$DEADLINE_EPOCH' 3 2 12 8 '$DEADLINE_UPTIME' '$BOUNDARY_UPTIME'" 2>&1) || crc=$?
        say "recovery attempts rc=$crc $out"
        # Capture the per-attempt evidence here: the log is complete and the
        # runtime directory is still present (disarm removes it later).
        capture_attempts_log
        case "$crc" in
            0) ;;
            3) RECOVERY_FAILURE="FOREIGN_OR_PROTECTED_OBJECT" ;;
            6) RECOVERY_FAILURE="RETRIES_EXHAUSTED" ;;
            5) RECOVERY_FAILURE="DEVICE_VERIFIER_UNAVAILABLE" ;;
            *) RECOVERY_FAILURE="RECOVERY_ATTEMPTS_FAILED" ;;
        esac
    fi
    local d_device="" f_device="" d_indep="" f_indep=""
    recovery_device_verify || vrc=$?
    d_device=$RECOVERY_DETAIL; f_device=$RECOVERY_FAILURE
    recovery_independent_verify owned || irc=$?
    d_indep=$RECOVERY_DETAIL; f_indep=$RECOVERY_FAILURE
    # Both verifiers must pass. A single passing verifier would let a failed or
    # unavailable independent check disarm the watchdog and destroy the runtime
    # directory (the I-4 shape), so any failure keeps recovery armed.
    if [ "$vrc" -ne 0 ] || [ "$irc" -ne 0 ]; then
        RECOVERY_STATE=failed
        if [ "$vrc" -ne 0 ]; then
            RECOVERY_FAILURE=${f_device:-UNTRUSTWORTHY_ABSENCE}
            RECOVERY_DETAIL="device-local rc=$vrc: $d_device"
        else
            RECOVERY_FAILURE=${f_indep:-INDEPENDENT_VERIFICATION_FAILED}
            RECOVERY_DETAIL="independent rc=$irc: $d_indep"
        fi
        return 1
    fi
    RECOVERY_STATE=verified
    RECOVERY_FAILURE=""
    RECOVERY_DETAIL="positive absence verified (device-local rc=$vrc, independent rc=$irc)"
    TS_ABSENCE_VERIFIED_UTC=$(utc)
    # Deadline expiry is a qualification failure even when safe recovery later
    # succeeds; the recovery itself continues so no owned state is abandoned.
    if [ "$BOUNDARY" -eq 1 ]; then
        local late_by now_mono late_source
        late_by=0
        late_source=utc
        now_mono=$(device_mono) || now_mono=0
        if [ "$DEADLINE_UPTIME" -gt 0 ] && [ "$now_mono" -gt 0 ]; then
            if [ "$now_mono" -lt "$BOUNDARY_UPTIME" ]; then
                # A reboot resets /proc/uptime; the monotonic deadline cannot be
                # compared across it. Record a breach and fall back to UTC so a
                # reset cannot turn a late recovery into an on-time one.
                late_by=$(( $(date -u +%s) - DEADLINE_EPOCH ))
                [ "$late_by" -gt 0 ] || late_by=1
                late_source=utc-after-monotonic-reset
            else
                late_by=$((now_mono - DEADLINE_UPTIME))
                late_source=monotonic
            fi
        elif [ "$DEADLINE_EPOCH" -gt 0 ]; then
            late_by=$(( $(date -u +%s) - DEADLINE_EPOCH ))
            [ "$DEADLINE_UPTIME" -gt 0 ] &&
                say "WARNING: device monotonic clock unavailable at the verdict; using UTC"
        fi
        if [ "$late_by" -gt 0 ]; then
            DEADLINE_BREACH_SECONDS=$late_by
            # Never mask an earlier failure with the breach classification.
            if [ "$RESULT_STATUS" != "fail" ]; then
                RESULT_STATUS=fail
                RESULT_CLASS=deadline_breach
                RESULT_MESSAGE="recovery verified absence ${late_by}s after the device deadline ($late_source); qualification failure"
                EXPERIMENT_STATUS=fail
                say "DEADLINE: $RESULT_MESSAGE"
            else
                say "DEADLINE: recovery verified absence ${late_by}s after the device deadline ($late_source; earlier failure retained)"
            fi
        fi
    fi
    return 0
}

recovery_disarm() {
    case "$RECOVERY_STATE" in
        verified|disarmed) ;;
        *) RECOVERY_FAILURE="DISARM_WITHOUT_VERIFICATION"
           RECOVERY_DETAIL="refusing to disarm before positive absence verification"; return 5 ;;
    esac
    local out rc=0 state state_rc trc
    if [ "$TIMER_ARMED" -eq 1 ] && [ -z "$TS_WATCHDOG_TEARDOWN_UTC" ]; then
        out=$(rsudo_err "systemctl stop sadr-r2-cleanup.timer" 2>&1) || rc=$?
        state_rc=0
        state=$(rssh_err "systemctl show sadr-r2-cleanup.timer -p ActiveState" 2>&1) || state_rc=$?
        if [ "$state_rc" -ne 0 ]; then
            RECOVERY_FAILURE="WATCHDOG_UNVERIFIABLE"
            RECOVERY_DETAIL="timer state read failed: $state"
            return 5
        fi
        case "$state" in
            *ActiveState=active*)
                RECOVERY_FAILURE="WATCHDOG_STILL_ACTIVE"
                RECOVERY_DETAIL="timer stop rc=$rc; $state"
                return 5 ;;
        esac
        TS_WATCHDOG_TEARDOWN_UTC=$(utc)
        say "watchdog stopped (stop rc=$rc, state=$state) at $TS_WATCHDOG_TEARDOWN_UTC"
    fi
    if [ -n "$RUNDIR" ] && [ -z "$TS_RUNTIME_REMOVED_UTC" ]; then
        rc=0
        rsudo_err "sh '$RUNDIR/r2-cleanup.sh' --runtime-dir '$RUNDIR'" >/dev/null 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then safe_runtime_dir_remove || rc=$?; fi
        trc=0
        rsudo_err "test -e '$RUNDIR'" >/dev/null 2>&1 || trc=$?
        case "$trc" in
            0) RECOVERY_FAILURE="RUNTIME_DIR_PRESENT"; RECOVERY_DETAIL="runtime directory $RUNDIR still present"; return 5 ;;
            1) TS_RUNTIME_REMOVED_UTC=$(utc) ;;
            *) RECOVERY_FAILURE="RUNTIME_DIR_UNVERIFIABLE"; RECOVERY_DETAIL="runtime-directory absence read failed"; return 5 ;;
        esac
    fi
    RECOVERY_STATE=disarmed
    return 0
}

recovery_run() {
    case "$RECOVERY_STATE" in
        verified_final) return 0 ;;
        failed) return 1 ;;
    esac
    recovery_cleanup_and_verify || return 1
    recovery_disarm || return 1
    recovery_independent_verify post || { RECOVERY_STATE=failed; return 1; }
    RECOVERY_STATE=verified_final
    TS_FINAL_VERIFIED_UTC=$(utc)
    return 0
}

teardown_device() {
    [ "$DEVICE_CLEANED" -eq 1 ] && return 0
    if ! valid_rundir "$RUNDIR"; then
        DEVICE_CLEANUP_STATUS=fail
        DEVICE_CLEANUP_DETAIL="unexpected runtime-directory identity: $RUNDIR"
        RUNDIR_CLEANUP_STATUS=fail
        RUNDIR_CLEANUP_DETAIL="refused unexpected path"
        return 1
    fi
    stage_enter device_teardown "positive recovery verification, then watchdog and runtime teardown"
    local rrc=0
    # Capture the per-attempt evidence before recovery_run may remove the
    # runtime directory, and never truncate it with an empty read.
    capture_attempts_log
    recovery_run || rrc=$?
    # The teardown path writes the attempt log during recovery: capture again
    # afterwards, never truncating an existing copy with an empty read.
    capture_attempts_log
    if [ "$rrc" -eq 0 ]; then
        DEVICE_CLEANUP_STATUS=pass
        DEVICE_CLEANED=1
        RULE_ABSENT=1
        RULE_DELETED=1
        RULE_CLEANUP_DETAIL="owned objects verified absent (device-local + independent)"
        DEVICE_CLEANUP_DETAIL="recovery=verified_final; rules=absent; timer and runtime torn down"
    else
        DEVICE_CLEANUP_STATUS=fail
        DEVICE_CLEANUP_DETAIL="RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
        RULE_CLEANUP_DETAIL="recovery not verified; owned state may remain"
    fi
    if [ -n "$TS_WATCHDOG_TEARDOWN_UTC" ]; then
        TIMER_TEARDOWN_STATUS=pass
        TIMER_TEARDOWN_DETAIL="watchdog stopped and verified inactive at $TS_WATCHDOG_TEARDOWN_UTC"
    elif [ "$TIMER_ARMED" -eq 1 ]; then
        TIMER_TEARDOWN_STATUS=fail
        TIMER_TEARDOWN_DETAIL="watchdog retained: recovery is not verified"
    else
        TIMER_TEARDOWN_STATUS=not_needed
        TIMER_TEARDOWN_DETAIL="no timer was armed"
    fi
    if [ -n "$TS_RUNTIME_REMOVED_UTC" ]; then
        RUNDIR_CLEANUP_STATUS=pass
        RUNDIR_CLEANUP_DETAIL="runtime directory absent at $TS_RUNTIME_REMOVED_UTC"
    else
        RUNDIR_CLEANUP_STATUS=fail
        RUNDIR_CLEANUP_DETAIL="runtime directory retained: recovery is the executable path"
    fi
    stage_done device_teardown "$DEVICE_CLEANUP_STATUS" "$DEVICE_CLEANUP_DETAIL"
    return "$rrc"
}

verify_invariants() { # label class
    local label=$1 class=$2 rules_after protected_after t41913_after bgp_after defaults_after mem_after mem_avail_after
    sleep 1
    rules_after=$(rssh "ip -6 rule show") || fail "$class" "$label: rule read failed during invariants"
    protected_after=$(printf '%s\n' "$rules_after" | grep -E '^(1041[0-4]):' || true)
    [ "$protected_after" = "$PROTECTED_BEFORE" ] || fail "$class" "$label: protected rules changed"
    t41913_after=$(table41913_count) || fail "$class" "$label: table 41913 read failed"
    [ "$t41913_after" -eq "$T41913_BEFORE" ] || fail "$class" "$label: table 41913 route count changed"
    bgp_after=$(bgp_counts) || fail "$class" "$label: BGP summary read failed"
    [ "$BGP_BEFORE" = "$bgp_after" ] || fail "$class" "$label: BGP neighbor state changed ($BGP_BEFORE -> $bgp_after)"
    defaults_after=$(defaults_now) || fail "$class" "$label: default route read failed"
    [ "$DEFAULTS_BEFORE" = "$defaults_after" ] || fail "$class" "$label: default routes changed"
    mem_after=$(rssh 'free -m') || fail "$class" "$label: memory read failed"
    mem_avail_after=$(printf '%s\n' "$mem_after" | awk '/^Mem:/ {print $7}')
    if [ -z "$mem_avail_after" ] || [ "$mem_avail_after" -lt "$MIN_MEM_MB" ]; then
        fail "$class" "$label: memory below the floor after the run"
    fi
    say "invariants $label: memory available before=$MEM_AVAIL_BEFORE after=$mem_avail_after"
    local proto194 all_routes
    all_routes=$(rssh "ip -6 route show table all") ||
        fail "$class" "$label: full route table read failed during invariants"
    proto194=$(printf '%s\n' "$all_routes" | grep -c 'proto 194' || true)
    [ "$proto194" -eq 0 ] || fail "$class" "$label: $proto194 owned proto 194 route(s) remain"
    if printf '%s\n' "$rules_after" | grep -Fq "$SELECTOR"; then
        fail "$class" "$label: a rule for the synthetic source remains"
    fi
}

# ---- result -----------------------------------------------------------------
write_result() {
    local -a envs=()
    add_env() { envs+=("$1=$2"); }
    add_env RESULT_MODE "$MODE"
    add_env RESULT_STATUS "$RESULT_STATUS"
    add_env RESULT_STARTED_UTC "$STARTED_UTC"
    add_env RESULT_FINISHED_UTC "$(utc)"
    add_env RESULT_CLASS "$RESULT_CLASS"
    add_env RESULT_MESSAGE "$RESULT_MESSAGE"
    add_env RESULT_FAILURE_STAGE "$FAILURE_STAGE"
    add_env RESULT_CURRENT_STAGE "$CURRENT_STAGE"
    add_env RESULT_FAILING_COMMAND "$FAILING_COMMAND"
    add_env RESULT_FAILING_STATUS "${FAILING_STATUS:-1}"
    add_env RESULT_FAILING_SOURCE "$FAILING_SOURCE"
    add_env RESULT_EXPERIMENT_STATUS "$EXPERIMENT_STATUS"
    add_env RESULT_ORCH_STATUS "$ORCH_STATUS"
    add_env RESULT_ORCH_EXIT "$ORCH_EXIT"
    add_env RESULT_ORCH_SIGNAL "$ORCH_SIGNAL"
    add_env RESULT_BOUNDARY "$BOUNDARY"
    add_env RESULT_BOUNDARY_UTC "$BOUNDARY_UTC"
    add_env RESULT_LOCAL_CLEANUP_STATUS "$LOCAL_CLEANUP_STATUS"
    add_env RESULT_LOCAL_CLEANUP_DETAIL "$LOCAL_CLEANUP_DETAIL"
    add_env RESULT_DEVICE_CLEANUP_STATUS "$DEVICE_CLEANUP_STATUS"
    add_env RESULT_DEVICE_CLEANUP_DETAIL "$DEVICE_CLEANUP_DETAIL"
    add_env RESULT_RULE_DELETED "$RULE_DELETED"
    add_env RESULT_RULE_ABSENT "$RULE_ABSENT"
    add_env RESULT_RULE_CLEANUP_DETAIL "$RULE_CLEANUP_DETAIL"
    add_env RESULT_TIMER_TEARDOWN_STATUS "$TIMER_TEARDOWN_STATUS"
    add_env RESULT_TIMER_TEARDOWN_DETAIL "$TIMER_TEARDOWN_DETAIL"
    add_env RESULT_RUNDIR_CLEANUP_STATUS "$RUNDIR_CLEANUP_STATUS"
    add_env RESULT_RUNDIR_CLEANUP_DETAIL "$RUNDIR_CLEANUP_DETAIL"
    add_env RESULT_RECOVERY_STATE "$RECOVERY_STATE"
    add_env RESULT_RECOVERY_FAILURE "$RECOVERY_FAILURE"
    add_env RESULT_RECOVERY_DETAIL "$RECOVERY_DETAIL"
    add_env RESULT_DEADLINE_BREACH "$DEADLINE_BREACH_SECONDS"
    add_env RESULT_CAPTURE_STATS "${CAPTURE_STATS:-}"
    add_env RESULT_TS_BOUNDARY "$BOUNDARY_UTC"
    add_env RESULT_TS_WATCHDOG_ARMED "$TS_WATCHDOG_ARMED_UTC"
    add_env RESULT_TS_LAST_MUTATION "$TS_LAST_MUTATION_UTC"
    add_env RESULT_TS_RECOVERY_STARTED "$TS_RECOVERY_STARTED_UTC"
    add_env RESULT_TS_ABSENCE_VERIFIED "$TS_ABSENCE_VERIFIED_UTC"
    add_env RESULT_TS_WATCHDOG_TEARDOWN "$TS_WATCHDOG_TEARDOWN_UTC"
    add_env RESULT_TS_RUNTIME_REMOVED "$TS_RUNTIME_REMOVED_UTC"
    add_env RESULT_TS_FINAL_VERIFICATION "$TS_FINAL_VERIFIED_UTC"
    add_env RESULT_SELECTOR "$SELECTOR"
    add_env RESULT_LOOKUP_PREF "$LOOKUP_PREF"
    add_env RESULT_TERMINAL_PREF "$TERMINAL_PREF"
    add_env RESULT_TABLE "$TABLE"
    add_env RESULT_DESTINATION "$DEST"
    add_env RESULT_PROVIDER_VIA "$PROVIDER_VIA"
    add_env RESULT_CONTROL "$CTRLSRC"
    add_env RESULT_PREFIX "$PREFIX"
    add_env RESULT_GATEWAY "$GW6"
    add_env RESULT_INTERFACE "$IF"
    add_env RESULT_PREFIX_IF "$PREFIX_IF"
    add_env RESULT_ROUTER_MAC "$ROUTER_MAC"
    add_env RESULT_E1_MAC "$E1_MAC"
    add_env RESULT_E2_MAC "$E2_MAC"
    add_env RESULT_E3_MAC "$E3_MAC"
    add_env RESULT_HOPLIMIT "$HOPLIMIT"
    add_env RESULT_DEADLINE "$DEADLINE"
    add_env RESULT_TIMER_ACCURACY "$TIMER_ACCURACY"
    add_env RESULT_A_MATCH "$A_MATCH"
    add_env RESULT_A_CONTROL "$A_CONTROL"
    add_env RESULT_B_MATCH "$B_MATCH"
    add_env RESULT_B_CONTROL "$B_CONTROL"
    add_env RESULT_C_MATCH "$C_MATCH"
    add_env RESULT_C_CONTROL "$C_CONTROL"
    add_env RESULT_D_MATCH "$D_MATCH"
    add_env RESULT_D_CONTROL "$D_CONTROL"
    add_env RESULT_E_MATCH "$E_MATCH"
    add_env RESULT_E_CONTROL "$E_CONTROL"
    add_env RESULT_F_MATCH "$F_MATCH"
    add_env RESULT_F_CONTROL "$F_CONTROL"
    add_env RESULT_RUNDIR "$RUNDIR"
    add_env RESULT_RUN_TAG "$RUN_TAG"
    add_env RESULT_NS_E1 "$NS_E1"
    add_env RESULT_NS_E2 "$NS_E2"
    add_env RESULT_NS_E3 "$NS_E3"
    add_env RESULT_MV1 "$MV1"
    add_env RESULT_MV2 "$MV2"
    add_env RESULT_MV3 "$MV3"
    add_env RESULT_LISTENER_PID "$LISTENER_PID"
    add_env RESULT_E1_PCAP_PID "$E1_PCAP"
    add_env RESULT_E2_PCAP_PID "$E2_PCAP"
    add_env RESULT_E3_PCAP_PID "$E3_PCAP"
    add_env RESULT_VERSION "$VERSION"
    add_env RESULT_KERNEL "$KERNEL"
    add_env RESULT_FINGERPRINT "$FINGERPRINT"
    add_env RESULT_ADAPTER_SHA "$(sha256sum "$0" | awk '{print $1}')"
    add_env RESULT_OUT "$OUT"

    python3 - "$RESULT_FILE" "$STAGES_FILE" "${envs[@]}" <<'PY'
import json, os, pathlib, sys

out, stages_path = sys.argv[1:3]
for pair in sys.argv[3:]:
    key, _, value = pair.partition("=")
    os.environ[key] = value

events = []
try:
    with open(stages_path, encoding="utf-8") as fh:
        events = [json.loads(line) for line in fh if line.strip()]
except OSError:
    events = []

order = []
stages = {}
for event in events:
    name = event.get("stage", "")
    if not name:
        continue
    if name not in stages:
        order.append(name)
        stages[name] = {"stage": name, "status": "running", "started_utc": "",
                        "finished_utc": "", "detail": ""}
    if event.get("event") == "enter":
        stages[name]["started_utc"] = event.get("utc", "")
        stages[name]["detail"] = event.get("detail", stages[name]["detail"])
    elif event.get("event") == "done":
        stages[name]["status"] = event.get("status", "unknown")
        stages[name]["finished_utc"] = event.get("utc", "")
        stages[name]["detail"] = event.get("detail", stages[name]["detail"])


def env(name, default=""):
    return os.environ.get(name, default)


def env_int(name, default=0):
    try:
        return int(os.environ.get(name, ""))
    except ValueError:
        return default


status = env("RESULT_STATUS", "fail")
if status not in ("pass", "fail"):
    status = "fail"
result = {
    "schema": 2,
    "experiment": "R2",
    "mode": env("RESULT_MODE", "unknown"),
    "status": status,
    "ok": status == "pass",
    "started_utc": env("RESULT_STARTED_UTC"),
    "finished_utc": env("RESULT_FINISHED_UTC"),
    "failure": None,
    "stages": [stages[name] for name in order],
    "probes": {
        "a_matching": env_int("RESULT_A_MATCH"),
        "a_control": env_int("RESULT_A_CONTROL"),
        "b_matching": env_int("RESULT_B_MATCH"),
        "b_control": env_int("RESULT_B_CONTROL"),
        "c_matching": env_int("RESULT_C_MATCH"),
        "c_control": env_int("RESULT_C_CONTROL"),
        "d_matching": env_int("RESULT_D_MATCH"),
        "d_control": env_int("RESULT_D_CONTROL"),
        "e_matching": env_int("RESULT_E_MATCH"),
        "e_control": env_int("RESULT_E_CONTROL"),
        "f_matching": env_int("RESULT_F_MATCH"),
        "f_control": env_int("RESULT_F_CONTROL"),
    },
    "mutation_boundary_crossed": env("RESULT_BOUNDARY") == "1",
    "mutation_boundary_utc": env("RESULT_BOUNDARY_UTC") or None,
    "resources": {
        "selector": env("RESULT_SELECTOR"),
        "lookup_priority": env_int("RESULT_LOOKUP_PREF"),
        "terminal_priority": env_int("RESULT_TERMINAL_PREF"),
        "provider_table": env_int("RESULT_TABLE"),
        "destination": env("RESULT_DESTINATION"),
        "provider_next_hop": env("RESULT_PROVIDER_VIA"),
        "control_source": env("RESULT_CONTROL"),
        "namespaces": [x for x in (env("RESULT_NS_E1"), env("RESULT_NS_E2"), env("RESULT_NS_E3")) if x],
        "macvlans": [x for x in (env("RESULT_MV1"), env("RESULT_MV2"), env("RESULT_MV3")) if x],
        "run_tag": env("RESULT_RUN_TAG"),
        "device_runtime_dir": env("RESULT_RUNDIR"),
        "pids": {
            "listener": env("RESULT_LISTENER_PID"),
            "e1_capture": env("RESULT_E1_PCAP_PID"),
            "e2_capture": env("RESULT_E2_PCAP_PID"),
            "e3_capture": env("RESULT_E3_PCAP_PID"),
        },
    },
    "experiment": {"status": env("RESULT_EXPERIMENT_STATUS", "unknown")},
    "orchestration": {"status": env("RESULT_ORCH_STATUS", "unknown"),
                      "exit_status": env_int("RESULT_ORCH_EXIT"),
                      "signal": env("RESULT_ORCH_SIGNAL"),
                      "interrupted": env("RESULT_ORCH_SIGNAL") != ""},
    "cleanup": {
        "rules": {"deleted": env("RESULT_RULE_DELETED") == "1",
                  "absent": env("RESULT_RULE_ABSENT") == "1",
                  "detail": env("RESULT_RULE_CLEANUP_DETAIL")},
        "timer": {"status": env("RESULT_TIMER_TEARDOWN_STATUS", "not_attempted"),
                  "detail": env("RESULT_TIMER_TEARDOWN_DETAIL")},
        "runtime_dir": {"status": env("RESULT_RUNDIR_CLEANUP_STATUS", "not_attempted"),
                        "detail": env("RESULT_RUNDIR_CLEANUP_DETAIL")},
        "local": {"status": env("RESULT_LOCAL_CLEANUP_STATUS", "not_attempted"),
                  "detail": env("RESULT_LOCAL_CLEANUP_DETAIL")},
        "device": {"status": env("RESULT_DEVICE_CLEANUP_STATUS", "not_attempted"),
                   "detail": env("RESULT_DEVICE_CLEANUP_DETAIL")},
        "recovery": {
            "verdict": "PASS" if env("RESULT_RECOVERY_STATE") == "verified_final"
                       else ("NOT_ATTEMPTED" if env("RESULT_RECOVERY_STATE") in ("", "idle")
                             else "RECOVERY_FAILED"),
            "state": env("RESULT_RECOVERY_STATE", "idle"),
            "failure": env("RESULT_RECOVERY_FAILURE"),
            "deadline_breach_seconds": env_int("RESULT_DEADLINE_BREACH"),
            "attempts_log": os.path.join(env("RESULT_OUT"), "device-recovery-attempts.log"),
            "detail": env("RESULT_RECOVERY_DETAIL"),
            "timestamps": {
                "mutation_boundary": env("RESULT_TS_BOUNDARY") or None,
                "watchdog_armed": env("RESULT_TS_WATCHDOG_ARMED") or None,
                "last_mutation": env("RESULT_TS_LAST_MUTATION") or None,
                "recovery_started": env("RESULT_TS_RECOVERY_STARTED") or None,
                "absence_verified": env("RESULT_TS_ABSENCE_VERIFIED") or None,
                "watchdog_teardown": env("RESULT_TS_WATCHDOG_TEARDOWN") or None,
                "runtime_removed": env("RESULT_TS_RUNTIME_REMOVED") or None,
                "final_verification": env("RESULT_TS_FINAL_VERIFICATION") or None,
            },
        },
    },
    "paths": {
        "captures": {
            "e1": os.path.join(env("RESULT_OUT"), "e1.pcap"),
            "e2": os.path.join(env("RESULT_OUT"), "e2.pcap"),
            "e3": os.path.join(env("RESULT_OUT"), "e3.pcap"),
        },
        "logs": {
            "adapter": os.path.join(env("RESULT_OUT"), "adapter.log"),
            "ssh_stderr": os.path.join(env("RESULT_OUT"), "ssh.stderr.log"),
            "subprocess": os.path.join(env("RESULT_OUT"), "subprocess.log"),
            "controller_errors": os.path.join(env("RESULT_OUT"), "controller.err"),
            "stages": stages_path,
        },
    },
    "evidence": {
        "version": env("RESULT_VERSION"),
        "kernel": env("RESULT_KERNEL"),
        "fingerprint": env("RESULT_FINGERPRINT"),
        "router_mac": env("RESULT_ROUTER_MAC"),
        "e1_mac": env("RESULT_E1_MAC"),
        "e2_mac": env("RESULT_E2_MAC"),
        "e3_mac": env("RESULT_E3_MAC"),
        "hoplimit": env_int("RESULT_HOPLIMIT"),
        "deadline_seconds": env_int("RESULT_DEADLINE"),
        "timer_accuracy": env("RESULT_TIMER_ACCURACY"),
        "adapter_sha256": env("RESULT_ADAPTER_SHA"),
        "capture_stats": env("RESULT_CAPTURE_STATS"),
        "controller_interface": env("RESULT_INTERFACE"),
        "gateway": env("RESULT_GATEWAY"),
        "prefix": env("RESULT_PREFIX"),
        "target_egress_interface": env("RESULT_PREFIX_IF"),
    },
    "notes": env("RESULT_MESSAGE"),
}
if status == "fail":
    result["failure"] = {
        "class": env("RESULT_CLASS", "harness"),
        "stage": env("RESULT_FAILURE_STAGE", env("RESULT_CURRENT_STAGE", "")),
        "message": env("RESULT_MESSAGE", ""),
        "command": env("RESULT_FAILING_COMMAND", ""),
        "exit_status": env_int("RESULT_FAILING_STATUS", 1),
        "source": env("RESULT_FAILING_SOURCE", ""),
    }
path = pathlib.Path(out)
recovery_path = path.with_name("recovery.json")
recovery_tmp = recovery_path.with_name(recovery_path.name + ".tmp." + str(os.getpid()))
recovery_tmp.write_text(json.dumps(result["cleanup"]["recovery"], indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.replace(recovery_tmp, recovery_path)
tmp = path.with_name(path.name + ".tmp." + str(os.getpid()))
tmp.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.replace(tmp, path)
print(json.dumps({"status": status, "ok": result["ok"], "result": str(path)},
                 sort_keys=True))
PY
    printf 'verdict: %s (experiment=%s orchestration=%s cleanup_device=%s cleanup_local=%s) result=%s\n' \
        "$RESULT_STATUS" "$EXPERIMENT_STATUS" "$ORCH_STATUS" "$DEVICE_CLEANUP_STATUS" "$LOCAL_CLEANUP_STATUS" "$RESULT_FILE" \
        >&3 2>/dev/null || true
    if [ "$RESULT_STATUS" != "pass" ]; then
        printf 'failure: %s: %s\n' "$RESULT_CLASS" "$RESULT_MESSAGE" >&3 2>/dev/null || true
    fi
}

# The final authorization boundary is a hard limit: a run that finishes after
# it is a qualification failure even when cleanup and recovery succeeded.
final_boundary_check() {
    [ "$BOUNDARY" -eq 1 ] || return 0
    [ "$FINAL_BOUNDARY_EPOCH" -gt 0 ] || return 0
    local now_epoch now_mono mono_limit mono_over over
    now_epoch=$(date -u +%s)
    now_mono=$(device_mono) || now_mono=0
    mono_limit=$((BOUNDARY_UPTIME + MAXDUR))
    over=0
    if [ "$now_epoch" -gt "$FINAL_BOUNDARY_EPOCH" ]; then
        over=$((now_epoch - FINAL_BOUNDARY_EPOCH))
    fi
    if [ "$now_mono" -gt 0 ] && [ "$now_mono" -gt "$mono_limit" ]; then
        mono_over=$((now_mono - mono_limit))
        [ "$mono_over" -gt "$over" ] && over=$mono_over
    fi
    if [ "$over" -gt 0 ]; then
        DEADLINE_BREACH_SECONDS=$over
        if [ "$RESULT_STATUS" != "fail" ]; then
            RESULT_STATUS=fail
            RESULT_CLASS=deadline_breach
            RESULT_MESSAGE="run finished ${over}s after the final authorization boundary (${FINAL_BOUNDARY_UTC})"
            EXPERIMENT_STATUS=fail
            say "DEADLINE: $RESULT_MESSAGE"
        else
            say "DEADLINE: final boundary overrun ${over}s (earlier failure retained)"
        fi
    fi
    return 0
}

on_exit() {
    local rc=$?
    local failed_stage=$CURRENT_STAGE
    IN_EXIT=1
    trap - ERR EXIT INT TERM
    set +e
    if [ "$BOUNDARY" -eq 1 ] && [ "$DEVICE_CLEANED" -eq 0 ]; then
        teardown_device || true
    fi
    cleanup_local
    final_boundary_check || true
    local cleanup_status=pass
    local cleanup_detail="device=${DEVICE_CLEANUP_STATUS}; local=${LOCAL_CLEANUP_STATUS}; recovery=${RECOVERY_STATE}"
    if [ "$LOCAL_CLEANUP_STATUS" != "pass" ]; then cleanup_status=fail; fi
    if [ "$BOUNDARY" -eq 1 ] && [ "$RECOVERY_STATE" != "verified_final" ]; then
        cleanup_status=fail
        cleanup_detail="RECOVERY_FAILED: ${RECOVERY_FAILURE:-UNVERIFIED}; ${RECOVERY_DETAIL:-no verified recovery}; $cleanup_detail"
    fi
    stage_enter exit_cleanup "final cleanup audit"
    stage_done exit_cleanup "$cleanup_status" "$cleanup_detail"

    ORCH_EXIT=$rc
    ORCH_STATUS=pass
    if [ "$rc" -ne 0 ]; then
        ORCH_STATUS=fail
        if [ "$rc" -ge 128 ]; then ORCH_SIGNAL=$((rc - 128)); fi
    fi
    if [ "$EXPERIMENT_STATUS" = "running" ]; then EXPERIMENT_STATUS=fail; fi
    if [ "$RESULT_STATUS" = "running" ] || [ -z "$RESULT_STATUS" ]; then
        RESULT_STATUS=fail
        if [ "$ORCH_STATUS" = "fail" ]; then
            RESULT_CLASS=orchestration
            RESULT_MESSAGE="orchestration failure before a verdict: rc=$rc${ORCH_SIGNAL:+ signal=$ORCH_SIGNAL}"
        else
            RESULT_CLASS=harness
            RESULT_MESSAGE="uncaught exit rc=$rc"
        fi
        FAILURE_STAGE=$failed_stage
        FAILING_STATUS=$rc
        stage_done "$failed_stage" fail "$RESULT_MESSAGE"
    fi
    if [ "$RESULT_STATUS" = "pass" ] && [ "$cleanup_status" != "pass" ]; then
        RESULT_STATUS=fail
        RESULT_CLASS=recovery
        RESULT_MESSAGE="RECOVERY_FAILED: $cleanup_detail"
        FAILURE_STAGE=cleanup
        FAILING_STATUS=1
    fi
    [ "$RESULT_STATUS" = "pass" ] || [ "$rc" -ne 0 ] || rc=1
    write_result
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 131' QUIT

# ---- authorization and input validation ------------------------------------
if [ -z "$ROUTER" ] || [ -z "$FINGERPRINT" ]; then
    fail harness "incomplete harness identity environment"
fi
if [ "$MODE" = "execute" ]; then
    if [ -z "$TEST_ID" ] || [ -z "$NOT_AFTER" ] || [ -z "$MAXDUR" ] || [ -z "$SCOPE" ]; then
        fail harness "incomplete harness authorization environment"
    fi
else
    MAXDUR=${MAXDUR:-240}
fi
printf '%s' "$SELECTOR" | grep -Eq '^[0-9a-f:]+$' || fail harness "invalid selector: $SELECTOR"
printf '%s' "$LOOKUP_PREF" | grep -Eq '^[0-9]+$' || fail harness "invalid lookup priority: $LOOKUP_PREF"
printf '%s' "$TERMINAL_PREF" | grep -Eq '^[0-9]+$' || fail harness "invalid terminal priority: $TERMINAL_PREF"
if [ "$LOOKUP_PREF" -lt 1 ] || [ "$LOOKUP_PREF" -gt 32766 ]; then fail harness "lookup priority out of range: $LOOKUP_PREF"; fi
if [ "$TERMINAL_PREF" -lt 1 ] || [ "$TERMINAL_PREF" -gt 32766 ]; then fail harness "terminal priority out of range: $TERMINAL_PREF"; fi
# The provider lookup must precede the terminal rule, and both must sit inside
# the accepted managed range (ADR-0001 §4.1: 20000-21031) so neither can affect
# a production selector and both stay below main (32766).
if [ "$LOOKUP_PREF" -ge "$TERMINAL_PREF" ]; then
    fail harness "the provider lookup ($LOOKUP_PREF) must precede the terminal rule ($TERMINAL_PREF)"
fi
if [ "$LOOKUP_PREF" -lt 20000 ] || [ "$TERMINAL_PREF" -gt 21031 ]; then
    fail harness "priorities $LOOKUP_PREF/$TERMINAL_PREF are outside the managed range 20000-21031"
fi
# The provider table is the only table this experiment may own, and table 10000
# is never populated by R2.
printf '%s' "$TABLE" | grep -Eq '^[0-9]+$' || fail harness "invalid provider table: $TABLE"
if [ "$TABLE" -lt 10001 ] || [ "$TABLE" -gt 19999 ]; then
    fail harness "provider table $TABLE is outside 10001-19999"
fi
if [ "$TABLE" -eq 10000 ]; then fail harness "table 10000 is not a provider table"; fi
if [ "$MAXDUR" -lt 1 ] || [ "$MAXDUR" -gt 3600 ]; then fail harness "duration out of range: $MAXDUR"; fi
printf '%s' "$CONTROLLER_DEADLINE" | grep -Eq '^[0-9]+$' || fail harness "invalid controller deadline"
if [ "$CONTROLLER_DEADLINE" -lt 60 ] || [ "$CONTROLLER_DEADLINE" -gt 3600 ]; then
    fail harness "controller deadline out of range: $CONTROLLER_DEADLINE"
fi
printf '%s' "$MUTATION_CUTOFF" | grep -Eq '^[0-9]+$' || fail harness "invalid mutation cutoff"
printf '%s' "$WATCHDOG_START" | grep -Eq '^[0-9]+$' || fail harness "invalid watchdog start"
printf '%s' "$ABSENCE_DEADLINE" | grep -Eq '^[0-9]+$' || fail harness "invalid absence deadline"
printf '%s' "$RECOVERY_BUDGET" | grep -Eq '^[0-9]+$' || fail harness "invalid recovery budget"
printf '%s' "$TEARDOWN_RESERVE" | grep -Eq '^[0-9]+$' || fail harness "invalid teardown reserve"
printf '%s' "$FINGERPRINT" | grep -Eq '^[0-9a-f]{64}$' || fail harness "invalid device fingerprint"
if [ -n "$ADAPTER_SHA" ]; then
    [ "$(sha256sum "$0" | awk '{print $1}')" = "$ADAPTER_SHA" ] || fail harness "adapter hash mismatch"
fi
if [ "$MODE" = "execute" ]; then
    [ -n "$CLEANUP_SHA" ] || fail harness "missing cleanup hash"
    [ -n "$INSTALL_SHA" ] || fail harness "missing install hash"
    if [ -z "$CLEANUP_PATH" ] || [ ! -f "$CLEANUP_PATH" ]; then fail harness "missing cleanup script"; fi
    if [ -z "$INSTALL_PATH" ] || [ ! -f "$INSTALL_PATH" ]; then fail harness "missing install script"; fi
    [ "$(sha256sum "$CLEANUP_PATH" | awk '{print $1}')" = "$CLEANUP_SHA" ] || fail harness "cleanup hash mismatch"
    [ "$(sha256sum "$INSTALL_PATH" | awk '{print $1}')" = "$INSTALL_SHA" ] || fail harness "install hash mismatch"
    [ -n "$RECOVER_SHA" ] || fail harness "missing recovery-wrapper hash"
    if [ -z "$RECOVER_PATH" ] || [ ! -f "$RECOVER_PATH" ]; then fail harness "missing recovery wrapper"; fi
    [ "$(sha256sum "$RECOVER_PATH" | awk '{print $1}')" = "$RECOVER_SHA" ] || fail harness "recovery-wrapper hash mismatch"
    [ "$TEST_ID" = "R2-provider-table" ] || fail harness "unexpected test id: $TEST_ID"
    case "$SCOPE" in
        *"$SELECTOR"*) ;;
        *) fail harness "approved scope does not name the selector" ;;
    esac
    case "$SCOPE" in
        *"$LOOKUP_PREF"*) ;;
        *) fail harness "approved scope does not name the lookup priority" ;;
    esac
    case "$SCOPE" in
        *"$TERMINAL_PREF"*) ;;
        *) fail harness "approved scope does not name the terminal priority" ;;
    esac
    case "$SCOPE" in
        *"$TABLE"*) ;;
        *) fail harness "approved scope does not name the provider table" ;;
    esac
    now=$(date -u +%s)
    not_after_epoch=$(date -u -d "$NOT_AFTER" +%s 2>/dev/null) || fail harness "invalid not_after"
    remaining=$((not_after_epoch - now))
    [ "$remaining" -ge $((MAXDUR + 30)) ] || fail harness "authorization expires too soon"
    DEADLINE=$ABSENCE_DEADLINE
    [ "$DEADLINE" -ge 60 ] || fail harness "authorization window too small for a cleanup margin"
    if [ $((remaining - 15)) -lt "$DEADLINE" ]; then DEADLINE=$((remaining - 15)); fi
    [ "$DEADLINE" -ge 60 ] || fail harness "remaining authorization window too small"
    ABSENCE_DEADLINE=$DEADLINE
else
    DEADLINE=$MAXDUR
fi

# The split schedule must fit before any mutation: normal execution before the
# mutation cutoff, the full bounded recovery before the absence deadline, and
# the absence deadline plus teardown inside the 240 s authorization.
if [ "$MODE" = "execute" ]; then
    [ "$MUTATION_CUTOFF" -ge 20 ] || fail harness "mutation cutoff too small"
    [ "$MUTATION_CUTOFF" -lt "$WATCHDOG_START" ] ||
        fail harness "mutation cutoff ${MUTATION_CUTOFF}s must precede the watchdog start ${WATCHDOG_START}s"
    [ "$WATCHDOG_START" -lt "$ABSENCE_DEADLINE" ] ||
        fail harness "watchdog start ${WATCHDOG_START}s must precede the absence deadline ${ABSENCE_DEADLINE}s"
    [ "$ABSENCE_DEADLINE" -le "$MAXDUR" ] ||
        fail harness "absence deadline ${ABSENCE_DEADLINE}s exceeds the ${MAXDUR}s authorization window"
    [ $((ABSENCE_DEADLINE + TEARDOWN_RESERVE)) -le "$MAXDUR" ] ||
        fail harness "absence deadline ${ABSENCE_DEADLINE}s plus teardown reserve ${TEARDOWN_RESERVE}s exceeds the ${MAXDUR}s authorization window"
    [ $((WATCHDOG_START + RECOVERY_BUDGET)) -le "$ABSENCE_DEADLINE" ] ||
        fail harness "watchdog start ${WATCHDOG_START}s plus recovery budget ${RECOVERY_BUDGET}s cannot complete before the ${ABSENCE_DEADLINE}s absence deadline"
fi

# The controller deadline bounds the whole run. The device timer independently
# enforces the mutation window on the router.
required_budget=$((DEADLINE + 2 * $(phase_seconds) + 30))
[ "$CONTROLLER_DEADLINE" -ge "$required_budget" ] ||
    fail harness "controller deadline ${CONTROLLER_DEADLINE}s cannot cover the run (>= ${required_budget}s required)"

# The complete multi-stage experiment plus the recovery margin must fit the
# authorized production mutation window BEFORE any mutation is performed. If it
# does not, refuse and return a duration or experiment-splitting request rather
# than compressing safety checks to meet the deadline.
if [ "$MODE" = "execute" ]; then
    timing_need=$(timing_required)
    if [ "$MUTATION_CUTOFF" -lt "$timing_need" ]; then
        fail harness "the R2 sequence needs ${timing_need}s (model $(timing_window)s + ${RECOVERY_MARGIN}s margin) but the mutation cutoff is ${MUTATION_CUTOFF}s (watchdog ${WATCHDOG_START}s, absence ${ABSENCE_DEADLINE}s, final ${MAXDUR}s); return a duration or experiment-splitting request"
    fi
fi

# ---- controller privilege ---------------------------------------------------
if [ "$MODE" != "preflight" ]; then
    stage_enter privilege "controller privilege and tool availability"
    sadr_controller_require_root || fail controller_prerequisite "root/CAP_NET_ADMIN required on the controller for netns/macvlan/capture"
    sadr_controller_require_tools ip ssh python3 tcpdump sysctl timeout sha256sum awk sed grep ||
        fail controller_prerequisite "missing controller tool"
    stage_done privilege pass "root, netns/macvlan/capture tools available"
fi

# ---- the bounded session ----------------------------------------------------
execute_stages() {
    stage_a
    stage_enter boundary "production mutation boundary"
    # Anchor the window on the target's monotonic clock before anything is
    # mutated. A wall-clock adjustment on either side cannot move this horizon.
    BOUNDARY_UPTIME=$(device_mono) || BOUNDARY_UPTIME=0
    [ "$BOUNDARY_UPTIME" -gt 0 ] ||
        fail harness "device monotonic clock unavailable; refusing the mutation boundary (UTC-only windows are not accepted)"
    BOUNDARY=1
    BOUNDARY_UTC=$(utc)
    BOUNDARY_EPOCH=$(date -u +%s)
    DEADLINE_EPOCH=$((BOUNDARY_EPOCH + DEADLINE))
    DEADLINE_UPTIME=$((BOUNDARY_UPTIME + DEADLINE))
    DEADLINE_UTC=$(date -u -d "@$DEADLINE_EPOCH" +%Y-%m-%dT%H:%M:%SZ)
    CUTOFF_EPOCH=$((BOUNDARY_EPOCH + MUTATION_CUTOFF))
    CUTOFF_UPTIME=$((BOUNDARY_UPTIME + MUTATION_CUTOFF))
    CUTOFF_UTC=$(date -u -d "@$CUTOFF_EPOCH" +%Y-%m-%dT%H:%M:%SZ)
    WATCHDOG_UPTIME=$((BOUNDARY_UPTIME + WATCHDOG_START))
    WATCHDOG_UTC=$(date -u -d "@$((BOUNDARY_EPOCH + WATCHDOG_START))" +%Y-%m-%dT%H:%M:%SZ)
    FINAL_BOUNDARY_EPOCH=$((BOUNDARY_EPOCH + MAXDUR))
    FINAL_BOUNDARY_UTC=$(date -u -d "@$FINAL_BOUNDARY_EPOCH" +%Y-%m-%dT%H:%M:%SZ)
    printf '{"crossed_utc":"%s","deadline_utc":"%s","deadline_epoch":%s,"boundary_uptime":%s,"deadline_uptime":%s,"mutation_cutoff_utc":"%s","mutation_cutoff_epoch":%s,"mutation_cutoff_uptime":%s,"watchdog_start_utc":"%s","watchdog_start_uptime":%s,"final_boundary_utc":"%s","final_boundary_epoch":%s,"test_id":"%s","selector":"%s","lookup_pref":%s,"terminal_pref":%s,"table":%s}\n' \
        "$BOUNDARY_UTC" "$DEADLINE_UTC" "$DEADLINE_EPOCH" "$BOUNDARY_UPTIME" "$DEADLINE_UPTIME" \
        "$CUTOFF_UTC" "$CUTOFF_EPOCH" "$CUTOFF_UPTIME" "$WATCHDOG_UTC" "$WATCHDOG_UPTIME" \
        "$FINAL_BOUNDARY_UTC" "$FINAL_BOUNDARY_EPOCH" "$TEST_ID" "$SELECTOR" "$LOOKUP_PREF" "$TERMINAL_PREF" "$TABLE" \
        >"$OUT/mutation-boundary.json.tmp"
    mv "$OUT/mutation-boundary.json.tmp" "$OUT/mutation-boundary.json"
    stage_done boundary pass "authorization consumed at $BOUNDARY_UTC; cutoff $CUTOFF_UTC; watchdog $WATCHDOG_UTC; absence deadline $DEADLINE_UTC; final boundary $FINAL_BOUNDARY_UTC; deployment begins"
    deploy_runtime
    arm_timer
    stage_b
    stage_c
    stage_d
    stage_e
    stage_f
    [ "$DEADLINE_BREACH_SECONDS" -gt 0 ] || EXPERIMENT_STATUS=pass
    verify_invariants F device_mutation
    if teardown_device; then
        :
    else
        fail cleanup "device teardown failed after the restoration evidence: $DEVICE_CLEANUP_DETAIL"
    fi
}

# ---- run the selected stage set ---------------------------------------------
if [ "$MODE" = "preflight" ]; then
    derive_local_path
    stage1_preflight
    EXPERIMENT_STATUS=pass
    RESULT_STATUS=pass
    exit 0
fi

if [ "$MODE" = "baseline" ]; then
    stage0_prepare
    stage1_preflight
    stage_a
    EXPERIMENT_STATUS=pass
    stage_enter controller_cleanup "controller resource cleanup"
    if cleanup_local; then
        stage_done controller_cleanup pass "$LOCAL_CLEANUP_DETAIL"
        if [ "$DEADLINE_BREACH_SECONDS" -gt 0 ]; then
            # The recovery itself succeeded, but the qualification failed: the
            # deadline breach must not be reported as a pass.
            RESULT_STATUS=fail
            [ "$RESULT_CLASS" = "deadline_breach" ] || RESULT_CLASS=deadline_breach
            exit 1
        fi
        RESULT_STATUS=pass
        exit 0
    fi
    stage_done controller_cleanup fail "$LOCAL_CLEANUP_DETAIL"
    fail cleanup "controller cleanup failed: $LOCAL_CLEANUP_DETAIL"
fi

if [ "$MODE" = "execute" ]; then
    stage0_prepare
    stage1_preflight
    execute_stages
    stage_enter controller_cleanup "controller resource cleanup"
    if cleanup_local; then
        stage_done controller_cleanup pass "$LOCAL_CLEANUP_DETAIL"
        if [ "$DEADLINE_BREACH_SECONDS" -gt 0 ]; then
            # The recovery itself succeeded, but the qualification failed: the
            # deadline breach must never be reported as a pass.
            RESULT_STATUS=fail
            [ "$RESULT_CLASS" = "deadline_breach" ] || RESULT_CLASS=deadline_breach
            exit 1
        fi
        RESULT_STATUS=pass
        exit 0
    fi
    stage_done controller_cleanup fail "$LOCAL_CLEANUP_DETAIL"
    fail cleanup "controller cleanup failed: $LOCAL_CLEANUP_DETAIL"
fi

fail harness "unreachable mode"
