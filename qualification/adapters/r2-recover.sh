#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Device-local bounded recovery for the R2 provider-table experiment.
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
#   * DEADLINE_EPOCH is recorded, not enforced by abandonment: a late attempt
#     is marked late=1 and still performs safe recovery, because deadline
#     expiry is a qualification failure, not permission to leave routing state
#     behind. The caller turns lateness into a failed qualification.
#
# usage: r2-recover.sh SELECTOR LOOKUP_PREF TERMINAL_PREF TABLE DEST VIA DEV \
#            LOG RUNDIR [DEADLINE_EPOCH] [MAX_ATTEMPTS] [INTERVAL] \
#            [ATTEMPT_TIMEOUT] [VERIFY_TIMEOUT]
# exit:  0 absence verified; 3 foreign/protected conflict (intervention);
#        5 recovery assets unavailable; 6 all attempts failed (assets retained);
#        2 usage error
set -u

SELECTOR=${1:-}
LOOKUP_PREF=${2:-}
TERMINAL_PREF=${3:-}
TABLE=${4:-}
DEST=${5:-}
VIA=${6:-}
DEV=${7:-}
LOG=${8:-}
RUNDIR=${9:-}
DEADLINE_EPOCH=${10:-0}
MAX_ATTEMPTS=${11:-3}
INTERVAL=${12:-2}
ATTEMPT_TIMEOUT=${13:-20}
VERIFY_TIMEOUT=${14:-10}

die() { # status message
    printf 'recover: %s\n' "$2" >&2
    [ -n "$LOG" ] && printf '%s recover: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >>"$LOG" 2>/dev/null
    exit "$1"
}

for v in "$SELECTOR" "$LOOKUP_PREF" "$TERMINAL_PREF" "$TABLE" "$DEST" "$VIA" "$DEV" "$LOG" "$RUNDIR"; do
    [ -n "$v" ] || die 2 "missing required argument"
done
# SADR_RUN_ROOT is a test seam only; production always uses /run.
RUN_ROOT=${SADR_RUN_ROOT:-/run}
case "$RUN_ROOT" in /*) ;; *) die 2 "RUN_ROOT must be absolute" ;; esac
case "$RUNDIR" in
    "$RUN_ROOT"/sadr-r2-[0-9]*-[0-9]*) ;;
    *) die 2 "refusing unexpected runtime directory '$RUNDIR'" ;;
esac
case "$RUNDIR" in *..*) die 2 "runtime directory contains '..'" ;; esac
[ "$(dirname "$RUNDIR")" = "$RUN_ROOT" ] || die 2 "runtime directory is not directly under $RUN_ROOT"
printf '%s' "$MAX_ATTEMPTS" | grep -Eq '^[1-9]$' || die 2 "MAX_ATTEMPTS must be 1-9"
printf '%s' "$INTERVAL" | grep -Eq '^[0-9]{1,2}$' || die 2 "INTERVAL must be 0-99"
printf '%s' "$DEADLINE_EPOCH" | grep -Eq '^[0-9]{1,12}$' || die 2 "DEADLINE_EPOCH must be a UTC epoch"
printf '%s' "$ATTEMPT_TIMEOUT" | grep -Eq '^[1-9][0-9]{0,2}$' || die 2 "ATTEMPT_TIMEOUT must be 1-999"
printf '%s' "$VERIFY_TIMEOUT" | grep -Eq '^[0-9]{1,3}$' || die 2 "VERIFY_TIMEOUT must be 0-999"

CLEANUP="$RUNDIR/r2-cleanup.sh"
ATTEMPTS_LOG="$RUNDIR/recovery-attempts.log"
[ -f "$CLEANUP" ] || die 5 "the deployed cleanup script is missing ($CLEANUP)"

utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch() { date -u +%s; }
# Monotonic seconds where the kernel exposes them; falls back to epoch so the
# record stays populated without ever failing an attempt.
mono() {
    if [ -r /proc/uptime ]; then
        cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1
    else
        epoch
    fi
}

# bounded SECONDS COMMAND...: the portable form of `timeout`. Returns 124 when
# the bound fires, like timeout(1), so classification is uniform.
bounded() {
    _b_seconds=$1
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$_b_seconds" "$@"
        return $?
    fi
    _b_group=0
    if command -v setsid >/dev/null 2>&1; then
        setsid "$@" &
        _b_pid=$!
        _b_group=1
    else
        "$@" &
        _b_pid=$!
    fi
    _b_waited=0
    while kill -0 "$_b_pid" 2>/dev/null; do
        if [ "$_b_waited" -ge "$_b_seconds" ]; then
            if [ "$_b_group" -eq 1 ]; then
                kill -TERM "-$_b_pid" 2>/dev/null
            else
                kill -TERM "$_b_pid" 2>/dev/null
            fi
            sleep 1
            if [ "$_b_group" -eq 1 ]; then
                kill -KILL "-$_b_pid" 2>/dev/null
            else
                kill -KILL "$_b_pid" 2>/dev/null
            fi
            wait "$_b_pid" 2>/dev/null
            return 124
        fi
        sleep 1
        _b_waited=$((_b_waited + 1))
    done
    wait "$_b_pid"
}

record() { # attempt started ended elapsed mono_start mono_end cleanup_rc verify_rc late verdict
    printf '%s attempt=%s/%s started=%s ended=%s elapsed=%ss mono_start=%s mono_end=%s cleanup_rc=%s verify_rc=%s late=%s verdict=%s\n' \
        "$(utc)" "$1" "$MAX_ATTEMPTS" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" >>"$ATTEMPTS_LOG"
}

attempt=1
while [ "$attempt" -le "$MAX_ATTEMPTS" ]; do
    started=$(utc)
    started_epoch=$(epoch)
    started_mono=$(mono)
    late=0
    if [ "$DEADLINE_EPOCH" -gt 0 ] && [ "$started_epoch" -gt "$DEADLINE_EPOCH" ]; then
        late=1
    fi

    bounded "$ATTEMPT_TIMEOUT" sh "$CLEANUP" "$SELECTOR" "$LOOKUP_PREF" "$TERMINAL_PREF" \
        "$TABLE" "$DEST" "$VIA" "$DEV" "$LOG" "$RUNDIR"
    cleanup_rc=$?
    # A bound or a refused/ambiguous object is reported, not retried blindly:
    # retrying cannot fix a foreign object, and the ownership rules must never
    # be relaxed to make an attempt pass.
    if [ "$cleanup_rc" -eq 3 ]; then
        ended=$(utc); ended_epoch=$(epoch); ended_mono=$(mono)
        record "$attempt" "$started" "$ended" "$((ended_epoch - started_epoch))" \
            "$started_mono" "$ended_mono" "$cleanup_rc" "-" "$late" "intervention"
        printf 'recover: foreign or ambiguous object; intervention required\n' >&2
        exit 3
    fi

    bounded "$VERIFY_TIMEOUT" sh "$CLEANUP" --verify "$SELECTOR" "$LOOKUP_PREF" "$TERMINAL_PREF" \
        "$TABLE" "$DEST" "$VIA" "$DEV" "$LOG" "$RUNDIR"
    verify_rc=$?
    ended=$(utc); ended_epoch=$(epoch); ended_mono=$(mono)

    if [ "$verify_rc" -eq 0 ]; then
        record "$attempt" "$started" "$ended" "$((ended_epoch - started_epoch))" \
            "$started_mono" "$ended_mono" "$cleanup_rc" "$verify_rc" "$late" "success"
        printf 'recover: absence verified on attempt %s/%s\n' "$attempt" "$MAX_ATTEMPTS"
        exit 0
    fi
    if [ "$verify_rc" -eq 3 ]; then
        record "$attempt" "$started" "$ended" "$((ended_epoch - started_epoch))" \
            "$started_mono" "$ended_mono" "$cleanup_rc" "$verify_rc" "$late" "intervention"
        printf 'recover: verifier reports a foreign or protected change; intervention required\n' >&2
        exit 3
    fi
    record "$attempt" "$started" "$ended" "$((ended_epoch - started_epoch))" \
        "$started_mono" "$ended_mono" "$cleanup_rc" "$verify_rc" "$late" "retryable"

    attempt=$((attempt + 1))
    [ "$attempt" -le "$MAX_ATTEMPTS" ] && sleep "$INTERVAL"
done

printf '%s recover: all %s attempts failed; runtime directory and evidence retained\n' \
    "$(utc)" "$MAX_ATTEMPTS" >>"$ATTEMPTS_LOG"
printf 'recover: all %s attempts failed\n' "$MAX_ATTEMPTS" >&2
exit 6
