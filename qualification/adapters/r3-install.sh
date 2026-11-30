#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Device-local, staged installation of the R3 internal-whitelist experiment objects.
#
# Every step takes the same lock as the cleanup script, refuses to mutate after
# cleanup closed the window or after the mutation-admission cutoff, adds exactly
# one approved object, and verifies that the target rendered it as intended.
# DEADLINE_UPTIME (target monotonic seconds at the boundary plus the window) is
# authoritative when supplied; UTC is the fail-closed audit form.
#
# The adapter drives the ordering. The safe order for first activation is:
#   terminal -> provider default guard -> provider covering unicast
#   -> provider lookup -> provider internal guard -> internal guard
#   -> internal unicast -> internal lookup
# so the terminal guard exists before any lookup can steer traffic, and the
# provider internal guard exists before the internal lookup is activated.
#
# usage: r3-install.sh STEP SELECTOR INTERNAL_PREF PROVIDER_PREF TERMINAL_PREF \
#            INTERNAL_TABLE PROVIDER_TABLE INTERNAL_DEST PROVIDER_COVER \
#            PROVIDER_VIA INTERNAL_DEV PROVIDER_DEV DEADLINE_EPOCH RUNDIR \
#            [DEADLINE_UPTIME]
# exit:  0 added/verified or already present exactly; 2 invalid argument/lock;
#        3 foreign object at the target priority/prefix; 4 window closed;
#        5 admission cutoff expired; 6 add failed; 7 target did not render the
#        object as intended; 8 unknown step
set -u
STEP=${1:?step required}
SELECTOR=${2:?selector required}
IPREF=${3:?internal priority required}
PPREF=${4:?provider priority required}
TPREF=${5:?terminal priority required}
ITABLE=${6:?internal table required}
PTABLE=${7:?provider table required}
IDEST=${8:?internal destination required}
COVER=${9:?provider covering prefix required}
PVIA=${10:?provider next hop required}
IDEV=${11:?internal device required}
PDEV=${12:?provider device required}
DEADLINE=${13:?deadline epoch required}
RUNDIR=${14:?runtime directory required}
DEADLINE_UPTIME=${15:-0}
LOG="$RUNDIR/cleanup.log"
LOCK="$RUNDIR/lock"
CLOSED="$RUNDIR/closed"
RUN_ROOT=${SADR_RUN_ROOT:-/run}
IP=${SADR_IP_BIN:-ip} # test seam for off-device tests

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG"; }

printf '%s' "$DEADLINE" | grep -Eq '^[0-9]{1,12}$' || { log "install: invalid deadline epoch"; exit 2; }
printf '%s' "$DEADLINE_UPTIME" | grep -Eq '^[0-9]{1,12}$' || { log "install: invalid monotonic deadline"; exit 2; }
for v in "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE"; do
    printf '%s' "$v" | grep -Eq '^[0-9]{1,5}$' || { log "install: invalid numeric parameter '$v'"; exit 2; }
done
if [ "$IPREF" -lt 1 ] || [ "$IPREF" -gt 32766 ]; then log "install: internal priority out of range"; exit 2; fi
if [ "$PPREF" -lt 1 ] || [ "$PPREF" -gt 32766 ]; then log "install: provider priority out of range"; exit 2; fi
if [ "$TPREF" -lt 1 ] || [ "$TPREF" -gt 32766 ]; then log "install: terminal priority out of range"; exit 2; fi
if [ "$IPREF" -ge "$PPREF" ] || [ "$PPREF" -ge "$TPREF" ]; then
    log "install: priorities must satisfy internal < provider < terminal"
    exit 2
fi
[ "$ITABLE" -ne "$PTABLE" ] || { log "install: internal and provider tables must differ"; exit 2; }
case "$SELECTOR" in ''|*/*) log "install: invalid selector"; exit 2 ;; esac
printf '%s' "$SELECTOR" | grep -Eq '^[0-9a-f:]+$' || { log "install: invalid selector"; exit 2; }
printf '%s' "$IDEST" | grep -Eq '^[0-9a-f:]+/128$' || { log "install: internal destination must be /128"; exit 2; }
printf '%s' "$COVER" | grep -Eq '^[0-9a-f:]+/[0-9]{1,3}$' || { log "install: invalid provider covering prefix"; exit 2; }
printf '%s' "$PVIA" | grep -Eq '^[0-9a-f:]+$' || { log "install: invalid provider next hop"; exit 2; }
printf '%s' "$IDEV" | grep -Eq '^[A-Za-z0-9_.:-]+$' || { log "install: invalid internal device"; exit 2; }
printf '%s' "$PDEV" | grep -Eq '^[A-Za-z0-9_.:-]+$' || { log "install: invalid provider device"; exit 2; }
case "$RUNDIR" in
    "$RUN_ROOT"/sadr-r3-[0-9]*-[0-9]*) ;;
    *) log "install: refusing unexpected runtime directory '$RUNDIR'"; exit 2 ;;
esac
case "$RUNDIR" in *..*) log "install: runtime directory contains '..'"; exit 2 ;; esac
[ "$(dirname "$RUNDIR")" = "$RUN_ROOT" ] || { log "install: runtime directory is not directly under $RUN_ROOT"; exit 2; }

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

norm_prefix() {
    case "$1" in
        */128) printf '%s\n' "${1%/128}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}
has_words() { printf '%s' "$1" | grep -Fq "$2"; }

rule_bodies() {
    rb_rules=$("$IP" -6 rule show 2>>"$LOG") || return 5
    [ -n "$rb_rules" ] || { log "rule table: empty output; refusing to trust it"; return 5; }
    if printf '%s\n' "$rb_rules" | awk 'NF && $0 !~ /^[0-9]+:/ { bad=1 } END { exit(bad ? 1 : 0) }'; then :; else
        log "rule table: malformed output; refusing to trust it"
        return 5
    fi
    printf '%s\n' "$rb_rules" |
        awk -F'\t' -v p="$1:" '$1 == p { body = $2; sub(/[[:space:]]+$/, "", body); print body }'
}

add_rule() { # tuple pref expected label
    ar_tuple=$1
    ar_pref=$2
    ar_want=$3
    ar_label=$4
    ar_bodies=$(rule_bodies "$ar_pref") || { log "install $ar_label: rule read failed"; exit 5; }
    ar_count=$(printf '%s\n' "$ar_bodies" | grep -c . || true)
    if [ "$ar_count" -gt 0 ]; then
        if [ "$ar_count" -eq 1 ] && [ "$ar_bodies" = "$ar_want" ]; then
            log "install $ar_label: exact rule already present at pref=$ar_pref"
            return 0
        fi
        log "install $ar_label: FOREIGN/ambiguous rule at pref=$ar_pref (body='$ar_bodies'); refusing"
        exit 3
    fi
    # shellcheck disable=SC2086 # the tuple is a deliberate multi-word form
    if ! "$IP" -6 rule add $ar_tuple pref "$ar_pref" 2>>"$LOG"; then
        log "install $ar_label: add failed"
        exit 6
    fi
    ar_bodies=$(rule_bodies "$ar_pref") || { log "install $ar_label: rule read failed after add"; exit 7; }
    ar_count=$(printf '%s\n' "$ar_bodies" | grep -c . || true)
    [ "$ar_count" -eq 1 ] ||
        { log "install $ar_label: expected exactly 1 rule at pref=$ar_pref, found $ar_count"; exit 7; }
    [ "$ar_bodies" = "$ar_want" ] ||
        { log "install $ar_label: unexpected body at pref=$ar_pref (got '$ar_bodies', want '$ar_want')"; exit 7; }
    log "install $ar_label: added pref=$ar_pref body='$ar_bodies'"
}

table_routes() { # table
    tr_out=$("$IP" -6 route show table "$1" 2>&1); tr_rc=$?
    if [ "$tr_rc" -ne 0 ]; then
        case "$tr_out" in
            *"FIB table does not exist"*) tr_out="" ;;
            *) log "install: table $1 read failed (rc=$tr_rc): $tr_out"; return 5 ;;
        esac
    fi
    if printf '%s\n' "$tr_out" | awk '
        NF && $0 !~ /^([0-9a-fA-F:]+(\/[0-9]+)?|default|unreachable|blackhole|prohibit|throw|local|broadcast|multicast|anycast|nat|nexthop)([ \t]|$)/ { bad=1 }
        END { exit(bad ? 1 : 0) }'; then :; else
        log "install: malformed table $1 output; refusing to trust it"
        return 5
    fi
    printf '%s\n' "$tr_out"
}

route_matches() { # kind line
    rm_kind=$1
    rm_line=$2
    [ -n "$rm_line" ] || return 1
    rm_words=$(printf ' %s ' "$rm_line" | tr -s ' ')
    rm_first=${rm_line%% *}
    case "$rm_kind" in
        unicast-internal)
            [ "$(norm_prefix "$rm_first")" = "$(norm_prefix "$IDEST")" ] || return 1
            has_words "$rm_words" " dev $IDEV " || return 1
            has_words "$rm_words" " metric 1024 " || return 1
            has_words "$rm_words" " proto 194 " || return 1
            case "$rm_words" in *" via "*) return 1 ;; esac
            ;;
        unicast-via)
            [ "$rm_first" = "$COVER" ] || return 1
            has_words "$rm_words" " via $PVIA " || return 1
            has_words "$rm_words" " dev $PDEV " || return 1
            has_words "$rm_words" " metric 1024 " || return 1
            has_words "$rm_words" " proto 194 " || return 1
            ;;
        guard)
            rm_second=$(printf '%s\n' "$rm_line" | awk '{print $2}')
            [ "$rm_first" = "unreachable" ] || return 1
            [ "$(norm_prefix "$rm_second")" = "$(norm_prefix "$IDEST")" ] || return 1
            has_words "$rm_words" " metric 4096 " || return 1
            has_words "$rm_words" " proto 194 " || return 1
            ;;
        default-guard)
            [ "$rm_first" = "unreachable" ] || return 1
            [ "$(printf '%s\n' "$rm_line" | awk '{print $2}')" = "default" ] || return 1
            has_words "$rm_words" " metric 4096 " || return 1
            has_words "$rm_words" " proto 194 " || return 1
            ;;
        *) return 1 ;;
    esac
    return 0
}

prefix_lines() { # table kind -> prints matching owned/foreign lines at the target prefix
    pl_table=$1
    pl_kind=$2
    pl_routes=$(table_routes "$pl_table") || return 5
    while IFS= read -r pl_line; do
        [ -n "$pl_line" ] || continue
        case "$pl_kind" in
            default-guard)
                [ "${pl_line%% *}" = "unreachable" ] || continue
                [ "$(printf '%s\n' "$pl_line" | awk '{print $2}')" = "default" ] || continue
                ;;
            guard)
                [ "${pl_line%% *}" = "unreachable" ] || continue
                [ "$(norm_prefix "$(printf '%s\n' "$pl_line" | awk '{print $2}')")" = "$(norm_prefix "$IDEST")" ] || continue
                ;;
            unicast-internal)
                [ "$(norm_prefix "${pl_line%% *}")" = "$(norm_prefix "$IDEST")" ] || continue
                ;;
            unicast-via)
                [ "${pl_line%% *}" = "$COVER" ] || continue
                ;;
            *) return 2 ;;
        esac
        printf '%s\n' "$pl_line"
    done <<EOF
$pl_routes
EOF
}

add_route() { # kind table label
    ar_kind=$1
    ar_table=$2
    ar_label=$3
    ar_existing=$(prefix_lines "$ar_table" "$ar_kind") || {
        ar_rc=$?
        [ "$ar_rc" -eq 5 ] && exit 5
        log "install $ar_label: prefix scan failed"
        exit 7
    }
    ar_count=$(printf '%s\n' "$ar_existing" | grep -c . || true)
    if [ "$ar_count" -gt 0 ]; then
        if [ "$ar_count" -eq 1 ] && route_matches "$ar_kind" "$ar_existing"; then
            log "install $ar_label: exact object already present in table $ar_table"
            return 0
        fi
        log "install $ar_label: FOREIGN/ambiguous object at the target prefix in table $ar_table: $ar_existing"
        exit 3
    fi
    case "$ar_kind" in
        default-guard)
            "$IP" -6 route add unreachable default metric 4096 proto 194 table "$ar_table" 2>>"$LOG" ||
                { log "install $ar_label: add failed"; exit 6; }
            ;;
        guard)
            "$IP" -6 route add unreachable "$IDEST" metric 4096 proto 194 table "$ar_table" 2>>"$LOG" ||
                { log "install $ar_label: add failed"; exit 6; }
            ;;
        unicast-internal)
            "$IP" -6 route add "$IDEST" dev "$IDEV" metric 1024 proto 194 table "$ar_table" 2>>"$LOG" ||
                { log "install $ar_label: add failed"; exit 6; }
            ;;
        unicast-via)
            "$IP" -6 route add "$COVER" via "$PVIA" dev "$PDEV" metric 1024 proto 194 table "$ar_table" 2>>"$LOG" ||
                { log "install $ar_label: add failed"; exit 6; }
            ;;
        *) log "install $ar_label: unknown route kind"; exit 8 ;;
    esac
    ar_after=$(prefix_lines "$ar_table" "$ar_kind") || { log "install $ar_label: verification read failed"; exit 7; }
    ar_count=$(printf '%s\n' "$ar_after" | grep -c . || true)
    if [ "$ar_count" -ne 1 ] || ! route_matches "$ar_kind" "$ar_after"; then
        log "install $ar_label: target did not render the exact owned object (got '$ar_after')"
        exit 7
    fi
    log "install $ar_label: added and verified in table $ar_table"
}

case "$STEP" in
    terminal)
        add_rule "from $SELECTOR unreachable" "$TPREF" "from $SELECTOR unreachable" "terminal"
        ;;
    provider-default)
        add_route default-guard "$PTABLE" "provider-default"
        ;;
    provider-unicast)
        add_route unicast-via "$PTABLE" "provider-unicast"
        ;;
    provider-lookup)
        add_rule "from $SELECTOR lookup $PTABLE" "$PPREF" "from $SELECTOR lookup $PTABLE" "provider-lookup"
        ;;
    provider-internal-guard)
        add_route guard "$PTABLE" "provider-internal-guard"
        ;;
    internal-guard)
        add_route guard "$ITABLE" "internal-guard"
        ;;
    internal-unicast)
        add_route unicast-internal "$ITABLE" "internal-unicast"
        ;;
    internal-lookup)
        add_rule "from $SELECTOR lookup $ITABLE" "$IPREF" "from $SELECTOR lookup $ITABLE" "internal-lookup"
        ;;
    *)
        log "install: unknown step '$STEP'"
        exit 8
        ;;
esac

log "install: step '$STEP' complete"
exit 0
