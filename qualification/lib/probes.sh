#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# Shared cumulative/per-phase packet counting for the qualification adapters.
# The listener log records one `SRC <address>` line per received datagram; a
# phase's contribution is the cumulative count minus the baseline taken before
# the phase. These helpers are deliberately tiny and testable off-device.

sadr_count_src() { # log src
    if [ ! -f "$1" ]; then
        printf '0\n'
        return 0
    fi
    grep -c "^SRC $2$" "$1" 2>/dev/null || true
}

sadr_phase_delta() { # log src baseline
    now=$(sadr_count_src "$1" "$2")
    printf '%s\n' "$((now - ${3:-0}))"
}
