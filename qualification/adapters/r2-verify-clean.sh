#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Independent, read-only R2 recovery verification (controller side).
#
# --owned verifies the exact owned routing objects and the protected RPDB/table
#          invariants while the watchdog/runtime may still be present.
# --post   additionally requires the watchdog, runtime directory and staging
#          artifacts to be gone.
#
# A failed, empty, malformed or truncated read is never absence. Exit: 0
# verified; 1 an owned object is present; 3 foreign/protected change; 5 an
# unreadable or untrusted state.
set -euo pipefail
MODE=${1:-}
case "$MODE" in --owned|--post) ;; *) echo "usage: $0 --owned|--post" >&2; exit 2 ;; esac
SSH_OPTS=(-q -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="${SADR_QUAL_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}")
ssh "${SSH_OPTS[@]}" -i "${SADR_QUAL_SSH_KEY:-$HOME/.ssh/id_ed25519}" "$SADR_QUAL_ROUTER" "MODE='$MODE' sh -s" <<'REMOTE'
set -u
MODE=${MODE:?}
rules=$(ip -6 rule show) || { echo "verify: rule read failed" >&2; exit 5; }
[ -n "$rules" ] || { echo "verify: empty rule output" >&2; exit 5; }
printf '%s\n' "$rules" | awk 'NF && $0 !~ /^[0-9]+:/ { bad=1 } END { exit(bad ? 1 : 0) }' ||
    { echo "verify: malformed rule output" >&2; exit 5; }
lookup=$(printf '%s\n' "$rules" | awk -F'\t' '$1 == "21030:" { b=$2; sub(/[[:space:]]+$/, "", b); print b }')
terminal=$(printf '%s\n' "$rules" | awk -F'\t' '$1 == "21031:" { b=$2; sub(/[[:space:]]+$/, "", b); print b }')
[ -z "$lookup" ] || { echo "verify: owned lookup rule present" >&2; exit 1; }
[ -z "$terminal" ] || { echo "verify: owned terminal rule present" >&2; exit 1; }
if printf '%s\n' "$rules" | grep -Fq 'fd42:901::a1'; then
    echo "verify: the selector appears in an unexpected rule" >&2; exit 3
fi
protected=$(printf '%s\n' "$rules" | grep -cE '^(1041[0-4]):' || true)
[ "$protected" -eq 5 ] || { echo "verify: protected rules 10410-10414 changed" >&2; exit 3; }

table=$(ip -6 route show table 10001 2>&1); table_rc=$?
if [ "$table_rc" -ne 0 ]; then
    case "$table" in
        *"FIB table does not exist"*) table="" ;;
        *) echo "verify: table 10001 read failed" >&2; exit 5 ;;
    esac
fi
printf '%s\n' "$table" | awk '
    NF && $0 !~ /^([0-9a-fA-F:]+(\/[0-9]+)?|default|unreachable|blackhole|prohibit|throw|local|broadcast|multicast|anycast|nat|nexthop)([ \t]|$)/ { bad=1 }
    END { exit(bad ? 1 : 0) }' || { echo "verify: malformed table output" >&2; exit 5; }
if printf '%s\n' "$table" | awk '{ p=$1; sub(/\/128$/, "", p); if (p == "fd42:900::a2") found=1 } END { exit(found ? 0 : 1) }'; then
    echo "verify: owned unicast route present" >&2; exit 1
fi
if printf '%s\n' "$table" | grep -q '^unreachable default'; then
    echo "verify: owned unreachable default present" >&2; exit 1
fi
if printf '%s\n' "$table" | grep -q 'proto 194'; then
    echo "verify: unexpected proto 194 route in table 10001" >&2; exit 3
fi
t41913=$(ip -6 route show table 41913) || { echo "verify: table 41913 read failed" >&2; exit 5; }
[ "$(printf '%s\n' "$t41913" | grep -c .)" -eq 2 ] ||
    { echo "verify: table 41913 changed" >&2; exit 3; }

if [ "$MODE" = "--post" ]; then
    timer=$(systemctl show sadr-r2-cleanup.timer -p LoadState -p ActiveState 2>/dev/null) ||
        { echo "verify: watchdog state unreadable" >&2; exit 5; }
    if printf '%s\n' "$timer" | grep -qE 'LoadState=loaded|ActiveState=active'; then
        echo "verify: watchdog still loaded or active" >&2; exit 3
    fi
    rundir=$(find /run -maxdepth 1 -name 'sadr-r2-*' -print -quit 2>/dev/null) ||
        { echo "verify: runtime-directory scan failed" >&2; exit 5; }
    [ -z "$rundir" ] || { echo "verify: runtime directory present" >&2; exit 3; }
    staging=$(find /tmp -maxdepth 1 -name '.sadr-r2.*' -print -quit 2>/dev/null) ||
        { echo "verify: staging-file scan failed" >&2; exit 5; }
    [ -z "$staging" ] || { echo "verify: staging file present" >&2; exit 3; }
fi
exit 0
REMOTE
