#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Device-local bounded recovery for the R3 internal-whitelist experiment.
#
# This is the deployed recovery entry point: both the device watchdog timer and
# the controller-side recovery call it. It never installs anything; it only
# invokes the reviewed cleanup (exact-tuple deletion) and its positive-absence
# verifier, at most three times, and stops as soon as absence is verified.
#
# Properties (Phase VI-I section 1):
#   * at most MAX_ATTEMPTS attempts, INTERVAL seconds apart, stop on verified
#     absence; never reinstall experimental state;
#   * the closed mutation window is written by the first full cleanup and is
#     never removed here, so it holds across every attempt;
#   * ownership and foreign-state protection are the cleanup's exact-tuple
#     rules, unchanged: a foreign/ambiguous object (exit 3) stops the retries
#     immediately and is reported for intervention, never worked around;
#   * every attempt is bounded, including lock acquisition (the cleanup's own
#     flock timeout) and the whole subprocess (timeout, with a portable
#     kill-based fallback when `timeout` is unavailable);
#   * each attempt records its UTC start/end, elapsed seconds, monotonic
#     uptime, cleanup status, verifier status and classification in
#     RUNDIR/recovery-attempts.log;
#   * recovery assets (runtime directory, scripts, log, closed marker) are
#     retained when every attempt fails;
#   * DEADLINE_EPOCH/DEADLINE_UPTIME are recorded, not enforced by abandonment:
#     a late attempt is marked late=1 and still performs safe recovery, because
#     deadline expiry is a qualification failure, not permission to leave
#     routing state behind. Lateness uses the target monotonic clock when the
#     caller supplies DEADLINE_UPTIME, so a wall-clock step cannot hide it; the
#     UTC epoch remains the audit form and the fallback.
#
# usage: r3-recover.sh SELECTOR INTERNAL_PREF PROVIDER_PREF TERMINAL_PREF \
#            INTERNAL_TABLE PROVIDER_TABLE INTERNAL_DEST PROVIDER_COVER \
#            PROVIDER_VIA INTERNAL_DEV PROVIDER_DEV LOG RUNDIR \
#            [DEADLINE_EPOCH] [MAX_ATTEMPTS] [INTERVAL] [ATTEMPT_TIMEOUT] \
#            [VERIFY_TIMEOUT] [DEADLINE_UPTIME] [BOUNDARY_UPTIME]
# exit:  0 absence verified; 3 foreign/protected conflict (intervention);
#        5 recovery assets unavailable; 6 all attempts failed (assets retained);
#        2 usage error
set -u

# A killed watchdog must not leave the bounded-attempt pidfile behind: the
# independent --post verifier treats a staging file as a recovery failure.
trap 'rm -f "${TMPDIR:-/tmp}/.sadr-r3.recover.$$"' EXIT INT TERM

SELECTOR=${1:-}
IPREF=${2:-}
PPREF=${3:-}
TPREF=${4:-}
ITABLE=${5:-}
PTABLE=${6:-}
IDEST=${7:-}
COVER=${8:-}
PVIA=${9:-}
IDEV=${10:-}
PDEV=${11:-}
LOG=${12:-}
RUNDIR=${13:-}
DEADLINE_EPOCH=${14:-0}
MAX_ATTEMPTS=${15:-3}
INTERVAL=${16:-2}
ATTEMPT_TIMEOUT=${17:-20}
VERIFY_TIMEOUT=${18:-10}
DEADLINE_UPTIME=${19:-0}
BOUNDARY_UPTIME=${20:-0}

die() { # status message
    printf 'recover: %s\n' "$2" >&2
    [ -n "$LOG" ] && printf '%s recover: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >>"$LOG" 2>/dev/null
    exit "$1"
}

for v in "$SELECTOR" "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$IDEV" "$PDEV" "$LOG" "$RUNDIR"; do
    [ -n "$v" ] || die 2 "missing required argument"
done
# SADR_RUN_ROOT is a test seam only; production always uses /run.
RUN_ROOT=${SADR_RUN_ROOT:-/run}
case "$RUN_ROOT" in /*) ;; *) die 2 "RUN_ROOT must be absolute" ;; esac
case "$RUNDIR" in
    "$RUN_ROOT"/sadr-r3-[0-9]*-[0-9]*) ;;
    *) die 2 "refusing unexpected runtime directory '$RUNDIR'" ;;
esac
case "$RUNDIR" in *..*) die 2 "runtime directory contains '..'" ;; esac
[ "$(dirname "$RUNDIR")" = "$RUN_ROOT" ] || die 2 "runtime directory is not directly under $RUN_ROOT"
printf '%s' "$MAX_ATTEMPTS" | grep -Eq '^[1-9]$' || die 2 "MAX_ATTEMPTS must be 1-9"
printf '%s' "$INTERVAL" | grep -Eq '^[0-9]{1,2}$' || die 2 "INTERVAL must be 0-99"
printf '%s' "$DEADLINE_EPOCH" | grep -Eq '^[0-9]{1,12}$' || die 2 "DEADLINE_EPOCH must be a UTC epoch"
printf '%s' "$DEADLINE_UPTIME" | grep -Eq '^[0-9]{1,12}$' || die 2 "DEADLINE_UPTIME must be a monotonic second count"
printf '%s' "$BOUNDARY_UPTIME" | grep -Eq '^[0-9]{1,12}$' || die 2 "BOUNDARY_UPTIME must be a monotonic second count"
[ "$DEADLINE_UPTIME" -gt 0 ] && [ "$BOUNDARY_UPTIME" -eq 0 ] &&
    die 2 "BOUNDARY_UPTIME is required when DEADLINE_UPTIME is supplied"
printf '%s' "$ATTEMPT_TIMEOUT" | grep -Eq '^[1-9][0-9]{0,2}$' || die 2 "ATTEMPT_TIMEOUT must be 1-999"
printf '%s' "$VERIFY_TIMEOUT" | grep -Eq '^[0-9]{1,3}$' || die 2 "VERIFY_TIMEOUT must be 0-999"

CLEANUP="$RUNDIR/r3-cleanup.sh"
ATTEMPTS_LOG="$RUNDIR/recovery-attempts.log"
[ -f "$CLEANUP" ] || die 5 "the deployed cleanup script is missing ($CLEANUP)"

utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch() { date -u +%s; }
# Monotonic seconds where the target exposes them. Empty when unavailable; the
# caller then falls back to UTC for lateness, so a missing clock never blocks
# safe recovery. SADR_UPTIME_FILE is an off-device test seam.
mono() {
    mono_file=${SADR_UPTIME_FILE:-/proc/uptime}
    [ -r "$mono_file" ] || return 0
    mono_value=$(cut -d' ' -f1 "$mono_file" 2>/dev/null | cut -d. -f1)
    case "$mono_value" in ''|*[!0-9]*) return 0 ;; esac
    printf '%s' "$mono_value"
}
# elapsed_seconds STARTED_MONO STARTED_EPOCH ENDED_MONO ENDED_EPOCH
# Sets ELAPSED_VALUE and ELAPSED_SOURCE in the caller's shell. Do not call it
# through a command substitution: the source label would be lost in the subshell.
elapsed_seconds() {
    es_started_mono=$1
    es_started_epoch=$2
    es_ended_mono=$3
    es_ended_epoch=$4
    if [ -n "$es_started_mono" ] && [ -n "$es_ended_mono" ] &&
        [ "$es_ended_mono" -ge "$es_started_mono" ]; then
        ELAPSED_VALUE=$((es_ended_mono - es_started_mono))
        ELAPSED_SOURCE=monotonic
    else
        ELAPSED_VALUE=$((es_ended_epoch - es_started_epoch))
        ELAPSED_SOURCE=utc
    fi
}

# bounded SECONDS COMMAND...: the portable form of `timeout`. Returns 124 when
# the bound fires, like timeout(1), so classification is uniform.
# kill_tree PID: terminate the pid and every descendant. A surviving descendant
# could keep the cleanup lock or finish a delayed mutation, and neither process
# groups nor sessions are reliable here (setsid(1) may fork, and POSIX sh has no
# locals, so recursion would clobber its own variables). A worklist closure over
# /proc needs neither.
kill_tree() {
    _kt_root=$1
    [ -n "$_kt_root" ] || return 0
    _kt_list=" $_kt_root "
    while :; do
        _kt_new=""
        # One snapshot per iteration: scanning /proc with awk per pid cost more
        # than the attempt it was bounding.
        _kt_snap=$(ps -eo pid=,ppid= 2>/dev/null) || _kt_snap=""
        if [ -z "$_kt_snap" ]; then
            _kt_snap=$(for _kt_dir in /proc/[0-9]*; do
                _kt_p=${_kt_dir#/proc/}
                _kt_pp=$(awk '{print $4}' "$_kt_dir/stat" 2>/dev/null)
                printf '%s %s\n' "$_kt_p" "$_kt_pp"
            done)
        fi
        while read -r _kt_p _kt_pp; do
            [ -n "$_kt_p" ] || continue
            case "$_kt_list" in *" $_kt_p "*) continue ;; esac
            case "$_kt_list" in *" $_kt_pp "*) _kt_new="$_kt_new $_kt_p" ;; esac
        done <<KTEOF
$_kt_snap
KTEOF
        [ -n "$_kt_new" ] || break
        _kt_list="$_kt_list$_kt_new"
    done
    for _kt_p in $_kt_list; do
        kill -KILL "$_kt_p" 2>/dev/null
    done
}

bounded() {
    _b_seconds=$1
    shift
    # The EdgeOS target has no timeout(1) and no busybox applet, so the
    # kill-based path below is the operative one there. The seam forces it so
    # the fallback is covered by the same regressions as the timeout path.
    if [ "${SADR_TEST_FORCE_FALLBACK:-0}" != 1 ] && command -v timeout >/dev/null 2>&1; then
        timeout "$_b_seconds" "$@"
        return $?
    fi
    # setsid(1) forks, so $! tracks setsid rather than the attempt. The attempt
    # writes its own pid (its session and process-group id) to a pidfile, and
    # setsid -w waits and propagates its exit status. Killing that group on
    # timeout takes descendants with it, so a timed-out attempt cannot leave a
    # child holding the cleanup lock or performing delayed work.
    _b_pidfile="${TMPDIR:-/tmp}/.sadr-r3.recover.$$"
    rm -f "$_b_pidfile"
    _b_child=""
    if command -v setsid >/dev/null 2>&1; then
        # shellcheck disable=SC2016 # the inner shell must expand $$ and $1
        setsid -w sh -c 'printf "%s\n" "$$" > "$1"; shift; exec "$@"' _ "$_b_pidfile" "$@" &
        _b_pid=$!
        _b_group=1
        _i=0
        while [ ! -s "$_b_pidfile" ] && [ "$_i" -lt 3 ]; do
            sleep 1
            _i=$((_i + 1))
        done
        [ -s "$_b_pidfile" ] && _b_child=$(cat "$_b_pidfile")
    else
        "$@" &
        _b_pid=$!
        _b_group=0
    fi
    _b_waited=0
    while kill -0 "$_b_pid" 2>/dev/null; do
        if [ "$_b_waited" -ge "$_b_seconds" ]; then
            # Collect and kill the live tree in one step: killing the root
            # first would reparent its children to init and orphan them.
            _b_root=${_b_child:-$_b_pid}
            kill_tree "$_b_root"
            [ "$_b_root" = "$_b_pid" ] || kill -KILL "$_b_pid" 2>/dev/null
            wait "$_b_pid" 2>/dev/null
            rm -f "$_b_pidfile"
            return 124
        fi
        sleep 1
        _b_waited=$((_b_waited + 1))
    done
    wait "$_b_pid"
    _b_rc=$?
    rm -f "$_b_pidfile"
    return "$_b_rc"
}

record() { # attempt started ended elapsed mono_start mono_end cleanup_rc verify_rc late verdict
    printf '%s attempt=%s/%s started=%s ended=%s elapsed=%ss elapsed_source=%s mono_start=%s mono_end=%s cleanup_rc=%s verify_rc=%s late=%s verdict=%s\n' \
        "$(utc)" "$1" "$MAX_ATTEMPTS" "$2" "$3" "$4" "$ELAPSED_SOURCE" "$5" "$6" "$7" "$8" "$9" "${10}" >>"$ATTEMPTS_LOG"
}

printf '%s recovery-start deadline_epoch=%s deadline_mono=%s boundary_mono=%s max_attempts=%s interval=%s attempt_timeout=%s verify_timeout=%s\n' \
    "$(utc)" "$DEADLINE_EPOCH" "$DEADLINE_UPTIME" "$BOUNDARY_UPTIME" "$MAX_ATTEMPTS" "$INTERVAL" \
    "$ATTEMPT_TIMEOUT" "$VERIFY_TIMEOUT" >>"$ATTEMPTS_LOG"

ELAPSED_SOURCE=utc
mono_fallback_warned=0
attempt=1
while [ "$attempt" -le "$MAX_ATTEMPTS" ]; do
    started=$(utc)
    started_epoch=$(epoch)
    started_mono=$(mono)
    late=0
    if [ "$DEADLINE_UPTIME" -gt 0 ] && [ -n "$started_mono" ]; then
        if [ "$BOUNDARY_UPTIME" -gt 0 ] && [ "$started_mono" -lt "$BOUNDARY_UPTIME" ]; then
            # /proc/uptime resets across a reboot. A value below the boundary
            # cannot be compared with the monotonic deadline; record lateness
            # (fail closed) and still perform safe recovery.
            late=1
            printf '%s recover: monotonic clock below the boundary (reboot?); recording lateness\n' \
                "$(utc)" >>"$ATTEMPTS_LOG"
        elif [ "$started_mono" -ge "$DEADLINE_UPTIME" ]; then
            late=1
        fi
    elif [ "$DEADLINE_EPOCH" -gt 0 ] && [ "$started_epoch" -ge "$DEADLINE_EPOCH" ]; then
        late=1
    fi
    if [ "$DEADLINE_UPTIME" -gt 0 ] && [ -z "$started_mono" ] && [ "$mono_fallback_warned" -eq 0 ]; then
        printf '%s recover: monotonic clock unavailable; lateness falls back to UTC\n' \
            "$(utc)" >>"$ATTEMPTS_LOG"
        mono_fallback_warned=1
    fi

    bounded "$ATTEMPT_TIMEOUT" sh "$CLEANUP" "$SELECTOR" "$IPREF" "$PPREF" "$TPREF" \
        "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$IDEV" "$PDEV" "$LOG" "$RUNDIR"
    cleanup_rc=$?
    # A bound or a refused/ambiguous object is reported, not retried blindly:
    # retrying cannot fix a foreign object, and the ownership rules must never
    # be relaxed to make an attempt pass.
    if [ "$cleanup_rc" -eq 3 ]; then
        ended=$(utc); ended_epoch=$(epoch); ended_mono=$(mono)
        elapsed_seconds "$started_mono" "$started_epoch" "$ended_mono" "$ended_epoch"
        elapsed=$ELAPSED_VALUE
        record "$attempt" "$started" "$ended" "$elapsed" \
            "$started_mono" "$ended_mono" "$cleanup_rc" "-" "$late" "intervention"
        printf 'recover: foreign or ambiguous object; intervention required\n' >&2
        exit 3
    fi

    bounded "$VERIFY_TIMEOUT" sh "$CLEANUP" --verify "$SELECTOR" "$IPREF" "$PPREF" "$TPREF" \
        "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$IDEV" "$PDEV" "$LOG" "$RUNDIR"
    verify_rc=$?
    ended=$(utc); ended_epoch=$(epoch); ended_mono=$(mono)
    elapsed_seconds "$started_mono" "$started_epoch" "$ended_mono" "$ended_epoch"
    elapsed=$ELAPSED_VALUE

    if [ "$verify_rc" -eq 0 ]; then
        record "$attempt" "$started" "$ended" "$elapsed" \
            "$started_mono" "$ended_mono" "$cleanup_rc" "$verify_rc" "$late" "success"
        printf 'recover: absence verified on attempt %s/%s\n' "$attempt" "$MAX_ATTEMPTS"
        exit 0
    fi
    if [ "$verify_rc" -eq 3 ]; then
        record "$attempt" "$started" "$ended" "$elapsed" \
            "$started_mono" "$ended_mono" "$cleanup_rc" "$verify_rc" "$late" "intervention"
        printf 'recover: verifier reports a foreign or protected change; intervention required\n' >&2
        exit 3
    fi
    record "$attempt" "$started" "$ended" "$elapsed" \
        "$started_mono" "$ended_mono" "$cleanup_rc" "$verify_rc" "$late" "retryable"

    attempt=$((attempt + 1))
    [ "$attempt" -le "$MAX_ATTEMPTS" ] && sleep "$INTERVAL"
done

printf '%s recover: all %s attempts failed; runtime directory and evidence retained\n' \
    "$(utc)" "$MAX_ATTEMPTS" >>"$ATTEMPTS_LOG"
printf 'recover: all %s attempts failed\n' "$MAX_ATTEMPTS" >&2
exit 6
