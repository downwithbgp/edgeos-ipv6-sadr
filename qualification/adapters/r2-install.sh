#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Device-local, staged installation of the R2 provider-table experiment objects.
#
# Every step takes the same lock as the cleanup script, refuses to mutate after
# cleanup closed the window or after the mutation-admission cutoff, adds exactly one
# approved object, and verifies that the target rendered it as intended. When
# the caller supplies DEADLINE_UPTIME (the target monotonic clock at the
# mutation boundary plus the window), that deadline is authoritative: a
# wall-clock adjustment cannot reopen or extend the window. The UTC epoch is a
# fail-closed secondary bound and remains the audit form.
#
# The adapter drives the ordering. The safe order for first activation is:
#   terminal -> guard -> unicast -> lookup
# so the terminal RPDB guard exists before any lookup can steer traffic.
#
# Steps:
#   terminal   from <S> unreachable pref <TERMINAL_PREF>
#   guard      unreachable default metric 4096 proto 194 table <TABLE>
#   unicast    <DEST> via <VIA> dev <DEV> metric 1024 proto 194 table <TABLE>
#   lookup     from <S> lookup <TABLE> pref <LOOKUP_PREF>
#
# usage: r2-install.sh STEP SELECTOR LOOKUP_PREF TERMINAL_PREF TABLE DEST VIA DEV DEADLINE_EPOCH RUNDIR [DEADLINE_UPTIME]
# exit:  0 added and verified; 2 invalid argument or lock failure; 3 lock
#        timeout; 4 window closed; 5 admission cutoff expired; 6 add failed; 7 the
#        target did not render the object as intended (including proto 194 not
#        being retained); 8 unknown step
set -u
STEP=${1:?step required}
SELECTOR=${2:?selector required}
LOOKUP_PREF=${3:?lookup priority required}
TERMINAL_PREF=${4:?terminal priority required}
TABLE=${5:?provider table required}
DEST=${6:-}
VIA=${7:-}
DEV=${8:-}
DEADLINE=${9:?deadline epoch required}
RUNDIR=${10:?runtime directory required}
DEADLINE_UPTIME=${11:-0}
LOG="$RUNDIR/cleanup.log"
LOCK="$RUNDIR/lock"
CLOSED="$RUNDIR/closed"
IP=${SADR_IP_BIN:-ip} # test seam for off-device tests

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG"; }

printf '%s' "$DEADLINE" | grep -Eq '^[0-9]{1,12}$' || { log "install: invalid deadline epoch"; exit 2; }
printf '%s' "$DEADLINE_UPTIME" | grep -Eq '^[0-9]{1,12}$' || { log "install: invalid monotonic deadline"; exit 2; }

# Monotonic seconds from the target clock (default /proc/uptime). SADR_UPTIME_FILE
# is an off-device test seam; production always reads /proc/uptime.
uptime_seconds() {
    up_file=${SADR_UPTIME_FILE:-/proc/uptime}
    [ -r "$up_file" ] || return 1
    up_value=$(cut -d' ' -f1 "$up_file" 2>/dev/null | cut -d. -f1)
    case "$up_value" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$up_value"
}

exec 9>"$LOCK" || { log "install: cannot open lock"; exit 2; }
flock -w 10 9 || { log "install: lock timeout"; exit 3; }
if [ -e "$CLOSED" ]; then
    log "install: cleanup already closed the window; refusing mutation"
    exit 4
fi
# Admission is monotonic where the caller supplies the boundary-anchored
# deadline: a backward wall-clock step cannot reopen the window. UTC remains a
# fail-closed secondary bound and the audit form.
mono_now=""
if [ "$DEADLINE_UPTIME" -gt 0 ]; then
    mono_now=$(uptime_seconds) || mono_now=""
    if [ -z "$mono_now" ]; then
        log "install: monotonic clock unavailable; refusing mutation"
        exit 5
    fi
    if [ "$mono_now" -ge "$DEADLINE_UPTIME" ]; then
        log "install: monotonic admission cutoff expired (mono=$mono_now cutoff_mono=$DEADLINE_UPTIME); refusing mutation"
        exit 5
    fi
fi
now=$(date -u +%s)
if [ "$now" -ge "$DEADLINE" ]; then
    log "install: UTC admission cutoff expired (utc=$now cutoff_epoch=$DEADLINE); refusing mutation"
    exit 5
fi
log "install: admission mono=${mono_now:-unavailable} cutoff_mono=$DEADLINE_UPTIME utc=$now cutoff_epoch=$DEADLINE"

# add_rule TUPLE PREF EXPECTED_BODY LABEL
add_rule() {
    ar_tuple=$1
    ar_pref=$2
    ar_want=$3
    ar_label=$4
    # shellcheck disable=SC2086 # the tuple is a deliberate multi-word form
    if ! "$IP" -6 rule add $ar_tuple pref "$ar_pref" 2>>"$LOG"; then
        log "install $ar_label: add failed"
        exit 6
    fi
    ar_bodies=$("$IP" -6 rule show 2>>"$LOG") || {
        log "install $ar_label: rule read failed after add"
        exit 7
    }
    ar_count=$(printf '%s\n' "$ar_bodies" |
        awk -F'\t' -v p="$ar_pref:" '$1 == p {n++} END {print n+0}')
    if [ "$ar_count" -ne 1 ]; then
        log "install $ar_label: expected exactly 1 rule at pref=$ar_pref, found $ar_count"
        exit 7
    fi
    ar_body=$(printf '%s\n' "$ar_bodies" |
        awk -F'\t' -v p="$ar_pref:" '$1 == p { body = $2; sub(/[[:space:]]+$/, "", body); print body }')
    if [ "$ar_body" != "$ar_want" ]; then
        log "install $ar_label: unexpected body at pref=$ar_pref (got '$ar_body', want '$ar_want')"
        exit 7
    fi
    log "install $ar_label: added pref=$ar_pref body='$ar_body'"
}

# verify_route PROTO_FORM LABEL — the target must render the object as added.
verify_route() {
    vr_form=$1
    vr_label=$2
    vr_routes=$("$IP" -6 route show table "$TABLE" 2>>"$LOG") || {
        log "install $vr_label: table $TABLE read failed after add"
        exit 7
    }
    vr_line=$(printf '%s\n' "$vr_routes" | grep "$vr_form" || true)
    if [ -z "$vr_line" ]; then
        log "install $vr_label: the target does not render '$vr_form' (table $TABLE)"
        exit 7
    fi
    # The marker must be on the object we just added. A separate read of the
    # whole table would be satisfied by an earlier owned route and would accept
    # a target that silently dropped proto 194 from this one.
    if ! printf '%s\n' "$vr_line" | grep -q 'proto 194'; then
        log "install $vr_label: the target did not retain proto 194 on '$vr_line'"
        exit 7
    fi
    log "install $vr_label: verified in table $TABLE"
}

case "$STEP" in
    terminal)
        add_rule "from $SELECTOR unreachable" "$TERMINAL_PREF" \
            "from $SELECTOR unreachable" "terminal"
        ;;
    lookup)
        add_rule "from $SELECTOR lookup $TABLE" "$LOOKUP_PREF" \
            "from $SELECTOR lookup $TABLE" "lookup"
        ;;
    guard)
        [ -n "$TABLE" ] || { log "install guard: table required"; exit 8; }
        if ! "$IP" -6 route add unreachable default metric 4096 proto 194 table "$TABLE" 2>>"$LOG"; then
            log "install guard: add failed"
            exit 6
        fi
        verify_route '^unreachable default' "guard"
        ;;
    unicast)
        if [ -z "$DEST" ] || [ -z "$VIA" ] || [ -z "$DEV" ]; then
            log "install unicast: DEST, VIA and DEV are required"
            exit 8
        fi
        if ! "$IP" -6 route add "$DEST" via "$VIA" dev "$DEV" metric 1024 proto 194 \
            table "$TABLE" 2>>"$LOG"; then
            log "install unicast: add failed"
            exit 6
        fi
        verify_route "^$DEST" "unicast"
        ;;
    *)
        log "install: unknown step '$STEP'"
        exit 8
        ;;
esac

log "install: step '$STEP' complete"
exit 0
