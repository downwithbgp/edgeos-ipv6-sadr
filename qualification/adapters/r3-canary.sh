#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# R3 internal-whitelist adapter: one bounded session, stages A-G.
#
# Envelope (Phase VII-B design):
#   source             fd42:901::a1/128
#   internal dest I    fd42:900::a2/128   (on E2)
#   external dest E    fd42:900::a5/128   (on E2)
#   provider next hop  fd42:900::a4/128   (on E3, forwarding)
#   internal table 10000, provider table 10001
#   internal lookup 21029, provider lookup 21030, terminal 21031
#   proto 194; preferred metric 1024; guard metric 4096
#
# The provider table carries the narrowest covering route for the lab prefix,
# fd42:900::/64 via P, plus an unreachable /128 guard for I and an unreachable
# default. The internal table carries the preferred I host route and its
# per-prefix guard. This makes both guards causally testable: B proves the
# provider route can forward I; D withdraws the internal unicast; E removes the
# internal lookup while the covering provider route remains.
#
# Result handling follows the R2 corrections: durable stage results, atomic
# result writing, SIGPIPE-safe recovery, independent experiment/orchestration/
# cleanup verdicts.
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
IPREF=${SADR_QUAL_INTERNAL_PREF:-21029}
LOOKUP_PREF=${SADR_QUAL_PROVIDER_PREF:-21030}
TERMINAL_PREF=${SADR_QUAL_TERMINAL_PREF:-21031}
ITABLE=${SADR_QUAL_INTERNAL_TABLE:-10000}
TABLE=${SADR_QUAL_PROVIDER_TABLE:-10001}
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
CONTROLLER_DEADLINE=${SADR_QUAL_CONTROLLER_DEADLINE:-360}
FINGERPRINT=${SADR_QUAL_DEVICE_FINGERPRINT:-}
DEVICE_ID=${SADR_QUAL_DEVICE_ID:-}
ADAPTER_SHA=${SADR_QUAL_ADAPTER_SHA256:-}
CLEANUP_PATH=${SADR_QUAL_CLEANUP_PATH:-}
CLEANUP_SHA=${SADR_QUAL_CLEANUP_SHA256:-}
INSTALL_PATH=${SADR_QUAL_INSTALL_PATH:-}
INSTALL_SHA=${SADR_QUAL_INSTALL_SHA256:-}
RECOVER_PATH=${SADR_QUAL_RECOVER_PATH:-$ROOT/qualification/adapters/r3-recover.sh}
RECOVER_SHA=${SADR_QUAL_RECOVER_SHA256:-}
VERIFIER_PATH=${SADR_QUAL_VERIFIER_PATH:-$ROOT/qualification/adapters/r3-verify-clean.sh}
VERIFIER_SHA=${SADR_QUAL_VERIFIER_SHA256:-}
VERIFIER_MANIFEST=${SADR_QUAL_VERIFIER_MANIFEST:-$ROOT/docs/r3-execution-manifest.json}
APPROVED_IF=${SADR_QUAL_APPROVED_IF:-}
CTRL_IF=${SADR_QUAL_CTRL_IF:-}
CTRL_GW6=${SADR_QUAL_GW6:-}
SSH_KEY=${SADR_QUAL_SSH_KEY:-$HOME/.ssh/id_ed25519}
MODE=plan
OUT=${SADR_QUAL_OUT:-}
SSH_OPTS=(-q -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=yes -o UserKnownHostsFile="${SADR_QUAL_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}")

usage() {
    cat >&2 <<'EOF'
usage: r3-canary.sh --plan|--preflight|--baseline|--execute --out DIR
Requires the R2 harness environment plus:
  SADR_QUAL_INTERNAL_PREF (21029), SADR_QUAL_PROVIDER_PREF (21030),
  SADR_QUAL_TERMINAL_PREF (21031), SADR_QUAL_INTERNAL_TABLE (10000),
  SADR_QUAL_PROVIDER_TABLE (10001), SADR_QUAL_INSTALL_PATH/SHA256 (r3-install.sh),
  SADR_QUAL_CLEANUP_PATH/SHA256 (r3-cleanup.sh),
  SADR_QUAL_RECOVER_PATH/SHA256 (r3-recover.sh),
  SADR_QUAL_VERIFIER_PATH/SHA256 (r3-verify-clean.sh) or a verifier manifest,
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
PROBES_FILE="$OUT/probes.jsonl"
SSHLOG="$OUT/ssh.stderr.log"
SUBLOG="$OUT/subprocess.log"
CTRLERR="$OUT/controller.err"
: >"$STAGES_FILE"
: >"$DIAG_FILE"
: >"$PROBES_FILE"
: >"$SSHLOG"
: >"$SUBLOG"
: >"$CTRLERR"

utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
mono_now() {
    if [ -r /proc/uptime ]; then
        cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1
    else
        date -u +%s
    fi
}
MONO_START=$(mono_now)

# valid_rundir PATH: exact expected directory identity.
valid_rundir() {
    local p=${1:-} b
    case "$p" in /*) ;; *) return 1 ;; esac
    case "$p" in *..*) return 1 ;; esac
    [ "$(dirname "$p")" = "/run" ] || return 1
    b=$(basename "$p")
    printf '%s' "$b" | grep -Eq '^sadr-r3-[0-9]+-[0-9]+$' || return 1
    [ -L "$p" ] && return 1
    return 0
}

trap '' PIPE

# ---- timing model ----------------------------------------------------------
# Seven probe phases (A-G), 39 charged SSH round trips beyond the measured
# deploy/teardown, 1.4 s per round trip, 15 s normal-sequence margin. The
# enforced phase duration rounds 3.5 s up to 4 s:
# model = 11 + 7*4 + 39*1.4 + 8 + 2 = 103.6 -> 104 s; 104 + 15 = 119 <= 120.
# 130 + 85 = 215 <= 220 absence; 220 + 20 = 240 final.
ROUND_TRIP_SECONDS=${SADR_QUAL_ROUND_TRIP_SECONDS:-1.4}
RECOVERY_MARGIN=${SADR_QUAL_RECOVERY_MARGIN:-15}
BOUNDARY_ROUND_TRIPS=${SADR_QUAL_BOUNDARY_ROUND_TRIPS:-39}
DEPLOY_SECONDS=${SADR_QUAL_DEPLOY_SECONDS:-11}
TEARDOWN_SECONDS=${SADR_QUAL_TEARDOWN_SECONDS:-8}
LOCAL_SECONDS=${SADR_QUAL_LOCAL_SECONDS:-2}
MUTATION_CUTOFF=${SADR_QUAL_MUTATION_CUTOFF_SECONDS:-120}
WATCHDOG_START=${SADR_QUAL_WATCHDOG_START_SECONDS:-130}
ABSENCE_DEADLINE=${SADR_QUAL_ABSENCE_DEADLINE_SECONDS:-220}
RECOVERY_BUDGET=${SADR_QUAL_RECOVERY_BUDGET_SECONDS:-85}
TEARDOWN_RESERVE=${SADR_QUAL_TEARDOWN_RESERVE_SECONDS:-20}

phase_seconds() {
    awk -v m="$MATCH_N" -v c="$CONTROL_N" -v i="$INTERVAL" \
        'BEGIN { n = (m > c ? m : c); x = n * i + 1.5; printf "%d", (x == int(x) ? x : int(x) + 1) }'
}
r3_timing_model() {
    awk -v d="$DEPLOY_SECONDS" -v p="$(phase_seconds)" -v rt="$BOUNDARY_ROUND_TRIPS" \
        -v s="$ROUND_TRIP_SECONDS" -v t="$TEARDOWN_SECONDS" -v l="$LOCAL_SECONDS" \
        -v m="$RECOVERY_MARGIN" \
        'BEGIN {
            total = d + 7 * p + rt * s + t + l
            rounded = int(total)
            if (total > rounded) rounded++
            printf "%d deploy=%s probes=7x%s round_trips=%sx%s teardown=%s local=%s margin=%s\n",
                   rounded, d, p, rt, s, t, l, m
        }'
}
r3_timing_model_text() { r3_timing_model; }
timing_window() { r3_timing_model | awk '{print $1;}'; }
timing_required() { printf '%s\n' "$(( $(timing_window) + RECOVERY_MARGIN ))"; }

if [ "$MODE" = "plan" ]; then
    cat <<EOF || true
R3 plan (no device contact, no local change):
  source:        $SELECTOR/128 (synthetic ULA, verified unused)
  internal:      table $ITABLE, lookup $IPREF, one exact I/128 unicast + per-prefix guard
  provider:      table $TABLE, lookup $LOOKUP_PREF, one lab-prefix covering unicast via P,
                 one I/128 internal-prefix guard, one unreachable default
  terminal:      $TERMINAL_PREF
  not touched:   main, table 41913, rules 10410-10414, any production interface,
                 VXLAN/FRR/EVPN configuration, a second provider table
  probes:        A-G, $MATCH_N matching to I and E + $CONTROL_N control per phase
  timing model:  $(r3_timing_model_text)
  schedule:      cutoff ${MUTATION_CUTOFF}s, watchdog ${WATCHDOG_START}s, absence ${ABSENCE_DEADLINE}s, final ${MAXDUR:-<unset>}s, recovery budget ${RECOVERY_BUDGET}s, teardown reserve ${TEARDOWN_RESERVE}s
  limits:        max ${MAXDUR:-<unset>}s, not_after ${NOT_AFTER:-<unset>}
EOF
    exit 0
fi

# The console is best-effort: stage/result files are authoritative.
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
IDEST=""
EDEST=""
IDEST_NET=""
EDEST_NET=""
CTRLSRC=""
PROVIDER_VIA=""
COVER=""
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
RULES_BEFORE=""
LOOKUP_BEFORE=0
TERMINAL_BEFORE=0
INTERNAL_BEFORE=0
TABLE_BEFORE=""
ITABLE_BEFORE=""
PH_I=0
PH_E=0
PH_C=0
PH_I_PROV=0
PH_E_PROV=0
PH_I_MAIN=0
PH_E_MAIN=0
PH_I_P2=0
PH_E_P2=0
PH_C_MAIN=0

json_append() { # file event stage status detail [command] [exit_status] [source]
    python3 - "$@" <<'PY'
import datetime, json, sys
path, event, stage, status, detail = sys.argv[1:6]
command = sys.argv[6] if len(sys.argv) > 6 else ""
exit_status = sys.argv[7] if len(sys.argv) > 7 else ""
source = sys.argv[8] if len(sys.argv) > 8 else ""
record = {
    "event": event, "stage": stage, "status": status, "detail": detail,
    "utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
if command: record["command"] = command
if exit_status != "": record["exit_status"] = exit_status
if source: record["source"] = source
with open(path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(record, sort_keys=True) + "\n")
PY
}

observe() { # stage key value
    python3 - "$PROBES_FILE" "$1" "$2" "$3" <<'PY'
import json, sys
path, stage, key, value = sys.argv[1:5]
try:
    value = int(value)
except ValueError:
    pass
with open(path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"stage": stage, "key": key, "value": value}, sort_keys=True) + "\n")
PY
}

stage_enter() { # stage detail
    CURRENT_STAGE=$1
    json_append "$STAGES_FILE" enter "$1" running "$2"
    say "stage $1: $2"
    deadline_check
}
stage_done() { # stage status detail
    json_append "$STAGES_FILE" "done" "$1" "$2" "$3"
    say "stage $1: $2"
}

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

diag() { json_append "$DIAG_FILE" diag "$CURRENT_STAGE" info "$1" "${2:-}" "${3:-}" "${4:-}"; }

class_for_stage() {
    case "$1" in
        privilege) echo controller_prerequisite ;;
        stage0) echo controller_preparation ;;
        stage1) echo target_preflight ;;
        stage_a) echo dataplane_baseline ;;
        boundary|deploy|stage_b|stage_c|stage_d|stage_e|stage_f) echo device_mutation ;;
        stage_g|cleanup|device_cleanup|controller_cleanup|exit_cleanup|device_teardown) echo cleanup ;;
        *) echo harness ;;
    esac
}

say() { printf '%s %s\n' "$(utc)" "$*" >>"$OUT/adapter.log" 2>/dev/null || true; }

fail() { # class message [exit_status] [command]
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

controller_fail() {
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
    if [ -z "$neighbors" ] || [ -z "$established" ]; then return 1; fi
    printf 'neighbors=%s established=%s\n' "$neighbors" "$established"
}
defaults_now() {
    rssh "ip -4 route show default; ip -6 route show default" |
        sed -E 's/ expires [0-9]+sec//g; s/[[:space:]]+/ /g; s/^ //; s/ $//'
}

# device_table TABLE: sets DEVICE_TABLE_OUT; treats an unallocated table as
# empty. Any other read failure returns 1.
DEVICE_TABLE_OUT=""
device_table() {
    local out rc
    out=$(rssh_err "ip -6 route show table $1" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        case "$out" in
            *"FIB table does not exist"*) DEVICE_TABLE_OUT="" ; return 0 ;;
            *) DEVICE_TABLE_OUT="$out"; return 1 ;;
        esac
    fi
    DEVICE_TABLE_OUT=$out
    return 0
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

    read -r PREFIX IDEST EDEST CTRLSRC PROVIDER_VIA <<<"$(python3 - "$V6" <<'PY'
import ipaddress, sys
net = ipaddress.ip_network(sys.argv[1], strict=False)
print(net.network_address, net.network_address + 0xa2, net.network_address + 0xa5,
      net.network_address + 0xa3, net.network_address + 0xa4)
PY
)"
    COVER="$PREFIX/64"
    IDEST_NET="$IDEST/128"
    EDEST_NET="$EDEST/128"
    if [ -z "$IDEST" ] || [ -z "$EDEST" ] || [ -z "$CTRLSRC" ] || [ -z "$PROVIDER_VIA" ]; then
        fail controller_preparation "cannot derive the test addresses"
    fi
    if [ "$IDEST" = "$EDEST" ] || [ "$IDEST" = "$PROVIDER_VIA" ] || [ "$EDEST" = "$PROVIDER_VIA" ]; then
        fail controller_preparation "test addresses are not distinct"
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
        # Bridge mode is required for R3: the provider endpoint E3 must be able
        # to forward a calibrated packet to the destination endpoint E2. The R2
        # private mode blocks sibling macvlan communication.
        if ! ip link add "${pair%%:*}" link "$IF" type macvlan mode bridge 2>"$CTRLERR"; then
            controller_fail "cannot create macvlan ${pair%%:*}"
        fi
        ip link set "${pair%%:*}" netns "${pair#*:}" 2>"$CTRLERR" ||
            controller_fail "cannot move ${pair%%:*} into ${pair#*:}"
    done
    ip netns exec "$NS_E1" ip link set lo up
    ip netns exec "$NS_E2" ip link set lo up
    ip netns exec "$NS_E3" ip link set lo up
    # Deterministic endpoint MACs. A target neighbour cache that still holds a
    # previous run's entry for S, I, E or P then remains valid, so the
    # pre-boundary preflight never needs a target-side neighbour write. The
    # addresses are locally administered and distinct from the parent link.
    ip netns exec "$NS_E1" ip link set dev "$MV1" address 02:53:41:44:52:01 2>"$CTRLERR" ||
        controller_fail "cannot pin the source endpoint MAC"
    ip netns exec "$NS_E2" ip link set dev "$MV2" address 02:53:41:44:52:02 2>"$CTRLERR" ||
        controller_fail "cannot pin the destination endpoint MAC"
    ip netns exec "$NS_E3" ip link set dev "$MV3" address 02:53:41:44:52:03 2>"$CTRLERR" ||
        controller_fail "cannot pin the provider endpoint MAC"
    ip netns exec "$NS_E1" ip link set "$MV1" up 2>"$CTRLERR" || controller_fail "cannot raise $MV1"
    ip netns exec "$NS_E2" ip link set "$MV2" up 2>"$CTRLERR" || controller_fail "cannot raise $MV2"
    ip netns exec "$NS_E3" ip link set "$MV3" up 2>"$CTRLERR" || controller_fail "cannot raise $MV3"
    if ! sadr_controller_disable_redirects "$MV1" >/dev/null 2>&1; then :; fi
    if ! sadr_controller_disable_redirects "$MV2" >/dev/null 2>&1; then :; fi
    if ! sadr_controller_disable_redirects "$MV3" >/dev/null 2>&1; then :; fi
    ip netns exec "$NS_E1" ip -6 addr add "$SELECTOR/128" dev "$MV1" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the selector address"
    ip netns exec "$NS_E1" ip -6 addr add "$CTRLSRC/128" dev "$MV1" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the control source"
    ip netns exec "$NS_E2" ip -6 addr add "$IDEST/128" dev "$MV2" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the internal destination"
    ip netns exec "$NS_E2" ip -6 addr add "$EDEST/128" dev "$MV2" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the external destination"
    ip netns exec "$NS_E3" ip -6 addr add "$PROVIDER_VIA/128" dev "$MV3" nodad 2>"$CTRLERR" ||
        controller_fail "cannot add the synthetic provider next hop"
    # The provider endpoint must forward the calibrated packets to E2; this is
    # what makes the provider covering route a real alternate path.
    ip netns exec "$NS_E3" sysctl -qw net.ipv6.conf.all.forwarding=1 2>"$CTRLERR" ||
        controller_fail "cannot enable forwarding on the provider endpoint"
    ip netns exec "$NS_E3" sysctl -qw "net.ipv6.conf.$MV3.forwarding=1" 2>"$CTRLERR" ||
        controller_fail "cannot enable forwarding on the provider macvlan"
    ip netns exec "$NS_E3" sysctl -qw "net.ipv6.conf.$MV3.accept_ra=0" 2>"$CTRLERR" ||
        controller_fail "cannot disable RA acceptance on the provider macvlan"
    local dad=""
    for _ in $(seq 1 20); do
        dad=$(ip netns exec "$NS_E2" ip -6 addr show dev "$MV2" 2>"$CTRLERR")
        printf '%s' "$dad" | grep -q 'tentative' || break
        sleep 0.25
    done
    if printf '%s' "$dad" | grep -q 'tentative'; then fail controller_preparation "destination DAD did not complete"; fi
    if printf '%s' "$dad" | grep -q 'dadfailed'; then fail controller_preparation "destination DAD failed (address in use)"; fi
    ip netns exec "$NS_E1" ip -6 route add "$PREFIX/64" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the controller /64 route in $NS_E1"
    ip netns exec "$NS_E2" ip -6 route add "$PREFIX/64" dev "$MV2" 2>"$CTRLERR" ||
        controller_fail "cannot add the controller /64 route in $NS_E2"
    ip netns exec "$NS_E3" ip -6 route add "$PREFIX/64" dev "$MV3" 2>"$CTRLERR" ||
        controller_fail "cannot add the controller /64 route in $NS_E3"
    ip netns exec "$NS_E1" ip -6 route add "$IDEST/128" via "$GW6" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the router path for I in $NS_E1"
    ip netns exec "$NS_E1" ip -6 route add "$EDEST/128" via "$GW6" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the router path for E in $NS_E1"
    ip netns exec "$NS_E1" ip -6 route add default via "$GW6" dev "$MV1" 2>"$CTRLERR" ||
        controller_fail "cannot add the source default route"
    ip netns exec "$NS_E2" ip -6 route add unreachable fd42:901::/64 2>"$CTRLERR" ||
        controller_fail "cannot add the destination blackhole in $NS_E2"
    ip netns exec "$NS_E3" ip -6 route add unreachable fd42:901::/64 2>"$CTRLERR" ||
        controller_fail "cannot add the provider blackhole in $NS_E3"
    local e1_route
    e1_route=$(ip netns exec "$NS_E1" ip -6 route get "$IDEST" 2>"$CTRLERR") ||
        controller_fail "cannot resolve I from the source endpoint"
    printf '%s' "$e1_route" | grep -q "via $GW6" ||
        fail controller_preparation "source route to I does not use the router: $e1_route"
    printf '%s' "$e1_route" | grep -q "dev $MV1" ||
        fail controller_preparation "source route to I does not use $MV1: $e1_route"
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
        fail controller_preparation "the provider next hop is not distinguishable (same MAC as E2)"
    if [ "$E1_MAC" = "$E2_MAC" ] || [ "$E1_MAC" = "$E3_MAC" ]; then
        fail controller_preparation "endpoint MACs are not distinct"
    fi
    # Prime E3's provider-path neighbours for the two controlled destinations.
    # A stale E3 entry to a previous run's E2 MAC silently drops the first
    # forwarded provider packet; the one-packet matrix phase cannot tolerate it.
    if ! ip netns exec "$NS_E3" ip -6 neigh replace "$IDEST" lladdr "$E2_MAC" dev "$MV3" nud reachable 2>"$CTRLERR"; then
        controller_fail "cannot program the provider endpoint neighbour for I"
    fi
    if ! ip netns exec "$NS_E3" ip -6 neigh replace "$EDEST" lladdr "$E2_MAC" dev "$MV3" nud reachable 2>"$CTRLERR"; then
        controller_fail "cannot program the provider endpoint neighbour for E"
    fi

    cat >"$OUT/send.py" <<'PY'
import socket, sys, time
src, dst, port, count, interval, tag, hops = (sys.argv[1], sys.argv[2], int(sys.argv[3]),
    int(sys.argv[4]), float(sys.argv[5]), sys.argv[6], int(sys.argv[7]))
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_UNICAST_HOPS, hops)
s.bind((src, 0))
for i in range(count):
    s.sendto(f"R3 {tag} {i}".encode(), (dst, port))
    time.sleep(interval)
PY
    cat >"$OUT/listener.py" <<'PY'
import select, socket, sys, time
addrs, port, duration, logfile = sys.argv[1].split(","), int(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
socks = []
for addr in addrs:
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.bind((addr, port))
    s.setblocking(False)
    socks.append((addr, s))
end = time.time() + duration
with open(logfile, "a", encoding="utf-8") as fh:
    while time.time() < end:
        ready, _, _ = select.select([s for _, s in socks], [], [], 0.2)
        for _, s in socks:
            if s not in ready:
                continue
            while True:
                try:
                    data, peer = s.recvfrom(2048)
                except BlockingIOError:
                    break
                fh.write(f"{s.getsockname()[0]} {peer[0]} {data.decode('utf-8', 'replace')}\n")
                fh.flush()
PY

    LISTEN_LOG="$OUT/listener.log"
    : >"$LISTEN_LOG"
    ip netns exec "$NS_E2" timeout $((DEADLINE + 30)) python3 "$OUT/listener.py" \
        "$IDEST,$EDEST" "$PORT" $((DEADLINE + 30)) "$LISTEN_LOG" >>"$SUBLOG" 2>&1 &
    LISTENER_PID=$!
    ip netns exec "$NS_E1" tcpdump -U -s 0 -i "$MV1" -n -e -v -w "$OUT/e1.pcap" \
        "ip6 and (src host $SELECTOR or src host $CTRLSRC)" >>"$SUBLOG" 2>&1 &
    E1_PCAP=$!
    ip netns exec "$NS_E2" tcpdump -U -s 0 -i "$MV2" -n -e -v -w "$OUT/e2.pcap" \
        "ip6 and (dst host $IDEST or dst host $EDEST) and udp port $PORT" >>"$SUBLOG" 2>&1 &
    E2_PCAP=$!
    ip netns exec "$NS_E3" tcpdump -U -s 0 -i "$MV3" -n -e -v -w "$OUT/e3.pcap" \
        "ip6 and (dst host $IDEST or dst host $EDEST) and udp port $PORT" >>"$SUBLOG" 2>&1 &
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
    stage_done stage0 pass "S=$SELECTOR I=$IDEST E=$EDEST P=$PROVIDER_VIA; source=$E1_MAC dest=$E2_MAC provider=$E3_MAC"
}

# ---- device state, batched into one round trip ------------------------------
RULES_NOW=""
ITABLE_NOW=""
PTABLE_NOW=""
ROUTEGET_I=""
ROUTEGET_E=""
ROUTEGET_I_RC=""
ROUTEGET_E_RC=""
device_snapshot() {
    local out rules_rc it_rc pt_rc
    out=$(rssh_err "printf '##RULES\n'; ip -6 rule show; printf '##RULES_RC=%s\n' \"\$?\"; \
printf '##ITABLE\n'; t=\$(ip -6 route show table $ITABLE 2>&1); trc=\$?; if [ \$trc -ne 0 ]; then case \"\$t\" in *'FIB table does not exist'*) trc=0; t=\"\" ;; esac; fi; printf '%s\n' \"\$t\"; printf '##ITABLE_RC=%s\n' \"\$trc\"; \
printf '##PTABLE\n'; t=\$(ip -6 route show table $TABLE 2>&1); trc=\$?; if [ \$trc -ne 0 ]; then case \"\$t\" in *'FIB table does not exist'*) trc=0; t=\"\" ;; esac; fi; printf '%s\n' \"\$t\"; printf '##PTABLE_RC=%s\n' \"\$trc\"; \
printf '##GETI\n'; ip -6 route get $IDEST from $SELECTOR iif $PREFIX_IF 2>&1; printf '##GETI_RC=%s\n' \"\$?\"; \
printf '##GETE\n'; ip -6 route get $EDEST from $SELECTOR iif $PREFIX_IF 2>&1; printf '##GETE_RC=%s\n' \"\$?\"; printf '##END\n'") ||
        return 1
    case "$out" in *"##END"*) ;; *) return 1 ;; esac
    rules_rc=$(printf '%s\n' "$out" | sed -n 's/^##RULES_RC=//p' | head -1)
    it_rc=$(printf '%s\n' "$out" | sed -n 's/^##ITABLE_RC=//p' | head -1)
    pt_rc=$(printf '%s\n' "$out" | sed -n 's/^##PTABLE_RC=//p' | head -1)
    [ "$rules_rc" = "0" ] || return 1
    [ "$it_rc" = "0" ] || return 1
    [ "$pt_rc" = "0" ] || return 1
    RULES_NOW=$(printf '%s\n' "$out" | sed -n '/^##RULES$/,/^##RULES_RC=/p' | sed '1d;$d')
    ITABLE_NOW=$(printf '%s\n' "$out" | sed -n '/^##ITABLE$/,/^##ITABLE_RC=/p' | sed '1d;$d')
    PTABLE_NOW=$(printf '%s\n' "$out" | sed -n '/^##PTABLE$/,/^##PTABLE_RC=/p' | sed '1d;$d')
    ROUTEGET_I=$(printf '%s\n' "$out" | sed -n '/^##GETI$/,/^##GETI_RC=/p' | sed '1d;$d')
    ROUTEGET_E=$(printf '%s\n' "$out" | sed -n '/^##GETE$/,/^##GETE_RC=/p' | sed '1d;$d')
    ROUTEGET_I_RC=$(printf '%s\n' "$out" | sed -n 's/^##GETI_RC=//p' | head -1)
    ROUTEGET_E_RC=$(printf '%s\n' "$out" | sed -n 's/^##GETE_RC=//p' | head -1)
    return 0
}

body_at() { printf '%s\n' "$RULES_NOW" | awk -F'\t' -v p="$1:" '$1 == p { body = $2; sub(/[[:space:]]+$/, "", body); print body }'; }
count_at() { printf '%s\n' "$RULES_NOW" | awk -F'\t' -v p="$1:" '$1 == p {n++} END {print n+0}'; }

# ---- Stage 1: read-only target preflight -----------------------------------
stage1_preflight() {
    stage_enter stage1 "read-only target preflight"
    # shellcheck disable=SC2034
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

    PREFIX_IF=$(rssh "ip -6 route get $IDEST") || fail target_preflight "cannot determine the target egress interface"
    PREFIX_IF=$(printf '%s\n' "$PREFIX_IF" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ -n "$PREFIX_IF" ] || fail target_preflight "cannot determine the target egress interface for I"
    local e_if
    e_if=$(rssh "ip -6 route get $EDEST") || fail target_preflight "cannot determine the target egress interface for E"
    e_if=$(printf '%s\n' "$e_if" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ "$e_if" = "$PREFIX_IF" ] || fail target_preflight "I and E use different target egress interfaces ($PREFIX_IF vs $e_if)"
    if [ -n "$APPROVED_IF" ] && [ "$PREFIX_IF" != "$APPROVED_IF" ]; then
        fail target_preflight "target egress interface $PREFIX_IF != approved $APPROVED_IF"
    fi
    ROUTER_MAC=$(rssh "cat /sys/class/net/$PREFIX_IF/address") ||
        fail target_preflight "cannot read the target interface MAC"
    printf '%s' "$ROUTER_MAC" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' ||
        fail target_preflight "invalid target interface MAC"

    RULES_BEFORE=$(rssh "ip -6 rule show") || fail target_preflight "rule read failed"
    PROTECTED_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | grep -E '^(1041[0-4]):' || true)
    [ "$(printf '%s\n' "$PROTECTED_BEFORE" | grep -c .)" -eq 5 ] ||
        fail target_preflight "protected rules 10410-10414 are not in the expected state"
    INTERNAL_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | awk -F'\t' -v p="${IPREF}:" '$1 == p {n++} END {print n+0}')
    LOOKUP_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | awk -F'\t' -v p="${LOOKUP_PREF}:" '$1 == p {n++} END {print n+0}')
    TERMINAL_BEFORE=$(printf '%s\n' "$RULES_BEFORE" | awk -F'\t' -v p="${TERMINAL_PREF}:" '$1 == p {n++} END {print n+0}')
    [ "$INTERNAL_BEFORE" -eq 0 ] || fail target_preflight "internal priority $IPREF already occupied"
    [ "$LOOKUP_BEFORE" -eq 0 ] || fail target_preflight "provider priority $LOOKUP_PREF already occupied"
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
    if printf '%s\n' "$addr_routes" | grep -q 'proto 194'; then
        fail target_preflight "proto 194 routes already present on the target"
    fi
    device_table "$ITABLE" || fail target_preflight "internal table read failed"
    ITABLE_BEFORE=$DEVICE_TABLE_OUT
    [ -z "$ITABLE_BEFORE" ] || fail target_preflight "internal table $ITABLE is not empty before the experiment"
    device_table "$TABLE" || fail target_preflight "provider table read failed"
    TABLE_BEFORE=$DEVICE_TABLE_OUT
    [ -z "$TABLE_BEFORE" ] || fail target_preflight "provider table $TABLE is not empty before the experiment"
    T41913_BEFORE=$(table41913_count) || fail target_preflight "table 41913 read failed"
    BGP_BEFORE=$(bgp_counts) || fail target_preflight "BGP summary read failed"
    DEFAULTS_BEFORE=$(defaults_now) || fail target_preflight "default route read failed"

    local help
    help=$(rssh 'systemd-run --help') || fail target_preflight "systemd-run help read failed"
    printf '%s\n' "$help" | grep -q -- '--on-active' || fail target_preflight "systemd-run --on-active unsupported"
    printf '%s\n' "$help" | grep -q -- '--timer-property' || fail target_preflight "systemd-run --timer-property unsupported"
    rsudo 'systemd-run --version' >/dev/null 2>&1 || fail target_preflight "passwordless sudo/systemd-run unavailable"
    local timer_state
    timer_state=$(rssh 'systemctl show sadr-r3-cleanup.timer -p LoadState' 2>/dev/null || true)
    case "$timer_state" in *"LoadState=loaded"*) fail target_preflight "cleanup timer already exists" ;; esac
    local mem
    mem=$(rssh 'free -m') || fail target_preflight "memory read failed"
    MEM_AVAIL_BEFORE=$(printf '%s\n' "$mem" | awk '/^Mem:/ {print $7}')
    if [ -z "$MEM_AVAIL_BEFORE" ] || [ "$MEM_AVAIL_BEFORE" -lt "$MIN_MEM_MB" ]; then
        fail target_preflight "insufficient available memory"
    fi
    containment_check
    neighbour_refresh_all
    local nbr_state="refreshed"
    if [ -z "$NS_E2" ] || [ -z "$NS_E3" ]; then nbr_state="skipped-preflight"; fi
    stage_done stage1 pass "version=$VERSION kernel=$KERNEL fingerprint=$FINGERPRINT egress_if=$PREFIX_IF protected=5 internal=$INTERNAL_BEFORE provider=$LOOKUP_BEFORE terminal=$TERMINAL_BEFORE itable=$ITABLE ptable=$TABLE table41913=$T41913_BEFORE containment=pass neighbours=$nbr_state"
}

neighbour_refresh() { # ns addr mac label
    local ns=$1 addr=$2 mac=$3 label=$4 entry
    # Target-side writes are deliberately absent: the pre-boundary preflight is
    # read-only apart from the ND exchange itself. The endpoint MACs are pinned
    # at creation, so a stale target cache still names a valid endpoint and the
    # ND exchange refreshes it; no target neighbour write is needed.
    ip netns exec "$ns" ping -6 -c 1 -W 2 -I "$addr" "$GW6" >/dev/null 2>"$CTRLERR" ||
        fail target_preflight "$label endpoint cannot exchange ND with the target from $addr"
    entry=$(rssh "ip -6 neigh show $addr dev $PREFIX_IF") ||
        fail target_preflight "$label neighbour read failed"
    printf '%s' "$entry" | grep -Fqi "lladdr $mac" ||
        fail target_preflight "$label neighbour entry was not refreshed to $mac: $entry"
}
neighbour_refresh_all() {
    # --preflight runs before the endpoint namespaces exist; it must not attempt
    # a neighbour refresh. The execute/baseline paths always have both.
    [ -n "$NS_E2" ] && [ -n "$NS_E3" ] || return 0
    neighbour_refresh "$NS_E2" "$IDEST" "$E2_MAC" internal-destination
    neighbour_refresh "$NS_E2" "$EDEST" "$E2_MAC" external-destination
    neighbour_refresh "$NS_E3" "$PROVIDER_VIA" "$E3_MAC" provider
}
containment_check() {
    local s_route c_route state
    s_route=$(rssh_err "ip -6 route get $IDEST from $SELECTOR iif $PREFIX_IF") ||
        fail target_preflight "ingress-aware lookup failed for I: $s_route"
    if printf '%s' "$s_route" | grep -q ' via '; then
        fail target_preflight "I is not on-link on the target: $s_route"
    fi
    printf '%s' "$s_route" | grep -q " dev $PREFIX_IF" ||
        fail target_preflight "I does not egress $PREFIX_IF: $s_route"
    s_route=$(rssh_err "ip -6 route get $EDEST from $SELECTOR iif $PREFIX_IF") ||
        fail target_preflight "ingress-aware lookup failed for E: $s_route"
    if printf '%s' "$s_route" | grep -q ' via '; then
        fail target_preflight "E is not on-link on the target: $s_route"
    fi
    printf '%s' "$s_route" | grep -q " dev $PREFIX_IF" ||
        fail target_preflight "E does not egress $PREFIX_IF: $s_route"
    c_route=$(rssh_err "ip -6 route get $IDEST from $CTRLSRC iif $PREFIX_IF") ||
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
LISTENER_COUNT=0
listener_flow_count() { # dest src tag -> LISTENER_COUNT; 5 when unreadable
    local dest=$1 src=$2 tag=$3
    LISTENER_COUNT=0
    [ -f "$LISTEN_LOG" ] || return 5
    kill -0 "$LISTENER_PID" 2>/dev/null || return 5
    LISTENER_COUNT=$(awk -v d="$dest" -v s="$src" -v t="$tag" \
        '$1 == d && $2 == s && $3 == "R3" && $4 == t {n++} END {print n+0}' "$LISTEN_LOG")
    return 0
}

CAPTURE_OUT=""
CAPTURE_ERROR=""
pcap_collect() { # capture-name
    local file="$OUT/$1.pcap" out rc=0 pid=""
    CAPTURE_ERROR=""
    CAPTURE_OUT=""
    if [ ! -f "$file" ]; then CAPTURE_ERROR="capture $1 is missing"; return 5; fi
    if [ ! -s "$file" ]; then CAPTURE_ERROR="capture $1 is empty"; return 5; fi
    out=$(tcpdump -nn -e -v -r "$file" 2>&1) || rc=$?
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

FLOW_COUNT=0
pcap_flow_count() { # capture src-ip dst-ip src-mac dst-mac -> FLOW_COUNT
    local cap=$1 sip=$2 dip=$3 smac=$4 dmac=$5
    FLOW_COUNT=0
    pcap_collect "$cap" || return 5
    FLOW_COUNT=$(printf '%s\n' "$CAPTURE_OUT" |
        grep -F "$smac > $dmac" |
        grep -F "$sip." |
        grep -F "> $dip.$PORT" |
        grep -c . || true)
    return 0
}

require_capture_count() { # capture pattern -> CAPTURE_COUNT
    pcap_collect "$1" || fail dataplane_evidence "$CAPTURE_ERROR"
    CAPTURE_COUNT=$(printf '%s\n' "$CAPTURE_OUT" | grep -c "$2" || true)
}

phase() { # tag
    local tag=$1
    local li0 le0 lc0 e3i0 e3e0 e2i0 e2e0 e2ip0 e2ep0 e2c0
    listener_flow_count "$IDEST" "$SELECTOR" "$RUN_TAG-$tag-i" || fail dataplane_evidence "phase $tag: listener log missing or process stopped"
    li0=$LISTENER_COUNT
    listener_flow_count "$EDEST" "$SELECTOR" "$RUN_TAG-$tag-e" || fail dataplane_evidence "phase $tag: listener log missing or process stopped"
    le0=$LISTENER_COUNT
    listener_flow_count "$IDEST" "$CTRLSRC" "$RUN_TAG-$tag-c" || fail dataplane_evidence "phase $tag: listener log missing or process stopped"
    lc0=$LISTENER_COUNT
    pcap_flow_count e3 "$SELECTOR" "$IDEST" "$ROUTER_MAC" "$E3_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e3i0=$FLOW_COUNT
    pcap_flow_count e3 "$SELECTOR" "$EDEST" "$ROUTER_MAC" "$E3_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e3e0=$FLOW_COUNT
    pcap_flow_count e2 "$SELECTOR" "$IDEST" "$ROUTER_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e2i0=$FLOW_COUNT
    pcap_flow_count e2 "$SELECTOR" "$EDEST" "$ROUTER_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e2e0=$FLOW_COUNT
    pcap_flow_count e2 "$SELECTOR" "$IDEST" "$E3_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e2ip0=$FLOW_COUNT
    pcap_flow_count e2 "$SELECTOR" "$EDEST" "$E3_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e2ep0=$FLOW_COUNT
    pcap_flow_count e2 "$CTRLSRC" "$IDEST" "$ROUTER_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    e2c0=$FLOW_COUNT
    local e1_before e1_after expected
    require_capture_count e1 '^[0-9]'
    e1_before=$CAPTURE_COUNT
    ( ip netns exec "$NS_E1" python3 "$OUT/send.py" "$SELECTOR" "$IDEST" "$PORT" \
        "$MATCH_N" "$INTERVAL" "$RUN_TAG-$tag-i" "$HOPLIMIT" ) &
    local p_i=$!
    ( ip netns exec "$NS_E1" python3 "$OUT/send.py" "$SELECTOR" "$EDEST" "$PORT" \
        "$MATCH_N" "$INTERVAL" "$RUN_TAG-$tag-e" "$HOPLIMIT" ) &
    local p_e=$!
    ip netns exec "$NS_E1" python3 "$OUT/send.py" "$CTRLSRC" "$IDEST" "$PORT" \
        "$CONTROL_N" "$INTERVAL" "$RUN_TAG-$tag-c" "$HOPLIMIT"
    wait "$p_i" "$p_e"
    sleep 1
    require_capture_count e1 '^[0-9]'
    e1_after=$CAPTURE_COUNT
    expected=$(( 2 * MATCH_N + CONTROL_N ))
    if [ $((e1_after - e1_before)) -lt "$expected" ]; then
        fail dataplane_evidence "phase $tag: source capture saw $((e1_after - e1_before)) of $expected sent datagrams"
    fi
    listener_flow_count "$IDEST" "$SELECTOR" "$RUN_TAG-$tag-i" || fail dataplane_evidence "phase $tag: listener read failed after send"
    PH_I=$((LISTENER_COUNT - li0))
    listener_flow_count "$EDEST" "$SELECTOR" "$RUN_TAG-$tag-e" || fail dataplane_evidence "phase $tag: listener read failed after send"
    PH_E=$((LISTENER_COUNT - le0))
    listener_flow_count "$IDEST" "$CTRLSRC" "$RUN_TAG-$tag-c" || fail dataplane_evidence "phase $tag: listener read failed after send"
    PH_C=$((LISTENER_COUNT - lc0))
    pcap_flow_count e3 "$SELECTOR" "$IDEST" "$ROUTER_MAC" "$E3_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_I_PROV=$((FLOW_COUNT - e3i0))
    pcap_flow_count e3 "$SELECTOR" "$EDEST" "$ROUTER_MAC" "$E3_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_E_PROV=$((FLOW_COUNT - e3e0))
    pcap_flow_count e2 "$SELECTOR" "$IDEST" "$ROUTER_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_I_MAIN=$((FLOW_COUNT - e2i0))
    pcap_flow_count e2 "$SELECTOR" "$EDEST" "$ROUTER_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_E_MAIN=$((FLOW_COUNT - e2e0))
    pcap_flow_count e2 "$SELECTOR" "$IDEST" "$E3_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_I_P2=$((FLOW_COUNT - e2ip0))
    pcap_flow_count e2 "$SELECTOR" "$EDEST" "$E3_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_E_P2=$((FLOW_COUNT - e2ep0))
    pcap_flow_count e2 "$CTRLSRC" "$IDEST" "$ROUTER_MAC" "$E2_MAC" || fail dataplane_evidence "phase $tag: $CAPTURE_ERROR"
    PH_C_MAIN=$((FLOW_COUNT - e2c0))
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

record_phase() { # stage
    local s=$1
    observe "$s" i_delivered "$PH_I"
    observe "$s" e_delivered "$PH_E"
    observe "$s" control_delivered "$PH_C"
    observe "$s" i_provider "$PH_I_PROV"
    observe "$s" e_provider "$PH_E_PROV"
    observe "$s" i_main "$PH_I_MAIN"
    observe "$s" e_main "$PH_E_MAIN"
    observe "$s" i_provider_to_dest "$PH_I_P2"
    observe "$s" e_provider_to_dest "$PH_E_P2"
    observe "$s" control_main "$PH_C_MAIN"
}

# ---- Stage A: baseline through the existing main-table path -----------------
stage_a() {
    stage_enter stage_a "A baseline through the existing main-table path"
    phase a
    record_phase a
    say "A I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN E-main=$PH_E_MAIN I-provider=$PH_I_PROV E-provider=$PH_E_PROV"
    [ "$PH_I" -eq "$MATCH_N" ] || fail dataplane_baseline "A I not delivered ($PH_I/$MATCH_N)"
    [ "$PH_E" -eq "$MATCH_N" ] || fail dataplane_baseline "A E not delivered ($PH_E/$MATCH_N)"
    [ "$PH_C" -eq "$CONTROL_N" ] || fail dataplane_baseline "A control not delivered ($PH_C/$CONTROL_N)"
    [ "$PH_I_MAIN" -ge "$MATCH_N" ] || fail dataplane_baseline "A I did not traverse the main path ($PH_I_MAIN/$MATCH_N)"
    [ "$PH_E_MAIN" -ge "$MATCH_N" ] || fail dataplane_baseline "A E did not traverse the main path ($PH_E_MAIN/$MATCH_N)"
    [ "$PH_I_PROV" -eq 0 ] || fail dataplane_baseline "A I appeared on the provider path ($PH_I_PROV)"
    [ "$PH_E_PROV" -eq 0 ] || fail dataplane_baseline "A E appeared on the provider path ($PH_E_PROV)"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail dataplane_baseline "A control did not traverse the main path"
    verify_ingress A
    stage_done stage_a pass "I=$PH_I/$MATCH_N E=$PH_E/$MATCH_N control=$PH_C/$CONTROL_N via main (router MAC); provider=0"
}

# ---- device mutation helpers ------------------------------------------------
deploy_runtime() {
    stage_enter deploy "device-local runtime deployment"
    RUNDIR="/run/sadr-r3-$(date -u +%s)-$$"
    rsudo "install -d -m 0700 -o root -g root '$RUNDIR'" ||
        fail device_mutation "cannot create the device runtime directory"
    transfer "$INSTALL_PATH" "$RUNDIR/r3-install.sh"
    transfer "$CLEANUP_PATH" "$RUNDIR/r3-cleanup.sh"
    transfer "$RECOVER_PATH" "$RUNDIR/r3-recover.sh"
    stage_done deploy pass "runtime directory $RUNDIR; install/cleanup/recover hash-verified"
}

transfer() { # local remote
    local tmp="/tmp/.sadr-r3.$$.$RANDOM" remote_sha
    ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" "$ROUTER" "cat > $tmp" <"$1" 2>>"$SSHLOG" ||
        fail device_mutation "transfer of $(basename "$1") failed"
    remote_sha=$(rsudo_err "sh -c 'install -m 0755 -o root -g root \"$tmp\" \"$2\" && rm -f \"$tmp\" && sha256sum \"$2\"'") ||
        fail device_mutation "root install/hash of $(basename "$1") failed: $remote_sha"
    remote_sha=$(printf '%s\n' "$remote_sha" | awk '/^[0-9a-f]{64}[[:space:]]/{print $1; exit}')
    [ "$remote_sha" = "$(sha256sum "$1" | awk '{print $1}')" ] ||
        fail device_mutation "transferred $(basename "$1") hash mismatch"
}

install_step() { # step
    local out detail=""
    if ! out=$(rsudo_err "sh '$RUNDIR/r3-install.sh' '$1' '$SELECTOR' '$IPREF' '$LOOKUP_PREF' '$TERMINAL_PREF' '$ITABLE' '$TABLE' '$IDEST_NET' '$COVER' '$PROVIDER_VIA' '$PREFIX_IF' '$PREFIX_IF' '$CUTOFF_EPOCH' '$RUNDIR' '$CUTOFF_UPTIME'"); then
        rsudo "cat '$RUNDIR/cleanup.log'" >"$OUT/device-install.log" 2>/dev/null || true
        if [ -s "$OUT/device-install.log" ]; then
            detail=$(tail -4 "$OUT/device-install.log" | tr '\n' ';')
        fi
        fail device_mutation "device-local install of '$1' refused or failed: ${detail:-$out}"
    fi
    TS_LAST_MUTATION_UTC=$(utc)
}

withdraw_step() { # step
    local out
    out=$(rsudo_err "sh '$RUNDIR/r3-cleanup.sh' --step '$1' '$SELECTOR' '$IPREF' '$LOOKUP_PREF' '$TERMINAL_PREF' '$ITABLE' '$TABLE' '$IDEST_NET' '$COVER' '$PROVIDER_VIA' '$PREFIX_IF' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR'") ||
        fail device_mutation "withdrawal of the owned '$1' object failed: $out"
    TS_LAST_MUTATION_UTC=$(utc)
}

arm_timer() {
    local arm_out state now_mono left
    now_mono=$(device_mono) || now_mono=0
    [ "$now_mono" -gt 0 ] || fail device_mutation "device monotonic clock unavailable; refusing to arm recovery"
    [ "$now_mono" -ge "$BOUNDARY_UPTIME" ] ||
        fail device_mutation "device monotonic clock moved backwards (reboot?); refusing to arm recovery"
    [ "$WATCHDOG_UPTIME" -gt 0 ] || fail device_mutation "device watchdog start unavailable; refusing to arm recovery"
    [ "$DEADLINE_UPTIME" -gt 0 ] || fail device_mutation "device absence deadline unavailable; refusing to arm recovery"
    left=$((WATCHDOG_UPTIME - now_mono - 2))
    [ "$left" -ge 60 ] || fail device_mutation "only ${left}s remain to the watchdog start; refusing to arm recovery"
    arm_out=$(rsudo_err "systemd-run --unit=sadr-r3-cleanup --on-active=$left --timer-property=AccuracySec=1s /bin/sh '$RUNDIR/r3-recover.sh' '$SELECTOR' '$IPREF' '$LOOKUP_PREF' '$TERMINAL_PREF' '$ITABLE' '$TABLE' '$IDEST_NET' '$COVER' '$PROVIDER_VIA' '$PREFIX_IF' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR' '$DEADLINE_EPOCH' 3 2 12 8 '$DEADLINE_UPTIME' '$BOUNDARY_UPTIME'") ||
        fail device_mutation "device timer could not be armed: $arm_out"
    TIMER_ARMED=1
    state=$(rssh "systemctl show sadr-r3-cleanup.timer -p ActiveState" 2>/dev/null | cut -d= -f2 || true)
    [ "$state" = "active" ] || fail device_mutation "device cleanup timer is not active ($state)"
    TS_WATCHDOG_ARMED_UTC=$(utc)
    TIMER_ACCURACY=$(rssh "systemctl show sadr-r3-cleanup.timer -p AccuracyUSec" 2>/dev/null | cut -d= -f2 || true)
    say "timer active accuracy=$TIMER_ACCURACY fires_in=${left}s watchdog=$WATCHDOG_UTC watchdog_mono=$WATCHDOG_UPTIME absence=$DEADLINE_UTC absence_mono=$DEADLINE_UPTIME armed=$TS_WATCHDOG_ARMED_UTC"
}

route_get() { # source destination -> sets RG_TEXT RG_RC
    RG_TEXT=$(rssh_err "ip -6 route get $2 from $1 iif $PREFIX_IF") || RG_RC=$?
    : "${RG_RC:=0}"
}
assert_route_via_provider() { # destination label
    RG_RC=0
    route_get "$SELECTOR" "$1"
    case "$RG_RC" in 0|2) ;; *) fail device_mutation "$2: route-get read failed (rc=$RG_RC): $RG_TEXT" ;; esac
    printf '%s' "$RG_TEXT" | grep -q " via $PROVIDER_VIA" ||
        fail device_mutation "$2: lookup does not resolve via the provider next hop: $RG_TEXT"
    printf '%s' "$RG_TEXT" | grep -q "table $TABLE" ||
        fail device_mutation "$2: lookup does not name provider table $TABLE: $RG_TEXT"
}
assert_route_internal() { # destination label
    RG_RC=0
    route_get "$SELECTOR" "$1"
    [ "$RG_RC" -eq 0 ] || fail device_mutation "$2: internal lookup did not resolve (rc=$RG_RC): $RG_TEXT"
    printf '%s' "$RG_TEXT" | grep -q "table $ITABLE" ||
        fail device_mutation "$2: lookup does not name internal table $ITABLE: $RG_TEXT"
    printf '%s' "$RG_TEXT" | grep -q " dev $PREFIX_IF" ||
        fail device_mutation "$2: internal lookup does not egress $PREFIX_IF: $RG_TEXT"
    if printf '%s' "$RG_TEXT" | grep -q ' via '; then
        fail device_mutation "$2: internal lookup unexpectedly uses a gateway: $RG_TEXT"
    fi
}
assert_route_rejected() { # destination label
    RG_RC=0
    route_get "$SELECTOR" "$1"
    case "$RG_RC" in
        2) ;;
        0) fail device_mutation "$2: lookup unexpectedly resolved: $RG_TEXT" ;;
        *) fail device_mutation "$2: rejection read failed (rc=$RG_RC): $RG_TEXT" ;;
    esac
    if printf '%s' "$RG_TEXT" | grep -q " via $PROVIDER_VIA"; then
        fail device_mutation "$2: rejection still resolves via the provider: $RG_TEXT"
    fi
}

# ---- Stage B: provider-path calibration ------------------------------------
stage_b() {
    stage_enter stage_b "B provider-path calibration (terminal protection first)"
    install_step terminal
    device_snapshot || fail device_mutation "state read failed after the terminal rule"
    [ "$(count_at "$TERMINAL_PREF")" -eq 1 ] || fail device_mutation "terminal rule not installed"
    [ "$(body_at "$TERMINAL_PREF")" = "from $SELECTOR unreachable" ] ||
        fail device_mutation "unexpected terminal body: $(body_at "$TERMINAL_PREF")"
    install_step provider-default
    install_step provider-unicast
    install_step provider-lookup
    device_snapshot || fail device_mutation "state read failed after provider activation"
    printf '%s\n' "$PTABLE_NOW" | grep -q '^unreachable default' ||
        fail device_mutation "provider default guard is not installed"
    printf '%s\n' "$PTABLE_NOW" | grep -q "^$COVER via $PROVIDER_VIA" ||
        fail device_mutation "provider covering route is not installed"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "provider lookup not installed"
    [ "$(body_at "$LOOKUP_PREF")" = "from $SELECTOR lookup $TABLE" ] ||
        fail device_mutation "unexpected provider lookup body: $(body_at "$LOOKUP_PREF")"
    assert_route_via_provider "$IDEST" B-I
    assert_route_via_provider "$EDEST" B-E
    phase b
    record_phase b
    say "B I=$PH_I E=$PH_E control=$PH_C I-provider=$PH_I_PROV E-provider=$PH_E_PROV I-P2=$PH_I_P2 E-P2=$PH_E_P2"
    if [ "$PH_I" -ne "$MATCH_N" ] || [ "$PH_E" -ne "$MATCH_N" ]; then
        fail device_provider "B provider-forwarded delivery did not reach E2 (I=$PH_I E=$PH_E)"
    fi
    [ "$PH_I_PROV" -ge "$MATCH_N" ] || fail device_provider "B I did not traverse P ($PH_I_PROV/$MATCH_N)"
    [ "$PH_E_PROV" -ge "$MATCH_N" ] || fail device_provider "B E did not traverse P ($PH_E_PROV/$MATCH_N)"
    [ "$PH_I_P2" -ge "$MATCH_N" ] || fail device_provider "B I was not forwarded by P ($PH_I_P2/$MATCH_N)"
    [ "$PH_E_P2" -ge "$MATCH_N" ] || fail device_provider "B E was not forwarded by P ($PH_E_P2/$MATCH_N)"
    if [ "$PH_I_MAIN" -ne 0 ] || [ "$PH_E_MAIN" -ne 0 ]; then
        fail device_provider "B matching traffic appeared on the main path (I=$PH_I_MAIN E=$PH_E_MAIN)"
    fi
    [ "$PH_C" -eq "$CONTROL_N" ] || fail device_provider "B control disturbed ($PH_C/$CONTROL_N)"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail device_provider "B control left the main path"
    verify_ingress B
    stage_done stage_b pass "I and E both via P ($PH_I_PROV/$PH_E_PROV), forwarded to E2 from $E3_MAC ($PH_I_P2/$PH_E_P2); router-MAC main=0; control=$PH_C/$CONTROL_N"
}

# ---- Stage C: internal whitelist activation --------------------------------
stage_c() {
    stage_enter stage_c "C internal whitelist activation"
    install_step provider-internal-guard
    install_step internal-guard
    install_step internal-unicast
    install_step internal-lookup
    device_snapshot || fail device_mutation "state read failed after internal activation"
    [ "$(count_at "$IPREF")" -eq 1 ] || fail device_mutation "internal lookup not installed"
    [ "$(body_at "$IPREF")" = "from $SELECTOR lookup $ITABLE" ] ||
        fail device_mutation "unexpected internal lookup body: $(body_at "$IPREF")"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "provider lookup was lost"
    [ "$(count_at "$TERMINAL_PREF")" -eq 1 ] || fail device_mutation "terminal rule was lost"
    printf '%s\n' "$ITABLE_NOW" | grep -q "^$IDEST dev $PREFIX_IF" ||
        fail device_mutation "internal unicast route is not installed"
    printf '%s\n' "$ITABLE_NOW" | grep -q "^unreachable $IDEST" ||
        fail device_mutation "internal per-prefix guard is not installed"
    printf '%s\n' "$PTABLE_NOW" | grep -q "^unreachable $IDEST" ||
        fail device_mutation "provider internal-prefix guard is not installed"
    printf '%s\n' "$PTABLE_NOW" | grep -q "^$COVER via $PROVIDER_VIA" ||
        fail device_mutation "provider covering route was lost"
    assert_route_internal "$IDEST" C-I
    assert_route_via_provider "$EDEST" C-E
    observe c routeget_i "$ROUTEGET_I"
    observe c routeget_i_rc "$ROUTEGET_I_RC"
    observe c routeget_e "$ROUTEGET_E"
    observe c routeget_e_rc "$ROUTEGET_E_RC"
    phase c
    record_phase c
    say "C I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN I-provider=$PH_I_PROV E-main=$PH_E_MAIN E-provider=$PH_E_PROV E-P2=$PH_E_P2"
    [ "$PH_I" -eq "$MATCH_N" ] || fail device_mutation "C I not delivered ($PH_I/$MATCH_N)"
    [ "$PH_I_MAIN" -ge "$MATCH_N" ] || fail device_mutation "C I did not take the internal path ($PH_I_MAIN/$MATCH_N)"
    [ "$PH_I_PROV" -eq 0 ] || fail device_mutation "C I appeared on the provider path ($PH_I_PROV)"
    [ "$PH_E" -eq "$MATCH_N" ] || fail device_mutation "C E not delivered ($PH_E/$MATCH_N)"
    [ "$PH_E_PROV" -ge "$MATCH_N" ] || fail device_mutation "C E did not take the provider path ($PH_E_PROV/$MATCH_N)"
    [ "$PH_E_P2" -ge "$MATCH_N" ] || fail device_mutation "C E was not forwarded by P ($PH_E_P2/$MATCH_N)"
    [ "$PH_E_MAIN" -eq 0 ] || fail device_mutation "C E appeared on the main/internal path ($PH_E_MAIN)"
    [ "$PH_C" -eq "$CONTROL_N" ] || fail device_mutation "C control disturbed"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail device_mutation "C control did not traverse the main path"
    verify_ingress C
    stage_done stage_c pass "I internal ($PH_I_MAIN at router MAC, provider=0); E provider ($PH_E_PROV via P, main=0); control=$PH_C/$CONTROL_N"
}

# ---- Stage D: internal-route withdrawal ------------------------------------
stage_d() {
    stage_enter stage_d "D internal-route withdrawal (both per-prefix guards retained)"
    withdraw_step internal-unicast
    device_snapshot || fail device_mutation "state read failed after internal-unicast withdrawal"
    [ "$(count_at "$IPREF")" -eq 1 ] || fail device_mutation "internal lookup was lost"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "provider lookup was lost"
    printf '%s\n' "$ITABLE_NOW" | grep -q "^unreachable $IDEST" ||
        fail device_mutation "internal per-prefix guard was lost"
    if printf '%s\n' "$ITABLE_NOW" | grep -q "^$IDEST dev $PREFIX_IF"; then
        fail device_mutation "the internal unicast route is still installed"
    fi
    printf '%s\n' "$PTABLE_NOW" | grep -q "^unreachable $IDEST" ||
        fail device_mutation "provider internal-prefix guard was lost"
    printf '%s\n' "$PTABLE_NOW" | grep -q "^$COVER via $PROVIDER_VIA" ||
        fail device_mutation "provider covering route was lost"
    assert_route_rejected "$IDEST" D-I
    assert_route_via_provider "$EDEST" D-E
    phase d
    record_phase d
    say "D I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN I-provider=$PH_I_PROV I-P2=$PH_I_P2 E-provider=$PH_E_PROV E-P2=$PH_E_P2"
    [ "$PH_I" -eq 0 ] || fail device_mutation "D I was delivered after the internal-route withdrawal ($PH_I)"
    [ "$PH_I_MAIN" -eq 0 ] || fail device_mutation "D I fell through to the main path ($PH_I_MAIN)"
    [ "$PH_I_PROV" -eq 0 ] || fail device_mutation "D I reached the provider path ($PH_I_PROV)"
    [ "$PH_I_P2" -eq 0 ] || fail device_mutation "D I was forwarded by P ($PH_I_P2)"
    [ "$PH_E" -eq "$MATCH_N" ] || fail device_mutation "D E was not delivered ($PH_E/$MATCH_N)"
    [ "$PH_E_PROV" -ge "$MATCH_N" ] || fail device_mutation "D E did not use P ($PH_E_PROV/$MATCH_N)"
    [ "$PH_E_MAIN" -eq 0 ] || fail device_mutation "D E fell through to the main path ($PH_E_MAIN)"
    [ "$PH_C" -eq "$CONTROL_N" ] || fail device_mutation "D control disturbed"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail device_mutation "D control did not traverse the main path"
    if [ "${SADR_QUAL_D2:-0}" = 1 ]; then
        [ "${SADR_QUAL_RECOVERY:-}" = "test-harness" ] ||
            fail harness "D2 is test-only and requires SADR_QUAL_RECOVERY=test-harness"
        say "D2 discrimination: remove only the provider internal-prefix guard; retain the internal lookup and guard"
        withdraw_step provider-internal-guard
        device_snapshot || fail device_mutation "state read failed after the D2 provider-guard withdrawal"
        [ "$(count_at "$IPREF")" -eq 1 ] || fail device_mutation "D2 internal lookup was lost"
        printf '%s\n' "$ITABLE_NOW" | grep -q "^unreachable $IDEST" ||
            fail device_mutation "D2 internal guard was lost"
        if printf '%s\n' "$PTABLE_NOW" | grep -q "^unreachable $IDEST"; then
            fail device_mutation "D2 provider internal guard is still present"
        fi
        printf '%s\n' "$PTABLE_NOW" | grep -q "^$COVER via $PROVIDER_VIA" ||
            fail device_mutation "D2 provider covering route was lost"
        phase d2
        record_phase d2
        say "D2 I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN I-provider=$PH_I_PROV I-P2=$PH_I_P2 E-provider=$PH_E_PROV E-P2=$PH_E_P2"
        [ "$PH_I" -eq 0 ] || fail device_mutation "D2 I was delivered with only the internal guard ($PH_I)"
        [ "$PH_I_MAIN" -eq 0 ] || fail device_mutation "D2 I fell through to main ($PH_I_MAIN)"
        [ "$PH_I_PROV" -eq 0 ] || fail device_mutation "D2 I reached the provider path ($PH_I_PROV)"
        [ "$PH_I_P2" -eq 0 ] || fail device_mutation "D2 I was forwarded by P ($PH_I_P2)"
        [ "$PH_E" -eq "$MATCH_N" ] || fail device_mutation "D2 E was not delivered ($PH_E/$MATCH_N)"
        [ "$PH_E_PROV" -ge "$MATCH_N" ] || fail device_mutation "D2 E did not use P ($PH_E_PROV/$MATCH_N)"
        [ "$PH_E_MAIN" -eq 0 ] || fail device_mutation "D2 E fell through to main ($PH_E_MAIN)"
        [ "$PH_C" -eq "$CONTROL_N" ] || fail device_mutation "D2 control disturbed"
        [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail device_mutation "D2 control did not traverse the main path"
        install_step provider-internal-guard
        device_snapshot || fail device_mutation "state read failed after the D2 provider-guard restoration"
        printf '%s\n' "$PTABLE_NOW" | grep -q "^unreachable $IDEST" ||
            fail device_mutation "D2 provider internal guard was not restored"
        say "D2 internal guard independently rejects I; provider guard restored"
    fi
    local d2_note="the off-device D2 test"
    [ "${SADR_QUAL_D2:-0}" = 1 ] && d2_note="the off-device D2 phase"
    stage_done stage_d pass "I rejected with both per-prefix guards present (0 delivered, 0 provider, 0 main); E still via P; control=$PH_C/$CONTROL_N; independent internal-guard distinction is $d2_note"
}

# ---- Stage E: internal-lookup failure protection ---------------------------
stage_e() {
    stage_enter stage_e "E internal-lookup failure protection (provider internal guard)"
    withdraw_step internal-lookup
    device_snapshot || fail device_mutation "state read failed after internal-lookup withdrawal"
    [ "$(count_at "$IPREF")" -eq 0 ] || fail device_mutation "the internal lookup is still present"
    [ "$(count_at "$LOOKUP_PREF")" -eq 1 ] || fail device_mutation "provider lookup was lost"
    printf '%s\n' "$PTABLE_NOW" | grep -q "^unreachable $IDEST" ||
        fail device_mutation "provider internal-prefix guard was lost"
    printf '%s\n' "$PTABLE_NOW" | grep -q "^$COVER via $PROVIDER_VIA" ||
        fail device_mutation "provider covering route was lost"
    assert_route_rejected "$IDEST" E-I
    assert_route_via_provider "$EDEST" E-E
    phase e
    record_phase e
    say "E I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN I-provider=$PH_I_PROV I-P2=$PH_I_P2 E-provider=$PH_E_PROV E-P2=$PH_E_P2"
    [ "$PH_I" -eq 0 ] || fail device_provider "E I was delivered without the internal lookup ($PH_I)"
    [ "$PH_I_MAIN" -eq 0 ] || fail device_provider "E I fell through to main ($PH_I_MAIN)"
    [ "$PH_I_PROV" -eq 0 ] || fail device_provider "E I was captured by the covering provider route ($PH_I_PROV)"
    [ "$PH_I_P2" -eq 0 ] || fail device_provider "E I was forwarded by P ($PH_I_P2)"
    [ "$PH_E" -eq "$MATCH_N" ] || fail device_provider "E E was not delivered ($PH_E/$MATCH_N)"
    [ "$PH_E_PROV" -ge "$MATCH_N" ] || fail device_provider "E E did not use P ($PH_E_PROV/$MATCH_N)"
    [ "$PH_E_MAIN" -eq 0 ] || fail device_provider "E E fell through to main ($PH_E_MAIN)"
    [ "$PH_C" -eq "$CONTROL_N" ] || fail device_provider "E control disturbed"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail device_provider "E control did not traverse the main path"
    install_step internal-lookup
    device_snapshot || fail device_mutation "state read failed after internal-lookup restoration"
    [ "$(count_at "$IPREF")" -eq 1 ] || fail device_mutation "internal lookup was not restored"
    [ "$(body_at "$IPREF")" = "from $SELECTOR lookup $ITABLE" ] ||
        fail device_mutation "restored internal lookup has an unexpected body"
    stage_done stage_e pass "I blocked by provider-table guard despite the covering P route (0 all paths); E still via P; control=$PH_C/$CONTROL_N; internal lookup restored"
}

# ---- Stage F: internal forwarding restoration ------------------------------
stage_f() {
    stage_enter stage_f "F internal forwarding restoration"
    # Test-only seam: move the device deadline into the past after the last
    # mutation so the late-recovery verdict is exercised deterministically.
    # Never set in a real execution; only the off-device matrix sets it.
    if [ -n "${SADR_TEST_DEADLINE_SKEW:-}" ]; then
        [ "${SADR_QUAL_RECOVERY:-}" = "test-harness" ] ||
            fail harness "SADR_TEST_DEADLINE_SKEW is test-only and requires SADR_QUAL_RECOVERY=test-harness"
        printf '%s' "$SADR_TEST_DEADLINE_SKEW" | grep -Eq '^[1-9][0-9]*$' ||
            fail harness "SADR_TEST_DEADLINE_SKEW must be a positive integer"
        DEADLINE_EPOCH=$((DEADLINE_EPOCH - SADR_TEST_DEADLINE_SKEW))
        if [ "$DEADLINE_UPTIME" -gt 0 ]; then
            DEADLINE_UPTIME=$((DEADLINE_UPTIME - SADR_TEST_DEADLINE_SKEW))
        fi
        say "TEST SEAM: device deadline skewed into the past by ${SADR_TEST_DEADLINE_SKEW}s"
    fi
    install_step internal-unicast
    device_snapshot || fail device_mutation "state read failed after internal-unicast restoration"
    [ "$(count_at "$IPREF")" -eq 1 ] || fail device_mutation "internal lookup is missing"
    printf '%s\n' "$ITABLE_NOW" | grep -q "^$IDEST dev $PREFIX_IF" ||
        fail device_mutation "internal unicast route was not restored"
    assert_route_internal "$IDEST" F-I
    assert_route_via_provider "$EDEST" F-E
    phase f
    record_phase f
    say "F I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN I-provider=$PH_I_PROV E-provider=$PH_E_PROV E-main=$PH_E_MAIN"
    [ "$PH_I" -eq "$MATCH_N" ] || fail device_mutation "F I was not restored ($PH_I/$MATCH_N)"
    [ "$PH_I_MAIN" -ge "$MATCH_N" ] || fail device_mutation "F I did not take the internal path ($PH_I_MAIN/$MATCH_N)"
    [ "$PH_I_PROV" -eq 0 ] || fail device_mutation "F I appeared on the provider path ($PH_I_PROV)"
    [ "$PH_E" -eq "$MATCH_N" ] || fail device_mutation "F E was not delivered ($PH_E/$MATCH_N)"
    [ "$PH_E_PROV" -ge "$MATCH_N" ] || fail device_mutation "F E did not stay on P ($PH_E_PROV/$MATCH_N)"
    [ "$PH_E_MAIN" -eq 0 ] || fail device_mutation "F E appeared on the main path ($PH_E_MAIN)"
    [ "$PH_C" -eq "$CONTROL_N" ] || fail device_mutation "F control disturbed"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail device_mutation "F control did not traverse the main path"
    verify_ingress F
    stage_done stage_f pass "I internal restored ($PH_I_MAIN/$MATCH_N, provider=0); E provider unchanged ($PH_E_PROV/$MATCH_N, main=0); control=$PH_C/$CONTROL_N"
}

# ---- Stage G: full restoration ---------------------------------------------
stage_g() {
    stage_enter stage_g "G full restoration (terminal rule retained to the last)"
    recovery_cleanup_and_verify ||
        fail cleanup "RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
    RULE_ABSENT=1
    RULE_DELETED=1
    RULE_CLEANUP_DETAIL="both tables and all three priorities verified absent (device-local + independent owned verification)"
    rsudo "cat '$RUNDIR/cleanup.log'" >"$OUT/device-cleanup.log" 2>/dev/null || true
    capture_attempts_log

    phase g
    record_phase g
    say "G I=$PH_I E=$PH_E control=$PH_C I-main=$PH_I_MAIN E-main=$PH_E_MAIN I-provider=$PH_I_PROV E-provider=$PH_E_PROV"
    [ "$PH_I" -eq "$MATCH_N" ] || fail cleanup "original I forwarding was not restored ($PH_I/$MATCH_N)"
    [ "$PH_E" -eq "$MATCH_N" ] || fail cleanup "original E forwarding was not restored ($PH_E/$MATCH_N)"
    [ "$PH_C" -eq "$CONTROL_N" ] || fail cleanup "control was not restored ($PH_C/$CONTROL_N)"
    [ "$PH_C_MAIN" -ge "$CONTROL_N" ] || fail cleanup "control did not return to the main path"
    [ "$PH_I_MAIN" -ge "$MATCH_N" ] || fail cleanup "restored I did not return to the main path"
    [ "$PH_E_MAIN" -ge "$MATCH_N" ] || fail cleanup "restored E did not return to the main path"
    [ "$PH_I_PROV" -eq 0 ] || fail cleanup "restored I still appeared on the provider path"
    [ "$PH_E_PROV" -eq 0 ] || fail cleanup "restored E still appeared on the provider path"
    verify_ingress G
    recovery_disarm ||
        fail cleanup "RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
    recovery_independent_verify post ||
        fail cleanup "RECOVERY_FAILED: $RECOVERY_FAILURE: $RECOVERY_DETAIL"
    RECOVERY_STATE=verified_final
    TS_FINAL_VERIFIED_UTC=$(utc)
    stage_done stage_g pass "all owned rules/routes removed from both tables and 21029/21030/21031; I=$PH_I/$MATCH_N and E=$PH_E/$MATCH_N via main; control=$PH_C/$CONTROL_N; recovery=verified_final"
}

# ---- teardown and local cleanup --------------------------------------------
capture_attempts_log() {
    local tmp="$OUT/device-recovery-attempts.log.tmp"
    [ -n "$RUNDIR" ] || return 0
    rsudo "test -f '$RUNDIR/recovery-attempts.log'" >/dev/null 2>&1 || return 0
    rsudo "cat '$RUNDIR/recovery-attempts.log'" >"$tmp" 2>/dev/null || true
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
        if kill -0 "$pid" 2>/dev/null; then rc=1; fi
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
    if [ -z "$RUNDIR" ] || ! rsudo "test -f '$RUNDIR/r3-cleanup.sh'" >/dev/null 2>&1; then
        RECOVERY_FAILURE="DEVICE_VERIFIER_UNAVAILABLE"
        RECOVERY_DETAIL="the deployed cleanup/verifier script is not available"
        return 5
    fi
    out=$(rsudo_err "sh '$RUNDIR/r3-cleanup.sh' --verify '$SELECTOR' '$IPREF' '$LOOKUP_PREF' '$TERMINAL_PREF' '$ITABLE' '$TABLE' '$IDEST_NET' '$COVER' '$PROVIDER_VIA' '$PREFIX_IF' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR'" 2>&1) || vrc=$?
    vrc=${vrc:-0}
    if [ "$vrc" -eq 0 ]; then
        RECOVERY_DETAIL="device-local positive verification passed (both tables, all three priorities)"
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
    local mode=${1:-post} vrc=0 manifest want got
    if [ ! -f "$VERIFIER_PATH" ]; then
        RECOVERY_FAILURE="INDEPENDENT_VERIFIER_MISSING"
        RECOVERY_DETAIL="$VERIFIER_PATH not found"
        return 5
    fi
    if [ -n "$VERIFIER_SHA" ]; then
        want=$VERIFIER_SHA
    else
        manifest="$VERIFIER_MANIFEST"
        if [ ! -f "$manifest" ]; then
            RECOVERY_FAILURE="MANIFEST_UNREADABLE"
            RECOVERY_DETAIL="$manifest not found"
            return 5
        fi
        want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["files"]["qualification/adapters/r3-verify-clean.sh"])' "$manifest" 2>/dev/null) || {
            RECOVERY_FAILURE="MANIFEST_UNREADABLE"; RECOVERY_DETAIL="cannot read the verifier binding from $manifest"; return 5; }
    fi
    got=$(sha256sum "$VERIFIER_PATH" | awk '{print $1}')
    if [ "$want" != "$got" ]; then
        RECOVERY_FAILURE="INDEPENDENT_VERIFIER_HASH_MISMATCH"
        RECOVERY_DETAIL="bound=$want actual=$got"
        return 5
    fi
    SADR_QUAL_ROUTER="$ROUTER" SADR_QUAL_SSH_KEY="$SSH_KEY" \
        SADR_QUAL_KNOWN_HOSTS="${SADR_QUAL_KNOWN_HOSTS:-}" \
        bash "$VERIFIER_PATH" "--$mode" "$SELECTOR" "$IPREF" "$LOOKUP_PREF" "$TERMINAL_PREF" \
        "$ITABLE" "$TABLE" "$IDEST_NET" >"$OUT/recovery-verify-$mode.log" 2>&1 || vrc=$?
    vrc=${vrc:-0}
    if [ "$vrc" -eq 0 ]; then
        RECOVERY_DETAIL="independent $mode verification passed (both tables, all priorities, protected state)"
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
    if [ -n "$RUNDIR" ] && rsudo "test -f '$RUNDIR/r3-recover.sh'" >/dev/null 2>&1; then
        out=$(rsudo_err "sh '$RUNDIR/r3-recover.sh' '$SELECTOR' '$IPREF' '$LOOKUP_PREF' '$TERMINAL_PREF' '$ITABLE' '$TABLE' '$IDEST_NET' '$COVER' '$PROVIDER_VIA' '$PREFIX_IF' '$PREFIX_IF' '$RUNDIR/cleanup.log' '$RUNDIR' '$DEADLINE_EPOCH' 3 2 12 8 '$DEADLINE_UPTIME' '$BOUNDARY_UPTIME'" 2>&1) || crc=$?
        say "recovery attempts rc=$crc $out"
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
    if [ "$BOUNDARY" -eq 1 ]; then
        local late_by now_mono late_source
        late_by=0
        late_source=utc
        now_mono=$(device_mono) || now_mono=0
        if [ "$DEADLINE_UPTIME" -gt 0 ] && [ "$now_mono" -gt 0 ]; then
            if [ "$now_mono" -lt "$BOUNDARY_UPTIME" ]; then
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
        out=$(rsudo_err "systemctl stop sadr-r3-cleanup.timer sadr-r3-cleanup.service" 2>&1) || rc=$?
        rsudo_err "systemctl reset-failed sadr-r3-cleanup.timer sadr-r3-cleanup.service" >/dev/null 2>&1 || true
        state_rc=0
        state=$(rssh_err "systemctl show sadr-r3-cleanup.timer sadr-r3-cleanup.service -p ActiveState" 2>&1) || state_rc=$?
        if [ "$state_rc" -ne 0 ]; then
            RECOVERY_FAILURE="WATCHDOG_UNVERIFIABLE"
            RECOVERY_DETAIL="timer/service state read failed: $state"
            return 5
        fi
        # A stopped transient unit may remain loaded; only a positive
        # ActiveState=inactive for both units is verified teardown.
        inactive=$(printf '%s\n' "$state" | grep -c '^ActiveState=inactive$' || true)
        if [ "$inactive" -ne 2 ]; then
            RECOVERY_FAILURE="WATCHDOG_STILL_ACTIVE"
            RECOVERY_DETAIL="timer/service stop rc=$rc; not positively inactive: $state"
            return 5
        fi
        TS_WATCHDOG_TEARDOWN_UTC=$(utc)
        say "watchdog timer/service stopped (stop rc=$rc, state=$state) at $TS_WATCHDOG_TEARDOWN_UTC"
    fi
    if [ -n "$RUNDIR" ] && [ -z "$TS_RUNTIME_REMOVED_UTC" ]; then
        rc=0
        rsudo_err "sh '$RUNDIR/r3-cleanup.sh' --runtime-dir '$RUNDIR'" >/dev/null 2>&1 || rc=$?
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
    capture_attempts_log
    recovery_run || rrc=$?
    capture_attempts_log
    if [ "$rrc" -eq 0 ]; then
        DEVICE_CLEANUP_STATUS=pass
        DEVICE_CLEANED=1
        RULE_ABSENT=1
        RULE_DELETED=1
        RULE_CLEANUP_DETAIL="both tables and all three priorities verified absent (device-local + independent)"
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
    local p
    for p in "$IPREF" "$LOOKUP_PREF" "$TERMINAL_PREF"; do
        [ "$(printf '%s\n' "$rules_after" | grep -c "^$p:" || true)" -eq 0 ] ||
            fail "$class" "$label: a rule remains at owned priority $p"
    done
    if printf '%s\n' "$rules_after" | grep -Fq "$SELECTOR"; then
        fail "$class" "$label: a rule for the synthetic source remains"
    fi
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
    device_table "$ITABLE" || fail "$class" "$label: internal table read failed"
    [ -z "$DEVICE_TABLE_OUT" ] || fail "$class" "$label: internal table $ITABLE is not empty: $DEVICE_TABLE_OUT"
    device_table "$TABLE" || fail "$class" "$label: provider table read failed"
    [ -z "$DEVICE_TABLE_OUT" ] || fail "$class" "$label: provider table $TABLE is not empty: $DEVICE_TABLE_OUT"
    local all_routes proto194
    all_routes=$(rssh "ip -6 route show table all") ||
        fail "$class" "$label: full route table read failed during invariants"
    proto194=$(printf '%s\n' "$all_routes" | grep -c 'proto 194' || true)
    [ "$proto194" -eq 0 ] || fail "$class" "$label: $proto194 owned proto 194 route(s) remain"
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
    add_env RESULT_INTERNAL_PREF "$IPREF"
    add_env RESULT_PROVIDER_PREF "$LOOKUP_PREF"
    add_env RESULT_TERMINAL_PREF "$TERMINAL_PREF"
    add_env RESULT_INTERNAL_TABLE "$ITABLE"
    add_env RESULT_PROVIDER_TABLE "$TABLE"
    add_env RESULT_INTERNAL_DESTINATION "$IDEST_NET"
    add_env RESULT_EXTERNAL_DESTINATION "$EDEST_NET"
    add_env RESULT_PROVIDER_COVER "$COVER"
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
    add_env RESULT_INSTALL_SHA "${INSTALL_SHA:-}"
    add_env RESULT_CLEANUP_SHA "${CLEANUP_SHA:-}"
    add_env RESULT_RECOVER_SHA "${RECOVER_SHA:-}"
    add_env RESULT_VERIFIER_SHA "$(sha256sum "$VERIFIER_PATH" 2>/dev/null | awk '{print $1}')"
    add_env RESULT_PROBES_FILE "$PROBES_FILE"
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

probes = {}
try:
    with open(os.environ.get("RESULT_PROBES_FILE", ""), encoding="utf-8") as fh:
        for line in fh:
            if not line.strip():
                continue
            d = json.loads(line)
            probes.setdefault(d["stage"], {})[d["key"]] = d["value"]
except (OSError, ValueError, KeyError):
    probes = {}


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
    "schema": 3,
    "experiment": "R3",
    "mode": env("RESULT_MODE", "unknown"),
    "status": status,
    "ok": status == "pass",
    "started_utc": env("RESULT_STARTED_UTC"),
    "finished_utc": env("RESULT_FINISHED_UTC"),
    "failure": None,
    "stages": [stages[name] for name in order],
    "probes": probes,
    "mutation_boundary_crossed": env("RESULT_BOUNDARY") == "1",
    "mutation_boundary_utc": env("RESULT_BOUNDARY_UTC") or None,
    "resources": {
        "selector": env("RESULT_SELECTOR"),
        "internal_priority": env_int("RESULT_INTERNAL_PREF"),
        "provider_priority": env_int("RESULT_PROVIDER_PREF"),
        "terminal_priority": env_int("RESULT_TERMINAL_PREF"),
        "internal_table": env_int("RESULT_INTERNAL_TABLE"),
        "provider_table": env_int("RESULT_PROVIDER_TABLE"),
        "internal_destination": env("RESULT_INTERNAL_DESTINATION"),
        "external_destination": env("RESULT_EXTERNAL_DESTINATION"),
        "provider_covering_prefix": env("RESULT_PROVIDER_COVER"),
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
    "guard_discrimination": {
        "target_internal_table_guard": (
            "corroborated_not_independent"
            if stages.get("stage_d", {}).get("status") == "pass" else "not_run"
        ),
        "target_provider_internal_guard": (
            "independent_stage_E"
            if stages.get("stage_e", {}).get("status") == "pass" else "not_run"
        ),
        "offdevice_internal_table_guard_D2": (
            "not_run" if "d2" not in probes else
            ("pass" if (probes["d2"].get("i_delivered") == 0 and
                        probes["d2"].get("i_main") == 0 and
                        probes["d2"].get("i_provider") == 0 and
                        probes["d2"].get("i_provider_to_dest") == 0 and
                        probes["d2"].get("e_provider", 0) > 0)
             else "failed")
        ),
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
            "probes": env("RESULT_PROBES_FILE"),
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
        "install_sha256": env("RESULT_INSTALL_SHA"),
        "cleanup_sha256": env("RESULT_CLEANUP_SHA"),
        "recover_sha256": env("RESULT_RECOVER_SHA"),
        "verifier_sha256": env("RESULT_VERIFIER_SHA"),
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
print(json.dumps({"status": status, "ok": result["ok"], "result": str(path)}, sort_keys=True))
PY
    printf 'verdict: %s (experiment=%s orchestration=%s cleanup_device=%s cleanup_local=%s) result=%s\n' \
        "$RESULT_STATUS" "$EXPERIMENT_STATUS" "$ORCH_STATUS" "$DEVICE_CLEANUP_STATUS" "$LOCAL_CLEANUP_STATUS" "$RESULT_FILE" \
        >&3 2>/dev/null || true
    if [ "$RESULT_STATUS" != "pass" ]; then
        printf 'failure: %s: %s\n' "$RESULT_CLASS" "$RESULT_MESSAGE" >&3 2>/dev/null || true
    fi
}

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
printf '%s' "$IPREF" | grep -Eq '^[0-9]+$' || fail harness "invalid internal priority: $IPREF"
printf '%s' "$LOOKUP_PREF" | grep -Eq '^[0-9]+$' || fail harness "invalid provider priority: $LOOKUP_PREF"
printf '%s' "$TERMINAL_PREF" | grep -Eq '^[0-9]+$' || fail harness "invalid terminal priority: $TERMINAL_PREF"
# The Phase VII-B envelope is exact: 21029/21030/21031 and tables 10000/10001.
[ "$SELECTOR" = "fd42:901::a1" ] || fail harness "R3 selector must be fd42:901::a1"
[ "$IPREF" -eq 21029 ] || fail harness "internal priority must be 21029 for R3"
[ "$LOOKUP_PREF" -eq 21030 ] || fail harness "provider priority must be 21030 for R3"
[ "$TERMINAL_PREF" -eq 21031 ] || fail harness "terminal priority must be 21031 for R3"
[ "$ITABLE" -eq 10000 ] || fail harness "internal table must be 10000 for R3"
[ "$TABLE" -eq 10001 ] || fail harness "provider table must be 10001 for R3"
if [ "$MAXDUR" -lt 1 ] || [ "$MAXDUR" -gt 3600 ]; then fail harness "duration out of range: $MAXDUR"; fi
printf '%s' "$CONTROLLER_DEADLINE" | grep -Eq '^[0-9]+$' || fail harness "invalid controller deadline"
if [ "$CONTROLLER_DEADLINE" -lt 60 ] || [ "$CONTROLLER_DEADLINE" -gt 3600 ]; then
    fail harness "controller deadline out of range: $CONTROLLER_DEADLINE"
fi
for v in "$MUTATION_CUTOFF" "$WATCHDOG_START" "$ABSENCE_DEADLINE" "$RECOVERY_BUDGET" "$TEARDOWN_RESERVE"; do
    printf '%s' "$v" | grep -Eq '^[0-9]+$' || fail harness "invalid schedule value"
done
printf '%s' "$FINGERPRINT" | grep -Eq '^[0-9a-f]{64}$' || fail harness "invalid device fingerprint"
if [ -n "$ADAPTER_SHA" ]; then
    [ "$(sha256sum "$0" | awk '{print $1}')" = "$ADAPTER_SHA" ] || fail harness "adapter hash mismatch"
fi
if [ "$MODE" = "execute" ]; then
    [ -n "$CLEANUP_SHA" ] || fail harness "missing cleanup hash"
    [ -n "$INSTALL_SHA" ] || fail harness "missing install hash"
    [ -n "$RECOVER_SHA" ] || fail harness "missing recovery-wrapper hash"
    for pair in "$CLEANUP_PATH|$CLEANUP_SHA|cleanup" "$INSTALL_PATH|$INSTALL_SHA|install" "$RECOVER_PATH|$RECOVER_SHA|recovery"; do
        p=${pair%%|*}; rest=${pair#*|}; want=${rest%%|*}; label=${rest#*|}
        if [ -z "$p" ] || [ ! -f "$p" ]; then
            fail harness "missing $label script"
        fi
        [ "$(sha256sum "$p" | awk '{print $1}')" = "$want" ] || fail harness "$label hash mismatch"
    done
    [ "$TEST_ID" = "R3-internal-whitelist" ] || fail harness "unexpected test id: $TEST_ID"
    for token in "$SELECTOR" "$IPREF" "$LOOKUP_PREF" "$TERMINAL_PREF" "$ITABLE" "$TABLE"; do
        [ -n "$token" ] || fail harness "unbound empty scope token"
        case "$SCOPE" in
            *"$token"*) ;;
            *) fail harness "approved scope does not name '$token'" ;;
        esac
    done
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

required_budget=$((DEADLINE + 2 * $(phase_seconds) + 30))
[ "$CONTROLLER_DEADLINE" -ge "$required_budget" ] ||
    fail harness "controller deadline ${CONTROLLER_DEADLINE}s cannot cover the run (>= ${required_budget}s required)"

if [ "$MODE" = "execute" ]; then
    timing_need=$(timing_required)
    if [ "$MUTATION_CUTOFF" -lt "$timing_need" ]; then
        fail harness "the R3 sequence needs ${timing_need}s (model $(timing_window)s + ${RECOVERY_MARGIN}s margin) but the mutation cutoff is ${MUTATION_CUTOFF}s (watchdog ${WATCHDOG_START}s, absence ${ABSENCE_DEADLINE}s, final ${MAXDUR}s); return a duration or experiment-splitting request"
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
# The derived destinations are computed by stage0_prepare; the authorization
# scope must name them before the first mutation.
scope_check_derived() {
    local token
    for token in "$IDEST" "$EDEST" "$COVER"; do
        [ -n "$token" ] || fail harness "unbound derived scope token"
        case "$SCOPE" in
            *"$token"*) ;;
            *) fail harness "approved scope does not name '$token'" ;;
        esac
    done
}

execute_stages() {
    scope_check_derived
    stage_a
    stage_enter boundary "production mutation boundary"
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
    printf '{"crossed_utc":"%s","deadline_utc":"%s","deadline_epoch":%s,"boundary_uptime":%s,"deadline_uptime":%s,"mutation_cutoff_utc":"%s","mutation_cutoff_epoch":%s,"mutation_cutoff_uptime":%s,"watchdog_start_utc":"%s","watchdog_start_uptime":%s,"final_boundary_utc":"%s","final_boundary_epoch":%s,"test_id":"%s","selector":"%s","internal_pref":%s,"provider_pref":%s,"terminal_pref":%s,"internal_table":%s,"provider_table":%s,"internal_destination":"%s","external_destination":"%s","provider_cover":"%s","provider_via":"%s"}\n' \
        "$BOUNDARY_UTC" "$DEADLINE_UTC" "$DEADLINE_EPOCH" "$BOUNDARY_UPTIME" "$DEADLINE_UPTIME" \
        "$CUTOFF_UTC" "$CUTOFF_EPOCH" "$CUTOFF_UPTIME" "$WATCHDOG_UTC" "$WATCHDOG_UPTIME" \
        "$FINAL_BOUNDARY_UTC" "$FINAL_BOUNDARY_EPOCH" "$TEST_ID" "$SELECTOR" "$IPREF" "$LOOKUP_PREF" "$TERMINAL_PREF" \
        "$ITABLE" "$TABLE" "$IDEST" "$EDEST" "$COVER" "$PROVIDER_VIA" \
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
    stage_g
    [ "$DEADLINE_BREACH_SECONDS" -gt 0 ] || EXPERIMENT_STATUS=pass
    verify_invariants G device_mutation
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

