# Phase VI-I — target read-only survey (§4)

Target: production EdgeOS ER-X, `EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407`, kernel
`4.14.54-UBNT`. Read-only; no rule, route, unit, package or configuration change was made.

## Findings

| Item | Observed | Consequence for the recovery implementation |
|---|---|---|
| systemd | **232** | the reviewed invocation must use 232-supported options only |
| `systemd-run` options | `--unit`, `--property`, `--wait`, `--uid`, `--on-active`, `--on-calendar`, `--timer-property` all present | `--unit`, `--on-active`, `--timer-property=AccuracySec=…` are supported |
| timer observability | `systemctl show <timer> -p LoadState -p ActiveState -p AccuracyUSec` works (`AccuracyUSec=1min` default); `systemctl list-timers --all --no-pager` works | arming and the effective schedule are observable; accuracy must be requested explicitly |
| `/bin/sh` | symlink to **bash** | arithmetic and `[ -e ]` behave as bash; POSIX-`sh` code is safe |
| `timeout(1)` | **absent**; `busybox` has **no timeout applet** | the retry wrapper's kill-based fallback is the path that will actually run on the target |
| `setsid(1)` | present | the fallback can signal the whole process group, so a timed-out attempt does not leave a descendant behind |
| `flock(1)` | util-linux, `-w`, `-E`, `-o`, `-c`, `-F` supported | the cleanup's `flock -w 10` and the harness lock semantics hold |
| monotonic time | `date +%s%N` and `/proc/uptime` both work | monotonic timing is available on the target |
| iproute2 | `iproute2-ss171113` | parsing must match this rendering, not 6.x |
| **missing table** | `ip -6 route show table 65000` → **exit 0, no stdout, no stderr**; likewise the empty provider table 10001 | the target does **not** render a missing table as an error. Positive absence verification must treat empty output as an empty table, and must not depend on the `FIB table does not exist` string. The string special-case already in `r2-cleanup.sh`/`r2-verify-clean.sh` is additive and never fires here; empty-output handling is the operative path. |
| rule rendering | `PRIO:<TAB>body` with a trailing space on matched rules; `10412`/`10414` render `unreachable` with no trailing space | the `awk -F'\t'` exact-body parsing is compatible; trailing-space trimming is required (already implemented) |
| protected baseline | 7 rules total (`local`, five at `10410–10414`, `main`); protected count 5; table `41913` = 2 routes | the containment invariants used by the qualifier match the target |
| `/run` | tmpfs, 123.6 M total, 123.1 M free, `0 755`, **not writable by the unprivileged login user** | the runtime directory must be created with the reviewed `sudo` path, as the scripts already do |
| journal | `journalctl` present (systemd 232) | durable execution results are observable locally |

## Conclusions that change implementation expectations

1. **Bound each attempt without `timeout`.** The target has no `timeout` binary and no busybox applet, so the
   fallback in `r2-recover.sh` (`setsid` + TERM/KILL of the process group, bounded by a poll) is the only
   available mechanism. It must therefore be the reviewed, tested path — not a rarely used alternative.
2. **Empty table output is the target's normal empty-table rendering.** Absence verification must accept it as
   empty and must not require the `FIB table does not exist` message; that message is a 6.x behaviour retained
   only as an additive special case.
3. **No target-specific executable change is required by the survey.** The rules/route parsing, the timer
   invocation and the lock/flock usage all match the reviewed implementation; the missing-`timeout` case is
   already covered by the fallback, which was reviewed and has its own regression.

## Not established by this survey

- Timer firing accuracy on the target under load (only the requested `AccuracySec` and the default
  `AccuracyUSec=1min` were observed).
- `ribd`/`nsm` behaviour under an RPDB mutation (no routing mutation was performed).
- Kernel-level `ip -6 route get` exit statuses for the terminal rule (read-only survey did not install one).
