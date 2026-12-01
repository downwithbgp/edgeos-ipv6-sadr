#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Device-local cleanup and positive-absence verification for the R3
# internal-whitelist experiment.
#
# Full cleanup removes every exact owned R3 object in the reviewed order:
#
#   1. internal lookup rule      21029  from <S> lookup 10000
#   2. provider lookup rule      21030  from <S> lookup 10001
#   3. internal unicast route          <I>/128 dev <dev> in 10000
#   4. internal per-prefix guard       unreachable <I>/128 in 10000
#   5. provider internal-prefix guard  unreachable <I>/128 in 10001
#   6. provider covering unicast       <lab-prefix> via <P> in 10001
#   7. provider default guard          unreachable default in 10001
#   8. terminal guard rule       21031  from <S> unreachable        (last)
#   9. the runtime directory      (only with --runtime-dir)
#
# Guarantees:
#   * No blanket flush. Only the exact tuples above are deleted, each verified
#     absent afterwards.
#   * Foreign state is preserved. An object whose attributes do not match the
#     owned tuple exactly is refused, even at the owned priority or prefix. An
#     unreadable table is a failure, never "absent".
#   * Interruption-safe: each step is idempotent and the order is fixed.
#   * The terminal rule is removed only after both experimental lookups and all
#     experimental routes are verifiably gone.
#
# usage: r3-cleanup.sh [--verify|--step STEP] SELECTOR INTERNAL_PREF PROVIDER_PREF \
#            TERMINAL_PREF INTERNAL_TABLE PROVIDER_TABLE INTERNAL_DEST \
#            PROVIDER_COVER PROVIDER_VIA INTERNAL_DEV PROVIDER_DEV [LOG] [RUNDIR]
#        r3-cleanup.sh --runtime-dir RUNDIR
# exit:  0 every owned object absent and verified; 1 an owned object is present
#        in --verify mode; 2 lock/closed failure; 3 foreign/ambiguous object or
#        protected change; 4 deletion failed; 5 unreadable/untrusted state;
#        7 lock timeout; 8 unknown step
set -u
IP=${SADR_IP_BIN:-ip} # test seam: a fake ip can be substituted off-device
RUN_ROOT=${SADR_RUN_ROOT:-/run}

if [ "${1:-}" = "--runtime-dir" ]; then
    RUNDIR=${2:-}
    OWNER_UID=${SADR_RUNDIR_OWNER_UID:-0}
    case "$RUNDIR" in
        "$RUN_ROOT"/sadr-r3-[0-9]*-[0-9]*) ;;
        *) printf 'runtime-dir: refusing unexpected path %s\n' "$RUNDIR" >&2; exit 2 ;;
    esac
    case "$RUNDIR" in *..*) printf 'runtime-dir: refusing path with .. (%s)\n' "$RUNDIR" >&2; exit 2 ;; esac
    [ "$(dirname "$RUNDIR")" = "$RUN_ROOT" ] ||
        { printf 'runtime-dir: refusing path outside %s (%s)\n' "$RUN_ROOT" "$RUNDIR" >&2; exit 2; }
    printf '%s' "$(basename "$RUNDIR")" | grep -Eq '^sadr-r3-[0-9]+-[0-9]+$' ||
        { printf 'runtime-dir: refusing unexpected name (%s)\n' "$RUNDIR" >&2; exit 2; }
    [ -L "$RUNDIR" ] && { printf 'runtime-dir: refusing symlink (%s)\n' "$RUNDIR" >&2; exit 3; }
    if [ ! -e "$RUNDIR" ]; then
        printf 'runtime-dir: %s already absent\n' "$RUNDIR" >&2
        exit 0
    fi
    if [ ! -d "$RUNDIR" ] || [ -L "$RUNDIR" ]; then
        printf 'runtime-dir: %s is not a real directory\n' "$RUNDIR" >&2
        exit 3
    fi
    meta=$(stat -c '%u %a' "$RUNDIR" 2>/dev/null) || {
        printf 'runtime-dir: cannot stat %s\n' "$RUNDIR" >&2
        exit 3
    }
    [ "$meta" = "$OWNER_UID 700" ] || {
        printf 'runtime-dir: %s has owner/mode %s, expected %s 700\n' \
            "$RUNDIR" "$meta" "$OWNER_UID" >&2
        exit 3
    }
    find -P "$RUNDIR" -mindepth 1 -maxdepth 1 -type f -exec rm -f {} + 2>/dev/null ||
        { printf 'runtime-dir: file removal failed\n' >&2; exit 4; }
    find -P "$RUNDIR" -mindepth 1 -maxdepth 1 -type l -exec rm -f {} + 2>/dev/null ||
        { printf 'runtime-dir: symlink removal failed\n' >&2; exit 4; }
    if [ -n "$(find -P "$RUNDIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
        printf 'runtime-dir: unknown entries remain; refusing recursive deletion\n' >&2
        exit 4
    fi
    rmdir "$RUNDIR" 2>/dev/null || { printf 'runtime-dir: rmdir failed\n' >&2; exit 4; }
    [ ! -e "$RUNDIR" ] || { printf 'runtime-dir: %s still present\n' "$RUNDIR" >&2; exit 4; }
    exit 0
fi

VERIFY_ONLY=0
STEP_ONLY=""
if [ "${1:-}" = "--verify" ]; then
    VERIFY_ONLY=1
    shift
fi
if [ "${1:-}" = "--step" ]; then
    STEP_ONLY=${2:?step required}
    shift 2
    case "$STEP_ONLY" in
        internal-lookup|provider-lookup|internal-unicast|internal-guard|provider-internal-guard|provider-unicast|provider-default|terminal) ;;
        *) printf 'cleanup: unknown step %s\n' "$STEP_ONLY" >&2; exit 8 ;;
    esac
fi

SELECTOR=${1:?selector required}
IPREF=${2:?internal priority required}
PPREF=${3:?provider priority required}
TPREF=${4:?terminal priority required}
ITABLE=${5:?internal table required}
PTABLE=${6:?provider table required}
IDEST=${7:?internal destination required}
COVER=${8:?provider covering prefix required}
PVIA=${9:?provider next hop required}
IDEV=${10:?internal device required}
PDEV=${11:?provider device required}
LOG=${12:-/tmp/sadr-r3-cleanup.log}
RUNDIR=${13:-}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG"; }

for v in "$SELECTOR" "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$IDEV" "$PDEV"; do
    [ -n "$v" ] || { log "cleanup: missing required argument"; exit 2; }
done
for v in "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE"; do
    printf '%s' "$v" | grep -Eq '^[0-9]{1,5}$' || { log "cleanup: invalid numeric parameter '$v'"; exit 2; }
done
if [ "$IPREF" -ge "$PPREF" ] || [ "$PPREF" -ge "$TPREF" ]; then
    log "cleanup: priorities must satisfy internal < provider < terminal"
    exit 2
fi
[ "$ITABLE" -ne "$PTABLE" ] || { log "cleanup: internal and provider tables must differ"; exit 2; }
printf '%s' "$SELECTOR" | grep -Eq '^[0-9a-f:]+$' || { log "cleanup: invalid selector"; exit 2; }
printf '%s' "$IDEST" | grep -Eq '^[0-9a-f:]+/128$' || { log "cleanup: internal destination must be /128"; exit 2; }
printf '%s' "$COVER" | grep -Eq '^[0-9a-f:]+/[0-9]{1,3}$' || { log "cleanup: invalid covering prefix"; exit 2; }
printf '%s' "$PVIA" | grep -Eq '^[0-9a-f:]+$' || { log "cleanup: invalid provider next hop"; exit 2; }
printf '%s' "$IDEV" | grep -Eq '^[A-Za-z0-9_.:-]+$' || { log "cleanup: invalid internal device"; exit 2; }
printf '%s' "$PDEV" | grep -Eq '^[A-Za-z0-9_.:-]+$' || { log "cleanup: invalid provider device"; exit 2; }
if [ -n "$RUNDIR" ]; then
    case "$RUNDIR" in
        "$RUN_ROOT"/sadr-r3-[0-9]*-[0-9]*) ;;
        *) log "cleanup: refusing unexpected runtime directory '$RUNDIR'"; exit 2 ;;
    esac
    case "$RUNDIR" in *..*) log "cleanup: runtime directory contains '..'"; exit 2 ;; esac
fi

if [ -n "$RUNDIR" ]; then
    exec 9>"$RUNDIR/lock" || { log "cleanup: cannot open lock"; exit 2; }
    flock -w 10 9 || { log "cleanup: lock timeout"; exit 7; }
    if [ "$VERIFY_ONLY" -ne 1 ] && [ -z "$STEP_ONLY" ]; then
        : >"$RUNDIR/closed" || { log "cleanup: cannot close the window"; exit 2; }
    fi
fi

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

delete_exact_rule() { # pref expected label
    db_pref=$1
    db_want=$2
    db_label=$3
    db_bodies=$(rule_bodies "$db_pref") || {
        log "$db_label: rule table unreadable; refusing to assume absence"
        return 5
    }
    db_count=$(printf '%s\n' "$db_bodies" | grep -c . || true)
    if [ "$db_count" -eq 0 ]; then
        log "$db_label: pref=$db_pref absent"
        return 0
    fi
    if [ "$db_count" -ne 1 ]; then
        log "$db_label: pref=$db_pref has $db_count rules; refusing to guess"
        return 3
    fi
    if [ "$db_bodies" != "$db_want" ]; then
        log "$db_label: FOREIGN rule at pref=$db_pref (body='$db_bodies'); refusing to delete"
        return 3
    fi
    # shellcheck disable=SC2086 # the expected body is a deliberate multi-word tuple
    if ! "$IP" -6 rule del $db_want pref "$db_pref" 2>>"$LOG"; then
        db_bodies=$(rule_bodies "$db_pref") || {
            log "$db_label: rule read failed after a failed delete"
            return 5
        }
        if [ -z "$db_bodies" ]; then
            log "$db_label: pref=$db_pref already deleted by a concurrent cleanup"
            return 0
        fi
        log "$db_label: delete failed for pref=$db_pref"
        return 4
    fi
    db_bodies=$(rule_bodies "$db_pref") || { log "$db_label: verification read failed"; return 5; }
    if [ -n "$db_bodies" ]; then
        log "$db_label: delete verification failed: pref=$db_pref still present"
        return 5
    fi
    log "$db_label: deleted exact rule pref=$db_pref ($db_want)"
    return 0
}

table_routes() { # table
    tr_out=$("$IP" -6 route show table "$1" 2>&1); tr_rc=$?
    if [ "$tr_rc" -ne 0 ]; then
        case "$tr_out" in
            *"FIB table does not exist"*) tr_out="" ;;
            *) log "route table $1: read failed (rc=$tr_rc): $tr_out"; return 5 ;;
        esac
    fi
    if printf '%s\n' "$tr_out" | awk '
        NF && $0 !~ /^([0-9a-fA-F:]+(\/[0-9]+)?|default|unreachable|blackhole|prohibit|throw|local|broadcast|multicast|anycast|nat|nexthop)([ \t]|$)/ { bad=1 }
        END { exit(bad ? 1 : 0) }'; then :; else
        log "route table $1: malformed output; refusing to trust it"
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
            [ "$rm_first" = "unreachable" ] || return 1
            [ "$(norm_prefix "$(printf '%s\n' "$rm_line" | awk '{print $2}')")" = "$(norm_prefix "$IDEST")" ] || return 1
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

route_lines() { # table kind -> lines at the target prefix, owned or foreign
    rl_table=$1
    rl_kind=$2
    rl_routes=$(table_routes "$rl_table") || return 5
    while IFS= read -r rl_line; do
        [ -n "$rl_line" ] || continue
        rl_first=${rl_line%% *}
        case "$rl_kind" in
            default-guard)
                [ "$rl_first" = "unreachable" ] || continue
                [ "$(printf '%s\n' "$rl_line" | awk '{print $2}')" = "default" ] || continue
                ;;
            guard)
                [ "$rl_first" = "unreachable" ] || continue
                [ "$(norm_prefix "$(printf '%s\n' "$rl_line" | awk '{print $2}')")" = "$(norm_prefix "$IDEST")" ] || continue
                ;;
            unicast-internal)
                [ "$rl_first" = "unreachable" ] && continue
                [ "$(norm_prefix "$rl_first")" = "$(norm_prefix "$IDEST")" ] || continue
                ;;
            unicast-via)
                [ "$rl_first" = "unreachable" ] && continue
                [ "$rl_first" = "$COVER" ] || continue
                ;;
            *) return 2 ;;
        esac
        printf '%s\n' "$rl_line"
    done <<EOF
$rl_routes
EOF
}

delete_route() { # kind table label
    dr_kind=$1
    dr_table=$2
    dr_label=$3
    dr_lines=$(route_lines "$dr_table" "$dr_kind") || {
        dr_rc=$?
        [ "$dr_rc" -eq 5 ] && return 5
        log "$dr_label: prefix scan failed"
        return 5
    }
    dr_count=$(printf '%s\n' "$dr_lines" | grep -c . || true)
    if [ "$dr_count" -eq 0 ]; then
        log "$dr_label: absent from table $dr_table"
        return 0
    fi
    dr_owned=0
    dr_foreign=0
    while IFS= read -r dr_line; do
        [ -n "$dr_line" ] || continue
        if route_matches "$dr_kind" "$dr_line"; then
            dr_owned=1
        else
            dr_foreign=1
            log "$dr_label: FOREIGN object at the target prefix (line='$dr_line'); refusing to delete"
        fi
    done <<EOF
$dr_lines
EOF
    [ "$dr_foreign" -eq 0 ] || return 3
    [ "$dr_owned" -eq 1 ] || return 0
    # Delete the exact owned object. `ip route del unreachable <prefix>` alone
    # can delete a sibling unicast at the same prefix (observed on the target
    # kernel), so the type attributes are always part of the deletion tuple.
    case "$dr_kind" in
        default-guard) "$IP" -6 route del unreachable default metric 4096 proto 194 table "$dr_table" 2>>"$LOG" ;;
        guard) "$IP" -6 route del unreachable "$IDEST" metric 4096 proto 194 table "$dr_table" 2>>"$LOG" ;;
        unicast-internal) "$IP" -6 route del "$IDEST" dev "$IDEV" metric 1024 proto 194 table "$dr_table" 2>>"$LOG" ;;
        unicast-via) "$IP" -6 route del "$COVER" via "$PVIA" dev "$PDEV" metric 1024 proto 194 table "$dr_table" 2>>"$LOG" ;;
    esac
    dr_rc=$?
    if [ "$dr_rc" -ne 0 ]; then
        dr_after=$(route_lines "$dr_table" "$dr_kind") || {
            log "$dr_label: verification read failed after a failed delete"
            return 5
        }
        [ -z "$dr_after" ] && { log "$dr_label: already deleted concurrently"; return 0; }
        log "$dr_label: delete failed for the owned object in table $dr_table"
        return 4
    fi
    dr_after=$(route_lines "$dr_table" "$dr_kind") || {
        log "$dr_label: verification read failed"
        return 5
    }
    if [ -n "$dr_after" ]; then
        dr_foreign=0
        while IFS= read -r dr_line; do
            [ -n "$dr_line" ] || continue
            route_matches "$dr_kind" "$dr_line" || dr_foreign=1
        done <<EOF
$dr_after
EOF
        if [ "$dr_foreign" -eq 1 ]; then
            log "$dr_label: a foreign object remains at the target prefix after the owned delete"
            return 3
        fi
        log "$dr_label: delete verification failed: an owned object remains in table $dr_table"
        return 5
    fi
    log "$dr_label: deleted the owned object from table $dr_table"
    return 0
}

verify_owned_absence() {
    vo_rules=$("$IP" -6 rule show 2>>"$LOG") || { log "verify: rule read failed"; return 5; }
    [ -n "$vo_rules" ] || { log "verify: empty rule output; refusing to trust it"; return 5; }
    if printf '%s\n' "$vo_rules" | awk 'NF && $0 !~ /^[0-9]+:/ { bad=1 } END { exit(bad ? 1 : 0) }'; then :; else
        log "verify: malformed rule output; refusing to trust it"
        return 5
    fi
    for pair in "$IPREF|from $SELECTOR lookup $ITABLE" "$PPREF|from $SELECTOR lookup $PTABLE" "$TPREF|from $SELECTOR unreachable"; do
        vo_pref=${pair%%|*}
        vo_want=${pair#*|}
        vo_body=$(rule_bodies "$vo_pref") || { log "verify: rule read at pref=$vo_pref failed"; return 5; }
        [ -z "$vo_body" ] && continue
        if [ "$vo_body" = "$vo_want" ]; then
            log "verify: owned rule still present at pref=$vo_pref"
            return 1
        fi
        log "verify: foreign rule at pref=$vo_pref (body='$vo_body')"
        return 3
    done
    if printf '%s\n' "$vo_rules" | grep -Fq "$SELECTOR"; then
        log "verify: the selector appears in an unexpected RPDB rule"
        return 3
    fi
    vo_protected=$(printf '%s\n' "$vo_rules" | grep -cE '^(1041[0-4]):' || true)
    [ "$vo_protected" -eq 5 ] || { log "verify: protected rules 10410-10414 not intact (count=$vo_protected)"; return 3; }

    for vo_table in "$ITABLE" "$PTABLE"; do
        vo_routes=$(table_routes "$vo_table") || { log "verify: table $vo_table read failed"; return 5; }
        vo_owned=0
        vo_foreign=0
        while IFS= read -r vo_line; do
            [ -n "$vo_line" ] || continue
            if [ "$vo_table" = "$ITABLE" ]; then
                if route_matches unicast-internal "$vo_line" || route_matches guard "$vo_line"; then
                    vo_owned=1
                else
                    vo_foreign=1
                fi
            else
                if route_matches default-guard "$vo_line" || route_matches unicast-via "$vo_line" ||
                    route_matches guard "$vo_line"; then
                    vo_owned=1
                else
                    vo_foreign=1
                fi
            fi
        done <<EOF
$vo_routes
EOF
        if [ "$vo_foreign" -eq 1 ]; then
            log "verify: foreign route in table $vo_table"
            return 3
        fi
        if [ "$vo_owned" -eq 1 ]; then
            log "verify: owned route still present in table $vo_table"
            return 1
        fi
    done
    vo_all=$("$IP" -6 route show table all 2>>"$LOG") || {
        log "verify: full route read failed"
        return 5
    }
    if [ -n "$vo_all" ] && printf '%s\n' "$vo_all" | grep -q 'proto 194'; then
        log "verify: unexpected proto 194 route remains in a table"
        return 1
    fi
    vo_t41913=$("$IP" -6 route show table 41913 2>>"$LOG") || {
        log "verify: table 41913 read failed"
        return 5
    }
    [ "$(printf '%s\n' "$vo_t41913" | grep -c . || true)" -eq 2 ] ||
        { log "verify: table 41913 changed"; return 3; }
    log "verify: both lookup rules, terminal rule and all owned routes absent; protected state intact"
    return 0
}

if [ "$VERIFY_ONLY" -eq 1 ]; then
    verify_owned_absence
    exit $?
fi

if [ -n "$STEP_ONLY" ]; then
    case "$STEP_ONLY" in
        internal-lookup) delete_exact_rule "$IPREF" "from $SELECTOR lookup $ITABLE" "internal-lookup" ;;
        provider-lookup) delete_exact_rule "$PPREF" "from $SELECTOR lookup $PTABLE" "provider-lookup" ;;
        internal-unicast) delete_route unicast-internal "$ITABLE" "internal-unicast" ;;
        internal-guard) delete_route guard "$ITABLE" "internal-guard" ;;
        provider-internal-guard) delete_route guard "$PTABLE" "provider-internal-guard" ;;
        provider-unicast) delete_route unicast-via "$PTABLE" "provider-unicast" ;;
        provider-default) delete_route default-guard "$PTABLE" "provider-default" ;;
        terminal)
            for p in "$IPREF" "$PPREF"; do
                b=$(rule_bodies "$p") || { log "terminal: lookup state unreadable; retaining terminal"; exit 5; }
                [ -z "$b" ] || { log "terminal: a lookup rule remains at pref=$p; retaining terminal"; exit 3; }
            done
            delete_exact_rule "$TPREF" "from $SELECTOR unreachable" "terminal"
            ;;
    esac
    rc=$?
    log "cleanup --step $STEP_ONLY finished rc=$rc"
    exit "$rc"
fi

rc=0
delete_exact_rule "$IPREF" "from $SELECTOR lookup $ITABLE" "internal-lookup"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step internal-lookup failed rc=$step_rc"; rc=$step_rc; }
delete_exact_rule "$PPREF" "from $SELECTOR lookup $PTABLE" "provider-lookup"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step provider-lookup failed rc=$step_rc"; rc=$step_rc; }
delete_route unicast-internal "$ITABLE" "internal-unicast"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step internal-unicast failed rc=$step_rc"; rc=$step_rc; }
delete_route guard "$ITABLE" "internal-guard"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step internal-guard failed rc=$step_rc"; rc=$step_rc; }
delete_route guard "$PTABLE" "provider-internal-guard"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step provider-internal-guard failed rc=$step_rc"; rc=$step_rc; }
delete_route unicast-via "$PTABLE" "provider-unicast"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step provider-unicast failed rc=$step_rc"; rc=$step_rc; }
delete_route default-guard "$PTABLE" "provider-default"
step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step provider-default failed rc=$step_rc"; rc=$step_rc; }

remaining_lookup=0
for p in "$IPREF" "$PPREF"; do
    b=$(rule_bodies "$p") || { log "terminal: lookup state unreadable; retaining terminal"; rc=5; b="unreadable"; }
    [ -n "$b" ] && remaining_lookup=1
done
# The terminal guard is removed only when every experimental lookup AND both
# route tables are verifiably empty. A failed route deletion or a foreign route
# at an owned prefix must keep the terminal protection in place.
routes_remaining=0
for t in "$ITABLE" "$PTABLE"; do
    tr=$(table_routes "$t") || { log "terminal: route table $t unreadable; retaining terminal"; rc=5; routes_remaining=1; continue; }
    [ -n "$tr" ] && routes_remaining=1
done
if [ "$remaining_lookup" -ne 0 ] || [ "$routes_remaining" -ne 0 ]; then
    log "terminal: an experimental lookup or route remains; retaining the terminal guard"
    [ "$rc" -eq 0 ] && rc=3
else
    delete_exact_rule "$TPREF" "from $SELECTOR unreachable" "terminal"
    step_rc=$?; [ "$step_rc" -ne 0 ] && { log "step terminal failed rc=$step_rc"; rc=$step_rc; }
fi

verify_owned_absence
vrc=$?
if [ "$vrc" -ne 0 ]; then
    log "cleanup: final absence verification failed rc=$vrc"
    [ "$rc" -eq 0 ] && rc=$vrc
fi
log "cleanup finished rc=$rc"
exit "$rc"
