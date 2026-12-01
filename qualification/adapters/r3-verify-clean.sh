#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Independent, read-only R3 recovery verification (controller side).
#
# --owned verifies the exact owned R3 routing objects and the protected
#          RPDB/table invariants while the watchdog/runtime may still be present.
# --post   additionally requires the watchdog, runtime directory and staging
#          artifacts to be gone.
#
# The experiment envelope is passed in (selector, three priorities, two tables,
# internal destination) and is never hard-coded: a verifier that checked a
# different envelope than the adapter installed would return a false PASS.
# Every value is validated before it is embedded in the remote command.
#
# A failed, empty, malformed or truncated read is never absence. Exit: 0
# verified; 1 an owned object is present; 3 foreign/protected change; 5 an
# unreadable or untrusted state; 2 a usage/parameter error.
set -euo pipefail
MODE=${1:-}
case "$MODE" in --owned|--post) ;; *) echo "usage: $0 --owned|--post [SELECTOR INTERNAL_PREF PROVIDER_PREF TERMINAL_PREF INTERNAL_TABLE PROVIDER_TABLE INTERNAL_DEST]" >&2; exit 2 ;; esac
SELECTOR=${2:-fd42:901::a1}
IPREF=${3:-21029}
PPREF=${4:-21030}
TPREF=${5:-21031}
ITABLE=${6:-10000}
PTABLE=${7:-10001}
IDEST=${8:-fd42:900::a2}
printf '%s' "$SELECTOR" | grep -Eq '^[0-9a-f:]{2,45}$' ||
    { echo "verify: invalid selector '$SELECTOR'" >&2; exit 2; }
for v in "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE"; do
    printf '%s' "$v" | grep -Eq '^[0-9]{1,5}$' ||
        { echo "verify: invalid numeric parameter '$v'" >&2; exit 2; }
done
if [ "$IPREF" -ge "$PPREF" ] || [ "$PPREF" -ge "$TPREF" ]; then
    echo "verify: priorities must satisfy internal < provider < terminal" >&2
    exit 2
fi
[ "$ITABLE" -ne "$PTABLE" ] ||
    { echo "verify: internal and provider tables must differ" >&2; exit 2; }
printf '%s' "$IDEST" | grep -Eq '^[0-9a-f:]{2,45}(/[0-9]{1,3})?$' ||
    { echo "verify: invalid destination '$IDEST'" >&2; exit 2; }
SSH_OPTS=(-q -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="${SADR_QUAL_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}")
ssh "${SSH_OPTS[@]}" -i "${SADR_QUAL_SSH_KEY:-$HOME/.ssh/id_ed25519}" "$SADR_QUAL_ROUTER" \
    "MODE='$MODE' SELECTOR='$SELECTOR' IPREF='$IPREF' PPREF='$PPREF' TPREF='$TPREF' ITABLE='$ITABLE' PTABLE='$PTABLE' IDEST='$IDEST' sh -s" <<'REMOTE'
set -u
MODE=${MODE:?}
SELECTOR=${SELECTOR:?}
IPREF=${IPREF:?}
PPREF=${PPREF:?}
TPREF=${TPREF:?}
ITABLE=${ITABLE:?}
PTABLE=${PTABLE:?}
IDEST=${IDEST:?}
rules=$(ip -6 rule show) || { echo "verify: rule read failed" >&2; exit 5; }
[ -n "$rules" ] || { echo "verify: empty rule output" >&2; exit 5; }
printf '%s\n' "$rules" | awk 'NF && $0 !~ /^[0-9]+:/ { bad=1 } END { exit(bad ? 1 : 0) }' ||
    { echo "verify: malformed rule output" >&2; exit 5; }
for pair in "$IPREF|from $SELECTOR lookup $ITABLE" "$PPREF|from $SELECTOR lookup $PTABLE" "$TPREF|from $SELECTOR unreachable"; do
    pref=${pair%%|*}
    want=${pair#*|}
    body=$(printf '%s\n' "$rules" | awk -F'\t' -v p="${pref}:" '$1 == p { b=$2; sub(/[[:space:]]+$/, "", b); print b }')
    [ -z "$body" ] || { echo "verify: rule present at pref $pref ($body)" >&2; exit 1; }
done
if printf '%s\n' "$rules" | grep -Fq "$SELECTOR"; then
    echo "verify: the selector appears in an unexpected rule" >&2; exit 3
fi
protected=$(printf '%s\n' "$rules" | grep -cE '^(1041[0-4]):' || true)
[ "$protected" -eq 5 ] || { echo "verify: protected rules 10410-10414 changed" >&2; exit 3; }

for table in "$ITABLE" "$PTABLE"; do
    out=$(ip -6 route show table "$table" 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then
        case "$out" in
            *"FIB table does not exist"*) out="" ;;
            *) echo "verify: table $table read failed" >&2; exit 5 ;;
        esac
    fi
    printf '%s\n' "$out" | awk '
        NF && $0 !~ /^([0-9a-fA-F:]+(\/[0-9]+)?|default|unreachable|blackhole|prohibit|throw|local|broadcast|multicast|anycast|nat|nexthop)([ \t]|$)/ { bad=1 }
        END { exit(bad ? 1 : 0) }' || { echo "verify: malformed table $table output" >&2; exit 5; }
    if [ -n "$out" ]; then
        if printf '%s\n' "$out" | grep -q 'proto 194'; then
            echo "verify: owned proto 194 route present in table $table" >&2; exit 1
        fi
        echo "verify: foreign route present in table $table" >&2; exit 3
    fi
done
all=$(ip -6 route show table all) || { echo "verify: full route read failed" >&2; exit 5; }
if printf '%s\n' "$all" | grep -q 'proto 194'; then
    echo "verify: unexpected proto 194 route remains" >&2; exit 1
fi
t41913=$(ip -6 route show table 41913) || { echo "verify: table 41913 read failed" >&2; exit 5; }
[ "$(printf '%s\n' "$t41913" | grep -c .)" -eq 2 ] ||
    { echo "verify: table 41913 changed" >&2; exit 3; }

if [ "$MODE" = "--post" ]; then
    timer=$(systemctl show sadr-r3-cleanup.timer sadr-r3-cleanup.service -p ActiveState 2>/dev/null) ||
        { echo "verify: watchdog state unreadable" >&2; exit 5; }
    inactive=$(printf '%s\n' "$timer" | grep -c '^ActiveState=inactive$' || true)
    if [ "$inactive" -ne 2 ]; then
        echo "verify: watchdog timer or service is not positively inactive" >&2
        exit 3
    fi
    rundir=$(find /run -maxdepth 1 -name 'sadr-r3-*' -print -quit 2>/dev/null) ||
        { echo "verify: runtime-directory scan failed" >&2; exit 5; }
    [ -z "$rundir" ] || { echo "verify: runtime directory present" >&2; exit 3; }
    staging=$(find /tmp -maxdepth 1 -name '.sadr-r3.*' -print -quit 2>/dev/null) ||
        { echo "verify: staging-file scan failed" >&2; exit 5; }
    [ -z "$staging" ] || { echo "verify: staging file present" >&2; exit 3; }
fi
exit 0
REMOTE
