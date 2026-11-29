#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Exclusive lock over the shared disposable qualification resources.
#
# usage: lock.sh COMMAND [ARG ...]
# Runs COMMAND while holding the lock. -o (--close) keeps the descriptor out of
# the command and its descendants, so a killed or timed-out execution releases
# the lock at once instead of leaving a child holding it. -E 3 makes a conflict
# exit 3 without running the command, i.e. before any resource is created.
LOCK=${SADR_QUAL_LOCK:-/run/sadr-qualification.lock}
flock -n -o -E 3 "$LOCK" "$@"
rc=$?
if [ "$rc" -eq 3 ]; then
    printf 'BLOCKED: another qualification execution holds %s\n' "$LOCK" >&2
    printf '         refusing to create or modify qualification resources\n' >&2
fi
exit "$rc"
