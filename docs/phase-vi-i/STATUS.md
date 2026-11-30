# Phase VI-I — status checkpoint

**This is a checkpoint, not a completion report.** It records what is verified at `HEAD` and exactly
what remains, so the next session continues rather than re-derives.

## Verified at this checkpoint

| Item | Result |
|---|---|
| Bounded device-local retries in the deployed path (`r2-recover.sh`) | implemented; 11 integrated regressions pass (`test/qualification/test-recover.sh`) |
| Manifest / unit gates | `make lint` clean; cleanup 33, r2 57, recover 11, identity 14 |
| Real-kernel A–F | **PASS** |
| 26-scenario recovery matrix | **PASS** (26/26, clean sequential run) |
| Controller-loss watchdog suite | **PASS** (3/3, integrated retry wrapper) |
| Capture-evidence integrity (code) | failed/empty/unparseable/dead-capture reads fail as `dataplane_evidence`; per-phase sender observation added; drop counters recorded |
| Capture-failure regression (run level) | **PASS**: injected during zero-delivery phase C, the corrected adapter rejects it (`dataplane_evidence`, stage_c) while the positive control was delivered; the pre-correction adapter reproduces the false PASS at stage_c |
| Exclusive execution lock | implemented (`test/recovery/lock.sh`, `flock -n -o`), taken before any resource exists; 5/5 regression (conflict, release after success/failure/SIGKILL, ownership-scoped cleanup) |
| Runtime-directory guard | exact identity in the adapter and `r2-cleanup.sh --runtime-dir`; five malformed paths rejected by regression |
| Evidence document | retained A–F numbers; recoverable-boundary recovery separated from deliberate `RECOVERY_FAILED` |

Evidence: `$TMPDIR/vii03-matrix2.log`, `$TMPDIR/vii03-matrix.log`, `$TMPDIR/vii02-af.log`,
`$TMPDIR/vii03-wd.log`, `$TMPDIR/vii01-qual.log`; harness output under `$TMPDIR/vih-e2e-evidence/`.

## Post-checkpoint update (2026-11-30)

* **vii03** full re-run after the monotonic change: A–F **PASS**; injection matrix **28/28 PASS**;
  controller-loss watchdog **3/3 PASS**.
* **vii04** independent review: completed; should-fix findings (reboot/reset handling, the three
  added clock reads in the timing model, and UTC wording) were fixed and re-tested.
* **Monotonic deadline enforcement** implemented and documented in
  `docs/phase-vi-i/monotonic-deadline.md`; focused tests are R2 62/62 and recover 16/16.
* The target read-only survey and watchdog rehearsal were completed earlier (REPORT.md §5–6).
* **vii05** freeze is in progress. **vii08** remains gated on explicit operator readiness; no
  routing mutation has been performed.

## Remaining after the 2026-11-30 update

1. **vii05** freeze: manifest `5d964209…`; commits `29cc7e3`, `31a2471`, `7dceb39`; CI green.
2. **vii08** target single-rule canary: **staffed run PASS**; the first run is retained as
   technically passing with a readiness deviation. No manual intervention was needed.
3. **vii09** fresh unsigned R2 candidate and final report: prepared in
   `docs/r2-authorization-vii-post-canary-candidate.json` and `docs/phase-vi-i/REPORT-final.md`.
   R2 execution remains unauthorized; G1d and G2 remain release-blocking.

## Notes for the next session

- Run the system harnesses **sequentially and alone**. Overlapping runs collide on
  `/run/netns/sadr-r2-*` and produce spurious stage-A failures; one such collision was observed and
  reproduced as a pass in isolation.
- `SADR_MATRIX_ONLY=<scenario>` runs one matrix scenario; `KEEP=1` keeps the recover-test scratch.
- No production object has been touched in Phase VI-I. No R2 authorization is active; the Phase
  VI-H candidate remains unsigned and not activated.
