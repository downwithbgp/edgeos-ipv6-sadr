# Phase VI-G — one renewed R2 attempt: stage B failure, exact recovery, corrected harness

**Status:** one additional R2 production mutation session was executed and **failed at stage B**. Stage A
passed; the mutation boundary was crossed at `2026-11-28T23:48:45Z`; deployment passed; the device
watchdog was armed for the 150 s horizon. The source-specific route-get was checked before the lookup
rule was installed, while the terminal rule was already present, so it returned unreachable. Stages
B-F did not complete. The teardown then **falsely passed**: an uninitialized `RULE_ABSENT` made its
integer tests fail, the cleanup script was skipped, and the watchdog was stopped and the runtime
directory removed while the terminal rule and both table routes remained. An **exact manual
recovery** removed the unicast route, the guard, and the terminal rule last; the unified external
verifier then returned 0; production invariants were restored. The after-snapshot capture is
timestamped 23:52:22Z, after the 23:51:15Z watchdog horizon and the 23:51:45Z 180 s window, so
**cleanup/deadline compliance failed for this run**: the false teardown stopped the watchdog and the
recovery is not proven inside the authorized window. The authorization is consumed and retired. **No
retry was made.** R2 is **not qualified**; R3 is **not ready**.

The two harness defects are fixed off-device and the manifest is re-frozen for any future
authorization. Hardware acceleration remains **UNKNOWN**; G1d remains release-blocking; PR #1 remains
draft and unmerged; no tag or release was published.

## 1. Authorization and environment

| Item | Value |
|---|---|
| Authorization | `docs/r2-authorization-vig.json` |
| `not_before` | 2026-11-28T23:47:46Z |
| `not_after` | 2026-11-28T23:57:46Z (not_before + 600 s) |
| Maximum mutation window | 180 s, including cleanup |
| Device watchdog horizon | 150 s from the mutation boundary, final 30 s controller reserve |
| Executed adapter | `8f79b42af3e2495beb19c42f4c5ec38871e2b3587f7d6a462e6ad0c2960b801a` |
| Executed manifest | `f6674d75831efac288dede1702a086a63832593376e1807d07c1d753ab7a45f6` |
| Consumed | 2026-11-28T23:48:45Z at the mutation boundary |
| Status | retired; rejected by `authorization.py` |

The management access, `vxlan900c` lab peer, target `vxlan900` and neighbour-cache refresh from
Phase VI-F were reused. The profile, adapter, recovery path and external verifier use one explicit
SSH context (`-q -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=yes
-o UserKnownHostsFile=<explicit> -i <identity>`); no component relies on sudo's effective HOME.
Management and underlay addresses are withheld.

## 2. Standalone and in-session A1

- **Standalone A1:** PASS 2026-11-28T23:40:47Z–23:41:16Z with adapter `8f79b42…` (the then-current build): 10/10 matching,
  5/5 control, main path E1 → router → E2, E3 zero; stage0 4 s, stage1 21 s, stage A 4 s; no mutation
  boundary, no residue.
- **In-session A1 (stage A):** PASS 23:48:42Z–23:48:45Z: 10/10 matching, 5/5 control through the
  unmodified main table; E1 16 frames, E2 15, E3 0; listener 10 + 5.

## 3. Execution timeline

| Event | UTC | Detail |
|---|---|---|
| Adapter start | 23:48:16 | privilege, stage0, stage1 pass |
| Stage A complete | 23:48:45 | 10/10 matching, 5/5 control |
| Mutation boundary / authorization consumed | 23:48:45 | deadline 23:51:15Z (150 s); 180 s window to 23:51:45Z |
| Deploy complete | 23:48:52 | runtime directory, install/cleanup hash-verified |
| Watchdog armed | 23:48:55 | `fires_in=141s` (computed at ~23:48:52), AccuracySec=1s, deadline 23:51:15Z |
| Stage B failed | 23:49:04 | `lookup does not resolve via the synthetic provider next hop: RTNETLINK answers: Network is unreachable` |
| Device teardown (false pass) | 23:49:04–23:49:09 | cleanup skipped; timer stopped; runtime directory removed |
| Manual exact recovery | from 23:49:22 | unicast, guard, terminal last; verifier 0 |
| After-snapshot capture | 23:52:22 | outside the 23:51:15Z horizon and 23:51:45Z window |
| Authorization expires | 23:57:46 | independent of the mutation window |

The failure itself (23:49:04Z) was inside the 150 s horizon. The false teardown stopped the watchdog at
23:49:09Z, so device-local recovery was not available for the remaining interval. The manual recovery
began after the 23:49:22Z state check; the after-snapshot capture is timestamped 23:52:22Z, after both
the 23:51:15Z horizon and the 23:51:45Z 180 s window. **Completion of the cleanup inside the
authorized window is therefore not established; deadline and recovery compliance failed for this
run.** The fixed teardown retains the watchdog and runtime directory when the owned state remains.
The exact completion time of the recovery deletions and the verifier-0 run was not captured; the
documented bound is the after-snapshot capture at 23:52:22Z. The conservative compliance verdict is
therefore **FAIL**.

## 4. Stage results, paths and termination evidence

| Stage | Result | Notes |
|---|---|---|
| A | pass | 10/10 matching, 5/5 control; main path E1 → router → E2 |
| B | **fail** | terminal rule installed; guard and unicast installed; lookup not installed; source-specific route-get rejected by the terminal rule |
| C-F | not run | no provider probes, no table/terminal withdrawal evidence |

- **RPDB-level terminal evidence:** after the terminal rule `21031` was installed, the guarded
  source-specific route-get returned terminal (no gateway; unreachable), which is the expected
  terminal-guard behaviour. This is RPDB-level evidence only.
- **Table-level terminal evidence (stages C/D): not produced.**
- **Provider path: not exercised.** The stage B probes never ran; E3 captured zero.
- **Per-phase packet counts:** A matching 10 / control 5; B-F matching 0 / control 0.
- **Exact owned transitions:** terminal rule `21031`; table `10001` unicast
  `fd42:900::a2 via fd42:900::a4 dev vxlan900 proto 194 metric 1024`; table guard
  `unreachable default dev lo proto 194 metric 4096 error -148`; lookup `21030` absent.
- **False teardown:** timer stopped, runtime directory removed, terminal rule and both table routes
  left in place. The adapter reported `lookup/table/terminal absent; timer=pass; runtime=pass`.
- **Manual exact recovery:** unicast deleted (table left the guard), guard deleted (table empty,
  `proto 194` none), terminal rule deleted last (no `21030`/`21031`); no flush, no foreign object
  touched; protected rules `10410–10414` = 5 and table `41913` = 2 throughout.

## 5. Defects and correction

1. **Stage B sequencing.** The source-specific route-get was checked after installing the terminal
   rule and before installing the lookup rule, so the check could only see the terminal rejection.
   The lookup is now installed before the source-specific route-get/table checks.
2. **False teardown verdict.** `RULE_ABSENT` was initialized empty. On a stage B failure the teardown's
   `[ "$RULE_ABSENT" -ne 1 ]` tests raised "integer expression expected", the cleanup-script block was
   skipped, the watchdog was stopped and the runtime directory removed. `RULE_ABSENT` is now `0`, the
   three checks use `${RULE_ABSENT:-0}`, and a failed cleanup retains the watchdog and runtime
   directory (the recovery path) instead of reporting a pass.
3. **Regression coverage:** a behavioral privilege-scope model (the old `install && rm && sha256sum`
   chain fails unprivileged; the single privileged `sh -c` succeeds); the stage B lookup-before-
   route-get order; the teardown-state initialization/defensive checks; and the cleanup script
   against the target's actual rendering (bare host route, `unreachable default dev lo … error
   -148`). `r2` suite **37/0**; `make test` green.

The false teardown verdict is preserved here; it is not rewritten by the later successful manual
verification. The independent verifier's success establishes the actual cleanup, not the original
teardown verdict.

## 6. Restoration, cleanup and invariants

| Check | Result |
|---|---|
| rules `21030`/`21031` | absent |
| selector `fd42:901::a1` in rules/routes | absent |
| table `10001` | empty |
| `proto 194` routes | none |
| watchdog timer | not found / inactive |
| `/run/sadr-r2-*` runtime directory | absent |
| `/tmp/.sadr-r2.*` staging file | absent |
| protected rules `10410–10414` | 5 |
| table `41913` | 2 routes |
| controller namespaces / macvlans | absent |
| `rules` / `config.boot` / `dpkg -l` | byte-identical to the pre-run snapshots |
| `ip -6 route show table all` | only normal kernel/RA expiry counters differ |
| external verifier | initially failed on residue; **0 after the exact manual recovery** |
| deadline / recovery compliance | **FAIL** — installs 23:48:55–23:49:04 inside; false teardown stopped the watchdog 23:49:09; manual recovery after 23:49:22; after-snapshot 23:52:22, outside the 23:51:15Z horizon and 23:51:45Z window; completion/verifier time not captured |

## 7. Artifacts and manifests

| Artifact | Executed (consumed, retired) | Corrected (not authorized) |
|---|---|---|
| `r2-canary.sh` | `8f79b42…b801a` | `da5ac10c…bc5f5` |
| `r2-cleanup.sh` | `eaecdf25…569e` | `eaecdf25…569e` |
| `r2-install.sh` | `841a1c9f…f737a` | `841a1c9f…f737a` |
| `profile.sh` | `f121cea2…27748` | `20dc2cbb…3cc3` |
| manifest | `f6674d75…a45f6` | `5baf0326…c746` |

The retired authorization binds the executed manifest and adapter. The corrected manifest is for a
future authorization only; it is **not** an executed or authorized binding.

## 8. Independent verdicts

- **Experiment:** FAIL — stage B did not complete; stages B-F not run.
- **Orchestration:** FAIL — the profile is incomplete (canary fail, stage B fail).
- **Cleanup:** the adapter's device verdict was a **false pass**; the independent external verifier
  failed on the residue; after the exact manual recovery the independent verifier returns 0. The final
  state is clean, but the automated cleanup verdict for the run is fail and the recovery is not proven
  inside the authorized window (after-snapshot 23:52:22Z).

## 9. R3 readiness

**R3 is not ready.** The provider-table probes and the table-level terminal rejection were not
produced, so the evidence R3 depends on does not exist. A corrected R2 run under a fresh
authorization bound to manifest `5baf0326…c746` is required first. No R3 execution is authorized.

## 10. Commits and CI

| Commit | Contents |
|---|---|
| `82e3de4` | Pre-execution corrections: boundary-anchored watchdog, unified SSH context, behavioral privilege test; manifest `f6674d75…` |
| `e9c6b74` | Renewed Phase VI-G authorization (consumed; retired) |
| `aaf2b08` | Stage B ordering, teardown state initialization, three targeted regressions; manifest `4d51d633…` |
| `85596b5` | Profile whole-run timeout beyond the preamble and matching rc=124 message, test-pipeline hardening and tripwires; re-frozen manifest `5baf0326…` (the adapter file was omitted here and restored in `956de99`) |
| `956de99` | Adapter post-lookup terminal re-assertion, provider/lookup message and authorized-window comment; restores the manifest/file binding |
| `4dd3b93` | This record, retired authorization, R3 readiness, VI-E/VI-F binding refresh |
| the CI record | Phase VI-G CI conclusions: `956de99` green; the `4dd3b93` manifest-binding failure preserved |

Both triggers at the corrected head `956de99` are green: push
[`46206238653`](https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206238653) and pull
request #1 [`46206243058`](https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206243058),
with `lint-and-unit`, `netns` and `package` all success.

The intermediate docs head `4dd3b93` failed both triggers in `lint-and-unit` (push
[`46206203589`](https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206203589), PR
[`46206208638`](https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206208638)) because
`85596b5` committed the re-frozen manifest without the adapter file it binds; `netns` and `package`
passed. The failure is preserved as a real CI result; `956de99` restores the binding and is the
green executable head. The CI record commit is documentation only.

## 11. Scope freeze

No R3 execution, package installation, migration, firewall exception, hardware-acceleration change,
FOE manipulation, BGP withdrawal or reboot. `main`, table `10000`, table `41913` and rules
`10410–10414` were not modified; the controller `vxlan903` was untouched. PR #1 remains draft and
unmerged; no tag or release was published. Acceleration UNKNOWN; G1d release-blocking;
Request C and G2 remain unresolved.
