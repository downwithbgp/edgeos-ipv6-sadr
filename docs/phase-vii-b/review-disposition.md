# Phase VII-B — R3 independent review and disposition

**Date:** 2026-12-01
**Reviewed range:** the R3 extension (commits `688c3aa`, `3c10b77`, `40b0b40`, `24ee3a3`,
`208ca77`) and the review-gate dispositions in `679e4e5`.
**Verdict:** all blocking and should-fix findings are disposed. The executable binding is frozen in
`docs/r3-execution-manifest.json` (manifest SHA-256
`7ca6edd2ae221807a89d69353159fd8971c977275f487e1e079559f2137b887c`) and bound by the exact
route/rule tuples in `docs/r3-authorization-candidate.json`. `make test` is green on the frozen
tree.

## 1. First review — not safe to freeze

| Finding | Disposition |
|---|---|
| The target-side `ip -6 neigh replace` ran unprivileged and was an unauthorized pre-boundary mutation. | Removed. Stage 1 is read-only apart from the accepted ND ping. Endpoint MACs are pinned locally administered addresses at creation, so a target cache that still names a previous run's endpoint remains valid. The harness no longer flushes the target cache between baseline and execute. |
| The profile rejected result schema 3, expected the R1 result shape, and did not bind the R3 recover/verifier hashes; the R3 manifest was absent. | `profile.sh` accepts schema 3, selects `docs/r3-execution-manifest.json` for `r3-canary.sh`, requires/exports `recover_sha256`, `verifier_sha256` and `approved_egress_interface`, checks the bound `r3-verify-clean.sh`, and handles the R3 result file. `authorization.py` validates the new hashes. `execution_manifest.py` gained the R3 file set; `finalize-r3-candidate.sh` generates and verifies the R3 manifest and candidate. |
| `phase_seconds` truncated 3.5 s to 3 s, understating the timing model. | The phase allowance is rounded up (4 s) and the total is ceiled: `11 + 7 × 4 + 39 × 1.4 + 8 + 2 = 103.6 → 104 s`; `104 + 15 = 119 s ≤ 120 s`. The design, resource manifest and candidate carry the same numbers. |
| The manual fallback and resource manifest used type-only `ip -6 route del`, which can remove a sibling route at the same prefix. | Every deletion now uses the exact type/metric/protocol (and `via`/`dev`) tuple. The manual fallback is compared to the resource manifest by `test-manifest.sh` so the two cannot drift. |
| `SADR_QUAL_D2` and `SADR_TEST_DEADLINE_SKEW` were live target seams. | Both require `SADR_QUAL_RECOVERY=test-harness`; the deadline skew also requires a positive integer. The profile overwrites `SADR_QUAL_RECOVERY` from the authorization, so neither seam is reachable in a real run. |
| Stage D/E zero-path claims lacked a positive control assertion; guard claims were emitted unconditionally; stage D over-claimed the internal guard. | `PH_C_MAIN >= CONTROL_N` is asserted in C, D, D2, E, F and G. Guard claims are derived from the observed stage status. Stage D is worded as "both per-prefix guards present"; independent internal-guard discrimination remains the off-device D2 test. |
| Payload tags lacked the run identity. | Tags and listener queries now include `RUN_TAG`. |
| Missing tests for R3 monotonic admission, the R3 recovery wrapper and terminal retention after a failed route deletion. | Added to `test-r3.sh` and `test-recover.sh`; the R3 wrapper's kill-based fallback and lock release are exercised. |
| Cleanup exit-code documentation and input validation; watchdog teardown accepted `LoadState=loaded`; recovery pidfile could remain; matrix evidence-root ordering; kernel attribution in the recovery notes. | Exit codes documented and `IDEV`/`PDEV` validated; teardown requires a positive `ActiveState=inactive` for both units (after `reset-failed`); the recover wrapper removes its pidfile via an exit/signal trap; the matrix creates its evidence root only when executed; the sibling-deletion observation is attributed to generic Linux 6.8, not the target. |

## 2. Second review — blocking issues

| Finding | Disposition |
|---|---|
| The generalized verifier-name gate derived `r3-canary` and required a non-existent `r3-canary-verify-clean.sh`, breaking the R2 and R3 canary paths before mutation. | Corrected to `phase=${phase%-canary}`, requiring `r2-verify-clean.sh` / `r3-verify-clean.sh`. A regression test checks the derivation and the source form. |
| Removing the target neighbour write left a stale target cache unrepaired; the harness masked it by flushing the cache. | Endpoint MACs are pinned at creation, so a stale cache names the same endpoints. The harness flush was removed so baseline→execute exercises the retained cache. |
| Watchdog teardown treated `LoadState=loaded` as active, and an empty read as stopped. | Teardown now stops, resets failed state, and requires two positive `ActiveState=inactive` lines; an unreadable/empty read is a failure. |
| The renamed recover pidfile matched the staging-file check and could remain after a kill. | The wrapper removes it on exit, interrupt and termination. |
| Evidence hashes in the results documents were stale; regenerating the R1 manifest superseded the executed R2 binding. | The A–G/matrix tables are marked as the historical executed binding and the frozen review-gate hashes are referenced from the manifest. The superseded R2 candidate is retired in place; its historical executed binding remains reproducible from git history at `f05803d`. |
| `SADR_QUAL_APPROVED_IF` was inert; the total used round-to-nearest; the R3 lock assertion was vacuous; manual-fallback drift was untested. | The candidate binds `approved_egress_interface: vxlan900` and the profile exports it; the total is ceiled; the R3 recovery stub holds the lock while hanging; `test-manifest.sh` compares the manual fallback to the resource manifest. |

## 3. Evidence posture

* The A–G and 36-scenario matrix results in `docs/phase-vii-b/offdevice-results.md` and
  `docs/phase-vii-b/recovery-faults.md` were originally produced on the pre-review executable
  binding. The frozen review-gate binding was re-run on 2026-12-01: A–G **PASS** (result JSON
  SHA-256 `6d6f770c…`) and matrix **33/36**. The three matrix failures are a harness cascade after
  the controller-kill scenario with the deterministic endpoint MACs; each scenario passes in
  isolation. The historical 36/36 matrix remains on the pre-review binding. The full frozen-binding
  matrix is not clean; the target mutation decision requires the maintainer to accept this posture
  or require a harness fix and full re-run.
* `make test` is the regression evidence for the frozen review-gate binding: lint, 642 unit tests
  and the full qualification suite are green.
* Read-only target readiness passed: baseline, table/priority availability, synthetic containment,
  timing (1.16 s average and 1.26 s maximum; 95 s + 15 s = 110 s ≤ 120 s; conservative 1.4 s model
  119 s) and a fresh operator attestation (`docs/phase-vii-b/readiness.md`). Execution confirmation
  is pending.
* The target mutation, protected-state comparison and the actual watchdog/recovery run remain
  separate gates. No production mutation has been performed.

## 4. Residual limits

* Generic Linux 6.8 / systemd 255, not EdgeOS 3.0.1 / kernel 4.14.54-UBNT / systemd 232.
* The SSH transport in the off-device harness is simulated.
* G1a, G1d and G2 remain unresolved release gates; R3 does not close them.
