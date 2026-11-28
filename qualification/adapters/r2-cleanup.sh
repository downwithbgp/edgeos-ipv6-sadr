#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Device-local cleanup for the R2 provider-table experiment.
#
# Removes every exact owned R2 object, in an order that keeps the terminal RPDB
# guard in place until no experimental provider lookup remains:
#
#   1. provider lookup rule   <LOOKUP>:   from <S> lookup <TABLE>
#   2. owned unicast route    <DEST> via <VIA> dev <DEV> proto 194 in <TABLE>
#   3. owned table guard      unreachable default metric 4096 proto 194 in <TABLE>
#   4. terminal guard rule    <TERMINAL>: from <S> unreachable        (last)
#   5. the runtime directory  (only with --runtime-dir)
#
# Guarantees:
#   * No blanket flush: a rule or route table is never flushed. Only the exact
#     tuples above are deleted, each verified absent afterwards.
#   * Foreign state is preserved: an object whose body or attributes do not
#     match the owned tuple exactly is refused (never deleted), even at the
#     owned priority or prefix. An unreadable table is a failure, not "absent".
#   * Interruption-safe: every step is idempotent (absent is success) and the
#     order is fixed, so re-running after an interruption at any point completes
#     the remaining deletions.
#   * Delayed mutations are prevented: with RUNDIR set the script takes the same
#     lock as the installer and writes the closed marker, so no further install
#     can occur after the cleanup boundary.
#
# usage: r2-cleanup.sh SELECTOR LOOKUP_PREF TERMINAL_PREF TABLE DEST VIA DEV [LOG] [RUNDIR]
#        r2-cleanup.sh --runtime-dir RUNDIR
# exit:  0 every owned object absent and verified; 2 lock/closed failure;
#        3 foreign or ambiguous object refused; 4 a deletion failed;
#        5 a rule/route table could not be read or verified; 7 lock timeout
set -u
IP=${SADR_IP_BIN:-ip} # test seam: a fake ip can be substituted off-device

# --- runtime-directory cleanup mode -----------------------------------------
# Removes only the uniquely identified, root-owned experimental directory,
# without following symlinks and without recursive deletion.
# Test seams: SADR_RUN_ROOT (default /run), SADR_RUNDIR_OWNER_UID (default 0).
if [ "${1:-}" = "--runtime-dir" ]; then
    RUNDIR=${2:-}
    RUN_ROOT=${SADR_RUN_ROOT:-/run}
    OWNER_UID=${SADR_RUNDIR_OWNER_UID:-0}
    case "$RUNDIR" in
        "$RUN_ROOT"/sadr-r2-[0-9]*-[0-9]*) ;;
        *) printf 'runtime-dir: refusing unexpected path %s\n' "$RUNDIR" >&2; exit 2 ;;
    esac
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

# A single owned object, for the staged experiment (stages C and D withdraw one
# route each). These run the same exact-match, foreign-refusal and verification
# logic as the full cleanup; only the step selection differs.
STEP_ONLY=""
if [ "${1:-}" = "--step" ]; then
    STEP_ONLY=${2:?step required}
    shift 2
    case "$STEP_ONLY" in
        unicast|guard) ;;
        *)
            printf 'cleanup: unknown step %s (only unicast and guard may be withdrawn individually)\n' \
                "$STEP_ONLY" >&2
            exit 8
            ;;
    esac
fi

SELECTOR=${1:?selector required}
LOOKUP_PREF=${2:?lookup priority required}
TERMINAL_PREF=${3:?terminal priority required}
TABLE=${4:?provider table required}
DEST=${5:?destination required}
VIA=${6:?provider next hop required}
DEV=${7:?provider device required}
LOG=${8:-/tmp/sadr-r2-cleanup.log}
RUNDIR=${9:-}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG"; }

# Take the same lock the installer uses so a withdrawal cannot interleave with
# an install. Only the *full* cleanup closes the device-local window: a
# single-object withdrawal (--step) is part of the staged experiment, and
# closing the window there would block the later restoration stages.
if [ -n "$RUNDIR" ]; then
    exec 9>"$RUNDIR/lock" || { log "cleanup: cannot open lock"; exit 2; }
    flock -w 10 9 || { log "cleanup: lock timeout"; exit 7; }
    if [ -z "$STEP_ONLY" ]; then
        : >"$RUNDIR/closed" || { log "cleanup: cannot close the window"; exit 2; }
    fi
fi

# ---- RPDB rules -------------------------------------------------------------
# rule_bodies PREF: prints the body of every rule at that priority.
rule_bodies() {
    rb_rules=$("$IP" -6 rule show 2>>"$LOG") || return 5
    printf '%s\n' "$rb_rules" |
        awk -F'\t' -v p="$1:" '$1 == p { body = $2; sub(/[[:space:]]+$/, "", body); print body }'
}

# delete_exact_rule PREF EXPECTED_BODY LABEL
delete_exact_rule() {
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
    # The body is verified exact, so the delete tuple is unambiguous.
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

# ---- routes -----------------------------------------------------------------
# table_routes: the whole table, or return 5 when it cannot be read.
table_routes() {
    "$IP" -6 route show table "$TABLE" 2>>"$LOG" || return 5
}

# norm_prefix PREFIX: strip a /128 suffix so a host route compares equal
# whether the target renders it bare or with the explicit length.
norm_prefix() {
    case "$1" in
        */128) printf '%s\n' "${1%/128}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# prefix_present: is DEST still in the table?
prefix_present() {
    tr_routes=$(table_routes) || return 5
    printf '%s\n' "$tr_routes" |
        awk -v d="$(norm_prefix "$DEST")" '
            NF {
                p = $1
                sub(/\/128$/, "", p)
                if (p == d) { found = 1 }
            }
            END { exit(found ? 0 : 1) }'
}

# has_words PADDED NEEDLE: literal, space-delimited presence check.
# A quoted `case` glob is not reliable here in POSIX sh, so the check is literal.
has_words() {
    printf '%s' "$1" | grep -Fq "$2"
}

delete_unicast_route() {
    ur_routes=$(table_routes) || {
        log "unicast: table $TABLE unreadable; refusing to assume absence"
        return 5
    }
    ur_owned=0
    ur_foreign=0
    ur_want=$(norm_prefix "$DEST")
    while IFS= read -r ur_line; do
        [ -n "$ur_line" ] || continue
        [ "$(norm_prefix "${ur_line%% *}")" = "$ur_want" ] || continue
        ur_words=$(printf ' %s ' "$ur_line" | tr -s ' ')
        if has_words "$ur_words" " via $VIA " &&
            has_words "$ur_words" " dev $DEV " &&
            has_words "$ur_words" " proto 194 "; then
            ur_owned=1
        else
            ur_foreign=1
            log "unicast: FOREIGN route at $DEST (line='$ur_line'); refusing to delete"
        fi
    done <<EOF
$ur_routes
EOF
    if [ "$ur_foreign" -eq 1 ]; then
        return 3
    fi
    if [ "$ur_owned" -eq 0 ]; then
        log "unicast: $DEST absent from table $TABLE"
        return 0
    fi
    # Delete with the configured prefix: `ip route del` matches it whether the
    # target renders the host route bare or with /128.
    if ! "$IP" -6 route del "$DEST" table "$TABLE" 2>>"$LOG"; then
        if ! prefix_present; then
            log "unicast: $DEST already deleted by a concurrent cleanup"
            return 0
        fi
        log "unicast: delete failed for $DEST in table $TABLE"
        return 4
    fi
    if prefix_present; then
        log "unicast: delete verification failed: $DEST still present in table $TABLE"
        return 5
    fi
    log "unicast: deleted $DEST from table $TABLE"
    return 0
}

delete_default_guard() {
    dg_routes=$(table_routes) || {
        log "guard: table $TABLE unreadable; refusing to assume absence"
        return 5
    }
    dg_owned=0
    dg_foreign=0
    while IFS= read -r dg_line; do
        [ -n "$dg_line" ] || continue
        [ "${dg_line%% *}" = "unreachable" ] || continue
        case " $dg_line " in *" default "*) ;; *) continue ;; esac
        dg_words=$(printf ' %s ' "$dg_line" | tr -s ' ')
        if has_words "$dg_words" " metric 4096 " && has_words "$dg_words" " proto 194 "; then
            dg_owned=1
        else
            dg_foreign=1
            log "guard: FOREIGN unreachable default (line='$dg_line'); refusing to delete"
        fi
    done <<EOF
$dg_routes
EOF
    if [ "$dg_foreign" -eq 1 ]; then
        return 3
    fi
    if [ "$dg_owned" -eq 0 ]; then
        log "guard: no owned unreachable default in table $TABLE"
        return 0
    fi
    if ! "$IP" -6 route del unreachable default table "$TABLE" 2>>"$LOG"; then
        dg_routes=$(table_routes) || true
        if printf '%s\n' "$dg_routes" | grep -q '^unreachable default'; then
            log "guard: delete failed for the unreachable default in table $TABLE"
            return 4
        fi
        log "guard: the unreachable default was already deleted concurrently"
        return 0
    fi
    dg_routes=$(table_routes) || {
        log "guard: verification read failed for table $TABLE"
        return 5
    }
    if printf '%s\n' "$dg_routes" | grep -q '^unreachable default'; then
        log "guard: delete verification failed: an unreachable default remains in table $TABLE"
        return 5
    fi
    log "guard: deleted the unreachable default from table $TABLE"
    return 0
}

# ---- ordered deletion -------------------------------------------------------
# Continue after an individual failure so cleanup removes as much as it safely
# can; the last failing step's code is what the caller receives.
#
# The terminal guard is removed last AND only after the provider lookup is
# verifiably absent. Deleting it while a lookup that selects the provider table
# still exists would strip the protection the guard exists to provide; in that
# case the guard is deliberately retained and the cleanup reports failure.
rc=0

# Single-object withdrawal for the staged experiment (stages C and D).
if [ -n "$STEP_ONLY" ]; then
    case "$STEP_ONLY" in
        unicast) delete_unicast_route ;;
        guard) delete_default_guard ;;
    esac
    rc=$?
    log "cleanup --step $STEP_ONLY finished rc=$rc"
    exit "$rc"
fi

delete_exact_rule "$LOOKUP_PREF" "from $SELECTOR lookup $TABLE" "lookup"
step_rc=$?
[ "$step_rc" -ne 0 ] && { log "step lookup failed rc=$step_rc"; rc=$step_rc; }

delete_unicast_route
step_rc=$?
[ "$step_rc" -ne 0 ] && { log "step unicast failed rc=$step_rc"; rc=$step_rc; }

delete_default_guard
step_rc=$?
[ "$step_rc" -ne 0 ] && { log "step guard failed rc=$step_rc"; rc=$step_rc; }

remaining_lookup=$(rule_bodies "$LOOKUP_PREF") || {
    log "terminal: lookup state unreadable; retaining the terminal guard"
    rc=5
    remaining_lookup="unreadable"
}
if [ -n "$remaining_lookup" ]; then
    log "terminal: provider lookup pref=$LOOKUP_PREF is still present; retaining the terminal guard"
    rc=${rc:-3}
    [ "$rc" -eq 0 ] && rc=3
else
    delete_exact_rule "$TERMINAL_PREF" "from $SELECTOR unreachable" "terminal"
    step_rc=$?
    [ "$step_rc" -ne 0 ] && { log "step terminal failed rc=$step_rc"; rc=$step_rc; }
fi

log "cleanup finished rc=$rc"
exit "$rc"
