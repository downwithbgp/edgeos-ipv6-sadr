# Phase VI-I — focused empirical report (§9)

> **Post-report update (2026-11-30):** the single-rule canary was executed on the production ER-X;
> the staffed re-run passed. See `REPORT-final.md` for the final evidence, the monotonic deadline
> disposition and the fresh unsigned R2 candidate. The §7 "BLOCKED" status and §13 "monotonic
> deadline enforcement ... not implemented" are historical.

Outcomes are reported separately as **PASS**, **FAIL**, **RECOVERY_FAILED**, **BLOCKED** and
**NOT RUN**. Nothing here is inferred from a passing test count.

## 1. Integrated bounded-retry implementation — PASS

The deployed recovery path is `qualification/adapters/r2-recover.sh`, invoked by both the device
watchdog timer and controller-side recovery. Max 3 attempts, 2 s apart, stop on positively verified
absence; each attempt bounded (12 s/8 s configurable, `timeout` when present, otherwise the
setsid+pidfile kill-tree fallback the target actually needs); closed window written by the first full
cleanup and never removed by a retry; foreign/ambiguous objects stop retries as `intervention`; no
install path exists; assets and per-attempt evidence retained on exhaustion; late recovery fails the
qualification (`deadline_breach`) while completing safely.

Regressions — 12/12 (`test/qualification/test-recover.sh`): first attempt succeeds; first fails/second
succeeds; two fail/third succeeds; all fail with assets retained; partial deletion then retry; no
controller available; concurrent controller+watchdog; foreign conflict (one attempt, preserved); hung
command bounded; contended lock; recovery after the deadline; and the **no-timeout fallback**
(bounded, no surviving descendant, lock free).

## 2. Corrected capture-evidence handling — PASS

Missing, empty, unparseable or dead-process capture reads now fail as `dataplane_evidence`; each phase
records a sender observation and a listener-liveness check; drop counters are recorded. Run-level
regression: a capture read broken during the zero-delivery phase C makes the corrected adapter fail at
`stage_c` naming the capture, with the positive control delivered, recovery executed and kernel state
verified; the accepted Phase VI-H adapter reproduces the false PASS at `stage_c`. Runtime-directory
identity is exact (adapter and `--runtime-dir`), five malformed paths rejected.

## 3. Off-device A–F and fault injection — PASS

- A–F (real kernel, reviewed scripts): **PASS** — main path, provider selection, independent rejection
  by the table guard and by the terminal rule, restoration, full restoration with verified absence.
- Injection matrix: **28/28 PASS**, each verdict cross-checked against independent plain-kernel reads.
- Watchdog suite: **3/3 PASS** with the integrated retry wrapper.

## 4. Independent review — PASS (findings resolved)

Two blocking defects found in my own Phase VI-I work and fixed with regressions: the deadline-breach
verdict was erased before the result was written; per-attempt evidence was truncated to 0 bytes on
passing runs. Should-fix items resolved: listener liveness, parameter validation, descendant
termination, scoped injection. Fast gates: r2 57, cleanup 33, recover 12, lock 5, identity 14,
manifest tests, lint clean.

## 5. Target-specific observations — PASS (read-only, no mutation)

systemd 232 with `--unit/--property/--on-active/--timer-property`; timer state and `AccuracyUSec`
observable; `/bin/sh` is bash; `flock` with `-w/-E/-o/-c`; `date +%s%N` and `/proc/uptime` available;
iproute2 `ss171113`; **an empty or never-allocated table renders as exit 0 with no output**, so
absence verification must treat empty output as empty (the `FIB table does not exist` special case is
additive only); rules render `PRIO<TAB>body`; baseline 7 rules / 5 protected / 2 table-41913 routes;
`/run` is tmpfs `0 755`, not writable by the login user; **no `timeout(1)` and no busybox timeout
applet**, which is why the kill-based fallback was fixed and verified.

## 6. Target watchdog rehearsal — PASS (no routing mutation)

Reviewed `r2-recover.sh` in a private `/run/sadr-r2-1795972329-3349703` with a marker-only cleanup.
Timer armed `17:12:19Z` (`--on-active=6`, `AccuracyUSec=1s`), **firing observed** at `17:12:24Z`;
arming session ended before the fire. Execution: attempt 1 `17:12:25–27Z` `cleanup_rc=4 verify_rc=1`
retryable; attempt 2 `17:12:29–31Z` `cleanup_rc=0 verify_rc=0` success (2 s interval, monotonic
recorded); service `Result=success ExecMainStatus=0`; marker created on attempt 2. Temporary units and
runtime removed (`LoadState=not-found`). Invariants unchanged: `rules=7 protected=5 t41913=2
owned_pref=0 t10001=0`.

## 7. Single-rule recovery canary — BLOCKED (not executed)

All *technical* preconditions verified read-only: identity matches, priorities 21030/21031 free,
selector absent from rules and routes, table 10001 empty, baseline as expected, recovery
infrastructure proven on the target. Two **mandatory safety prerequisites** are not establishable from
this session: a human operator standing by (`who` shows no operator session) and an **independent**
emergency management/observation path (only one management path exists). Per the instruction, the
canary did not proceed. **No routing mutation was performed.** Readiness, the exact procedure and the
manual recovery command are in `canary-readiness.md`.

## 8. Device-local recovery attempt logs

Rehearsal `recovery-attempts.log` (on-device, removed with the runtime directory; transcript above):
two attempts with UTC and monotonic timestamps, cleanup and verifier statuses, classification.
Off-device attempt logs are retained under `$TMPDIR/vih-e2e-evidence/` — successful recoveries now
retain non-empty evidence (asserted by the matrix for every recovered scenario).

## 9–10. Mutation, recovery and verification timestamps; invariant comparison

- Off-device A–F: boundary `04:00:30Z`, watchdog armed `04:00:31Z`, recovery started `04:00:37Z`,
  absence verified `04:00:38Z`, runtime removed `04:00:39Z`.
- Rehearsal: armed `17:12:19Z`, attempt 1 `17:12:25–27Z`, attempt 2 `17:12:29–31Z`, units removed and
  invariants verified at observation.
- Production invariants before/after the rehearsal: identical (7/5/2, no owned priorities).

## 11. Commits, hashes and CI

- Manifest `8592f815003fd2d5b620e7a63c8cef91734ecb2332e1dadf2c60674837e7d823`.
- Adapter `9daba26a…`, cleanup `1fe49cee…`, install `841a1c9f…`, recover `f9026ea6…`, verifier `565fd0df…`.
- CI conclusions for the final commit are recorded with the pushed candidate (see the phase record).

## 12. Fresh unsigned R2 candidate

`docs/r2-authorization-vii-candidate.json` — `status: candidate`, `activated: false`, bound to the
manifest above, with the 12 s/8 s attempt bounds and the 180 s window. The Phase VI-H candidate is
superseded and must not be reused.

## 13. Remaining target-specific limitations

Timer accuracy under device load beyond `AccuracySec=1s`; `ribd`/`nsm` behaviour under an RPDB
mutation (no mutation performed); monotonic deadline enforcement recommended but not implemented;
R2 worst-case timing requires the maintainer to confirm the 12 s/8 s bounds or a revised 240 s
duration. The canary remains the gate for target routing-recovery evidence.
