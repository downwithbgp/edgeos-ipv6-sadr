# Phase VI-E — R1 closure, R2 readiness, compatibility review

**Status:** R1 dataplane qualification **PASS** with a separate orchestration failure. R2 is
narrowed and implemented off-device but **NOT EXECUTED** — it stopped at documented gate failures.
The compatibility review and refined request C are complete. **R3 is not authorized, not prepared
for execution and not run.** No production mutation was performed in this phase. PR #1 remains
draft and unmerged; no tag or release was published.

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
| R2 implementation | **PASS off-device** — adapter, install, cleanup, 22/0 regression tests, timing model fits (97 s vs 120 s) |
| R2 execution | **NOT EXECUTED** — no authorization record, no usable device credential, VI-D lab VXLAN absent |
| Compatibility boundary | **PASS at activation / NOT ENFORCEABLE at runtime** — G1d stays release-blocking pending explicit maintainer acceptance or an authorized mechanism |
| Request C | **REFINED, NOT AUTHORIZED** — proc/hook relationship and bound-flow bypass now source-backed; commit/restart/reboot remains unestablished |
| R3 | **NOT AUTHORIZED** — narrow request prepared only |

## 3. Commits and CI

Code head at the end of Phase VI-E: `d26a11b`, plus this document's commit.

| Commit | Contents |
|---|---|
| `9d58640` | R1 closure from retained evidence (docs) |
| `d89e21b` | Harness result handling: durable results, SIGPIPE-safe, separate verdicts, per-phase counters, 5 regression tests |
| `2bdd924` | R2 narrowed and implemented: `r2-canary.sh`, `r2-install.sh`, `r2-cleanup.sh`, `probes.sh`, 22/0 tests, manifest re-bound |
| `d26a11b` | R2 execution gate report (not executed) |
| `e26a4b9` | Compatibility failure-scenario review and refined request C |

Current executable binding (from `docs/r1-execution-manifest.json`, manifest
`c58cc80b2d5dcf32de6c93afe041f3909ca6ac60b4a97ed0b35a82d640cb88bc`):

```
ceb8ee78d404e1a64e0a6f1fba17799550f251acffa67c8ac4104967858f86f8  qualification/adapters/r2-canary.sh
2687195d696004a2007b409f6d3f4c6faff3618e7a3545a06f5e13300dacf44a  qualification/adapters/r2-install.sh
811cac03743908b1a0ec9ad4d706a7e3c4d00d9beedd5aa6f0fc7a20919dba43  qualification/adapters/r2-cleanup.sh
7de3a096e4f68e4f52f8712138f768a0438134d149f4b27a207b9a28460f8942  qualification/lib/probes.sh
9e6ed7266ad9e57ddc5e1353815098fe50c63e7ec339ac00410413fd17adb134  qualification/adapters/r1-canary.sh
```

These are **not** an executed binding: no R2 mutation ran, so no authorization consumed them.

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
