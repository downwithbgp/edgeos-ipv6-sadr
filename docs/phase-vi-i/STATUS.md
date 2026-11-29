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

## Not done (required by the maintainer instruction)

1. **vii03** full re-run after the last adapter change: A–F, the 27-scenario matrix and the watchdog
   suite. The fast gates pass (r2 57, recover 11, lock 5, manifest) and the capture scenario passes,
   but the complete system re-run has not been done since `pcap_collect` replaced the nested
   command substitutions.
2. **vii04** targeted independent review of the changed recovery/evidence paths.
3. **vii05** freeze, full manifest regeneration, push and actual green CI.
4. **vii06** target read-only survey (§4). The target is reachable read-only and identified:
   `EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407`, kernel `4.14.54-UBNT`, **systemd 232**.
   Nothing has been surveyed yet; in particular the target's missing-FIB-table rendering is
   unverified.
5. **vii07** target watchdog rehearsal without routing mutation (§6).
6. **vii08** target single-rule recovery canary (§7) — must not start before vii05–vii07 pass.
7. **vii09** timing reassessment (§5), fresh unsigned R2 candidate (§8) and the empirical report (§9).

## Notes for the next session

- Run the system harnesses **sequentially and alone**. Overlapping runs collide on
  `/run/netns/sadr-r2-*` and produce spurious stage-A failures; one such collision was observed and
  reproduced as a pass in isolation.
- `SADR_MATRIX_ONLY=<scenario>` runs one matrix scenario; `KEEP=1` keeps the recover-test scratch.
- No production object has been touched in Phase VI-I. No R2 authorization is active; the Phase
  VI-H candidate remains unsigned and not activated.
