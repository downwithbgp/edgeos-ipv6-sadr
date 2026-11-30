# Phase VI-E — R1 closure, R2 readiness, compatibility review

**Status:** historical Phase VI-E record. At the end of this phase R1 dataplane qualification was
**PASS** with a separate orchestration failure, R2 was narrowed and implemented off-device but
**NOT EXECUTED**, and R3 was not authorized. Later phases superseded the execution status: R2
**PASSED on the target in Phase VII-A** (`f05803d`), and R3 is **conditionally authorized and in
preparation in Phase VII-B** (not executed). The dispositions below describe the state at the end
of Phase VI-E and are retained as history. No production mutation was performed in this phase.
PR #1 remains draft and unmerged; no tag or release was published.

## 1. Deliverable index

| § | Deliverable | Where |
|---|---|---|
| 1 | R1 final evidence-based disposition | [`r1-closure.md`](r1-closure.md) |
| 2 | Harness result-handling corrections and regression evidence | [`harness-corrections.md`](harness-corrections.md) |
| 3 | Exact executed R2 resource manifest | [`r2-request.md`](r2-request.md) §2 — **defined, not executed** |
| 4 | Actual R2 stage-by-stage packet counts | **none — R2 did not run**; see [`r2-execution-gate.md`](r2-execution-gate.md) |
| 5 | Provider-table and terminal RPDB results | **none — R2 did not run** |
| 6 | Production mutation timeline and deadline compliance | **none for R2**; R1 timeline in [`r1-closure.md`](r1-closure.md) §3 |
| 7 | Verified cleanup and invariant comparison | **none for R2**; R1 in [`r1-closure.md`](r1-closure.md) §5 |
| 8 | Compatibility implementation review findings | [`compatibility-review.md`](compatibility-review.md) |
| 9 | Updated request C | [`request-c.md`](request-c.md) |
| 10 | Exact commits and CI conclusions | §3 below |
| 11 | Narrow R3 authorization request | [`r3-request.md`](r3-request.md) |

## 2. Dispositions

| Item | Disposition |
|---|---|
| R1 dataplane | **PASS** — A1 20/20+10/10, B 0/20+10/10, A2 20/20+10/10, exact deletion verified, all cleanup layers pass, invariants unchanged |
| R1 orchestration | **FAIL, kept separate** — foreground cap then SIGPIPE (rc=141) after every stage completed; the original adapter result and the Phase VI-C failure are preserved unmodified |
| R2 implementation | **PASS off-device** — adapter, install, cleanup, 22/0 regression tests; the timing model was corrected in Phase VI-F to 73.5 s + 15 s = 88.5 s against the 90 s device deadline (the earlier 97 s vs 120 s comparison is superseded) |
| R2 execution | **NOT EXECUTED at VI-E** — later **PASS on target** in Phase VII-A (`f05803d`); see `docs/phase-vii-a/REPORT.md` |
| Compatibility boundary | **PASS at activation / NOT ENFORCEABLE at runtime** — G1d stays release-blocking pending explicit maintainer acceptance or an authorized mechanism |
| Request C | **REFINED, NOT AUTHORIZED** — proc/hook relationship and bound-flow bypass now source-backed; commit/restart/reboot remains unestablished |
| R3 | **NOT AUTHORIZED at VI-E** — later conditionally authorized and in preparation in Phase VII-B; not executed; see `docs/phase-vii-b/design.md` |

## 3. Commits and CI

Code head at the end of Phase VI-E: `d26a11b`, plus this document's commit.

| Commit | Contents |
|---|---|
| `9d58640` | R1 closure from retained evidence (docs) |
| `d89e21b` | Harness result handling: durable results, SIGPIPE-safe, separate verdicts, per-phase counters, 5 regression tests |
| `2bdd924` | R2 narrowed and implemented: `r2-canary.sh`, `r2-install.sh`, `r2-cleanup.sh`, `probes.sh`, 22/0 tests, manifest re-bound |
| `d26a11b` | R2 execution gate report (not executed) |
| `e26a4b9` | Compatibility failure-scenario review and refined request C |

Corrected executable binding for a future R2 authorization (from
`docs/r1-execution-manifest.json`, manifest
`5baf0326dd81dde89a12df35a6aba35aef9f87116c34d55d27212684e2c3c746`):

```
da5ac10c57da699104432d7139b16c209c14ca238c294155114b3cdf604bc5f5  qualification/adapters/r2-canary.sh
841a1c9f364ac3d4d1a127333f11c883dabcf552e8a423033b1a76d9887e737a  qualification/adapters/r2-install.sh
eaecdf2511c5a9a33be413523da3b5fac2e4d4c71545f8c1e2f8ca7b4da3569e  qualification/adapters/r2-cleanup.sh
7de3a096e4f68e4f52f8712138f768a0438134d149f4b27a207b9a28460f8942  qualification/lib/probes.sh
9e6ed7266ad9e57ddc5e1353815098fe50c63e7ec339ac00410413fd17adb134  qualification/adapters/r1-canary.sh
```

The Phase VI-G R2 attempt used the retired authorization's binding (manifest `f6674d75…`,
`r2-canary.sh` `8f79b42…`); stage A passed, stage B failed before the provider probes, and
cleanup/deadline compliance failed for that run. The corrected manifest is **not** an executed or
authorized binding. No provider-table qualification is claimed.

Local gates at each commit: `make test` green (unit 642 assertions, qualification cleanup 33/0,
r2 22/0, identity 14/0, manifest 4/4), `make lint` clean, shellcheck clean, documentation-address
hygiene clean. CI conclusions are recorded in [`../ci-evidence.md`](../ci-evidence.md) §13.

## 4. Historical artifacts preserved

- The VI-C and VI-D authorization records and the VI-D `adapter-result.json` are unmodified.
- The Phase VI-C failure remains its own record and is not reclassified.
- Only the *candidate* manifest was regenerated, to bind the new R2 executables.

## 5. Scope freeze honoured

No R3 execution, no package installation, no production migration, no firewall exception, no global
offload change, no HWNAT/procfs/register/FOE modification, no BGP withdrawal, no reboot. Table `41913`
and rules `10410–10414` were never touched. PR #1 stays draft; nothing was tagged or released.
