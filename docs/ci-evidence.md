# CI and reproducibility evidence

**Status:** actual GitHub Actions observation for implementation commit `160b493` on
`feat/v0.1.0`. This is not target-hardware evidence. No release was published and PR #1 remains a
draft.

## 1. Repository and pull request

| Item | Value |
|---|---|
| Repository | `downwithbgp/edgeos-ipv6-sadr` (public) |
| Baseline branch | `main` at `4af7bb4` |
| Implementation branch | `feat/v0.1.0` at `160b493` |
| Draft PR | <https://github.com/downwithbgp/edgeos-ipv6-sadr/pull/1> |
| Merge status | **not merged**; draft |
| Workflow | `.github/workflows/ci.yml` |
| Permissions | `contents: read` |
| Checkout action | `actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683` (v4.2.2) for the runs below; Phase IV pins `3d3c42e5aac5ba805825da76410c181273ba90b1` (v7.0.1) |

## 2. Actual workflow results

| Trigger | Run | Result | Jobs |
|---|---|---|---|
| push `main` (`4af7bb4`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46006106207> | success | lint/unit; netns **65/0** |
| push `feat/v0.1.0` (`160b493`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46006108178> | success | lint/unit **599**; netns **145/0**; package |
| pull request #1 | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46006120949> | success | lint/unit **599**; netns **145/0**; package |

The PR run exercised the actual `pull_request` trigger, not only a branch push. The package job ran
the lifecycle, artifact and two-build reproducibility scripts. Netns results are generic-Linux
evidence only.

## 3. Package hash comparison

| Artifact | SHA-256 |
|---|---|
| Local build (Debian stable-slim container) | `9e45b9c18b38c8c3cf485b61f3926a366d7ac876e37b1acf2b1f963d4e546f5c` |
| CI push run, first build | `9e45b9c18b38c8c3cf485b61f3926a366d7ac876e37b1acf2b1f963d4e546f5c` |
| CI push run, second build | `9e45b9c18b38c8c3cf485b61f3926a366d7ac876e37b1acf2b1f963d4e546f5c` |
| CI PR run, first build | `9e45b9c18b38c8c3cf485b61f3926a366d7ac876e37b1acf2b1f963d4e546f5c` |
| CI PR run, second build | `9e45b9c18b38c8c3cf485b61f3926a366d7ac876e37b1acf2b1f963d4e546f5c` |

Artifact validation passed **20/20** in both CI package jobs; package lifecycle passed in the local
and CI runs. Package size is 26,600 bytes (`Installed-Size` 157 KiB).

## 4. Build environment

| Item | Observed value |
|---|---|
| Source commit | `160b493cadf2e9b91e1fc4eb8187ca7d1537db9d` |
| CI runner | GitHub `ubuntu-latest`, Ubuntu resolute archive |
| CI build dependencies | `build-essential`, `debhelper 13.31ubuntu1`, `dpkg-dev`, `fakeroot` |
| Local build | `debian:stable-slim` container, `build-essential`, `debhelper`, `dpkg-dev`, `fakeroot` |
| Epoch | `SOURCE_DATE_EPOCH=1764200000` |
| Package version | `0.1.0` (`Architecture: all`) |

## 5. Reproducibility scope

The observed guarantee is empirical and bounded:

- Two independent builds in the **same CI environment** from the same committed source and
  `SOURCE_DATE_EPOCH` produced byte-identical `.deb` files.
- A local build in a **Debian stable-slim container** and the GitHub Ubuntu environment produced the
  same hash for this source/packaging revision.
- This does not guarantee identical bytes across arbitrary Debian/Ubuntu releases, `dpkg`,
  `debhelper`, `gzip`, filesystem ordering or different `SOURCE_DATE_EPOCH` values.
- There is no cryptographic signing, in-toto/SLSA attestation or external artifact store. The hash is
  a build-integrity comparison, not release provenance.
- The package installs no router configuration and does not perform hardware qualification.

## 6. Publication-sensitive review

The tracked tree was inspected before the initial push: no credentials, private keys, router
configurations, firmware archives or captured operational data were found. The repository was public
and empty before the baseline/feature push. The CI workflow has read-only repository permissions and
no release/publish step.

## 7. Remaining CI gates

- A final CI run is required after any further implementation changes; the runs above cover
  `160b493` only.
- The draft PR must not be merged.
- Tagging, release publication and artifact signing remain prohibited until hardware qualification
  and separate authorization.

## 8. Final review-fix build and CI

The post-review implementation is on `feat/v0.1.0` at `db7b64b` (docs/evidence commits follow). Final
GitHub Actions runs:

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`db7b64b`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46011133378> | success: unit **619**, netns **145/0**, iproute2 parity **9/0**, package |
| pull request #1 (`db7b64b`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46011139256> | success: unit **619**, netns **145/0**, iproute2 parity **9/0**, package |

The final package job produced the same hash in both builds and both runs:

`f3bcd7c2bb50765b668703c52355370782c6bd254cface89059ce5fe8d38a93f`

That is byte-identical to the local review-fix build. Artifact validation was **20/20**; package
lifecycle checks were **13/13** locally and the same lifecycle scripts ran in the CI package job.
Package size is 26,982 bytes (`Installed-Size` 157 KiB).

The earlier `160b493` runs above remain historical. The final code commit for the v0.1.0 candidate is
`db7b64b`; the Phase IV commits after it add qualification tooling and documentation only and do not
change the product package. The PR remains draft and unmerged; no release was published.

## 9. Phase IV runs on the production-aware head

Phase IV adds the qualification profile layer and planning/evidence docs. The workflow was repinned
to `actions/checkout` `v7.0.1` (Node 24) in the same phase. GitHub Actions on the Phase IV head
(`5da9759`) both succeeded, with all three jobs green:

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`5da9759`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46020441263> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`5da9759`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46020448297> | success: `lint-and-unit`, `netns`, `package` |

The same tree was verified locally before the push: `make lint`, `make test` (619 unit/property/
failure assertions plus the qualification plan/profile gates), package lifecycle **13/13**, netns
**145/0**, iproute2 parity **9/0**, and `make test-perf`. Job log text is not reproduced here
(the logs API requires authentication); the recorded evidence is the job conclusion plus the local
run of the same commands.

Phase IV changes no product source or package content. The package hash for the v0.1.0 candidate
remains `f3bcd7c2bb50765b668703c52355370782c6bd254cface89059ce5fe8d38a93f`; later commits after the
code head `db7b64b` are qualification tooling and documentation. PR #1 remains draft and unmerged;
no release was published.

## 10. Phase V-A runs (production-aware R1 preparation)

Phase V-A adds the R1 adapter, device-local cleanup, authorization binding and tests. GitHub Actions
on the Phase V-A head (`e5ff8fb`) both succeeded, with all three jobs green:

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`e5ff8fb`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46028355899> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`e5ff8fb`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46028363022> | success: `lint-and-unit`, `netns`, `package` |

Local evidence for the same tree: `make lint`; `make test` (619 unit/property/failure assertions plus
the qualification gates: profile/authorization 42 assertions and cleanup 13/13); package lifecycle
13/13; netns **145/0** plus the R1 A/B/A simulation **8/8**; iproute2 parity 9/0. Job log text is not
reproduced (the logs API requires authentication); the recorded evidence is the job conclusion plus
the local run of the same commands.

No product source or package content changed in Phase V-A. The package hash for the v0.1.0 candidate
remains `f3bcd7c2bb50765b668703c52355370782c6bd254cface89059ce5fe8d38a93f`. PR #1 remains draft and
unmerged; no release was published. No production mutation was performed: R1 is a proposal only.

## 11. Phase V-C runs (R1 harness stabilization and A1 firewall block)

Phase V-C fixes the Stage 0 abort, adds the structured result/manifest/baseline path, and records the
real A1 firewall block. The first post-change commit `f79b65b` exposed a CI-only shellcheck version
difference: `lint-and-unit` failed on SC2329 (indirect trap functions in `r1-canary.sh`); `netns` and
`package` succeeded. The file-level suppression in `67d9ac5` fixed it.

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`f79b65b`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46049934941> | failure: `lint-and-unit` SC2329; `netns`/`package` success |
| pull request #1 (`f79b65b`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46049942128> | failure: `lint-and-unit` SC2329; `netns`/`package` success |
| push `feat/v0.1.0` (`67d9ac5`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46051940367> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`67d9ac5`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46051946359> | success: `lint-and-unit`, `netns`, `package` |

Local evidence for `67d9ac5`: `make lint`; `make test` (619 unit/property/failure assertions plus
qualification: profile/baseline/preflight/mutating result paths, cleanup 19/19, identity 14/14,
manifest 4/4); package lifecycle and reproducibility; netns **145/0** plus R1 simulation **10/0**.
The final V-C execution manifest is `aec39bda36bc25a422cfcd334f8e9ca2e080a1a64b2cd777ce0adaec3cf00b5f`;
Phase VI-B later regenerated it to `a0c2367631c8c33ea77f94f086aa10c7b64bc0a65bcaef319f076d16886c8ae0`
after the retired-candidate refusal; the CI runs recorded here remain bound to the V-C manifest.
the standalone A1 baseline is recorded in `docs/r1-execution-evidence.md` (Stage 0/1 pass; A1
0/20 matching + 0/10 control; SERVERv6_IN-30 107→137; no mutation; R1 not run). No product
source/package content changed in Phase V-C; the package hash remains
`f3bcd7c2bb50765b668703c52355370782c6bd254cface89059ce5fe8d38a93f`. PR #1 remains draft and
unmerged; no release was published.

## 12. Phase VI-D runs (R1 completion and acceleration compatibility)

Phase VI-D completes the lab-VXLAN R1 (A1/B/A2 + all cleanup layers), adds the conservative
acceleration compatibility boundary and packages the detector, and prepares the G1a–G1e/G2, request C
and R2 documents.

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`6d65e83`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46097789920> | success: `lint-and-unit`, `netns` (5m3s), `package` (33s) |
| pull request #1 (`6d65e83`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46097794106> | success: `lint-and-unit`, `netns`, `package` |

Local evidence for `6d65e83`: `make test` (11 unit files / 642 assertions; qualification cleanup
28/0, identity 14/14, manifest 4/4), `make test-package` (package lifecycle 13/0, reproducible build
and artifact validation), shellcheck clean. The executed VI-D R1 binding is adapter `7b4322ca…`,
cleanup `3c329ca6…`, install `dc5e4e4d…`, manifest `4be0761b…`; post-run harness corrections
produced the current files (adapter `00d8880b…`, manifest `1d1b0b43…`, cleanup/install unchanged) as
recorded in the phase documents. R1 dataplane: A1 20/20 + 10/10, B 0/20 + 10/10, A2 20/20 + control
20; rule/timer/runtime/controller cleanup pass; the adapter result reports fail only on external
SIGPIPE (rc=141) after completion; acceleration UNKNOWN. PR #1 remains draft and unmerged; no
release was published.

## 13. Phase VI-E runs (R1 closure, R2 readiness, compatibility review)

Phase VI-E closes R1 from the retained evidence, corrects the harness result handling, narrows and
implements R2 off-device, reviews the acceleration compatibility boundary against the vendor source
and refines request C. **No production mutation was performed:** R2 stopped at documented gate
failures (no authorization record, no usable device credential, VI-D lab VXLAN absent) and is
recorded as not executed.

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`51cb005`, code head) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46169495347> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`51cb005`, code head) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46169500194> | success: `lint-and-unit`, `netns`, `package` |
| push `feat/v0.1.0` (`b4c72ea`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46170004470> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`b4c72ea`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46170010675> | success: `lint-and-unit`, `netns`, `package` |

Commits after `b4c72ea` in this phase are documentation only and do not change the executable
binding, so the CI evidence above covers the code head that R2's authorization would bind.

Local evidence for `51cb005`: `make test` green (unit 642 assertions; qualification cleanup 33/0,
r2 29/0, identity 14/0, manifest 4/4), `make lint` clean, shellcheck clean, documentation-address
hygiene clean. The independent review of the branch found two blocking R2 defects (a `--step`
withdrawal closing the device-local install window, and teardown removing the runtime directory and
stopping the recovery timer before deleting the owned rules) plus six should-fix items; all were
corrected in `51cb005` before the push, so no CI run ever exercised the defective sequence.

Commits in the phase:

| Commit | Contents |
|---|---|
| `9d58640` | R1 closure from the retained VI-D evidence |
| `d89e21b` | Harness result handling: durable results, SIGPIPE-safe, separate verdicts, per-phase counters |
| `2bdd924` | R2 narrowed and implemented off-device with 22 regression tests |
| `d26a11b` | R2 execution gate report (not executed) |
| `e26a4b9` | Compatibility failure-scenario review and refined request C |
| `dcb6563` | Phase VI-E deliverable index and narrow R3 request |
| `51cb005` | Independent-review corrections to the R2 sequence and the harness contract |

Acceleration classification remains **UNKNOWN** for the lab-VXLAN path. G1d remains release-blocking.
PR #1 remains draft and unmerged; no tag or release was published.

## 14. Phase VI-F runs (access, baseline, one renewed R2 attempt)

Phase VI-F restored management access and the lab topology, measured the target latency, ran a
successful standalone baseline, issued and consumed one renewed R2 authorization, and executed R2
exactly once. Stage A passed (10/10 matching, 5/5 control); deployment failed on a transfer
privilege defect before any rule or route was installed, so stages B-F did not run. Cleanup,
runtime removal and production invariants were verified; the authorization is retired. The harness
was corrected and the manifest re-frozen for a future authorization. No retry was made.

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`c3e207f`, executable head) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46200177958> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`c3e207f`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46200182433> | success: `lint-and-unit`, `netns`, `package` |

Commits in the phase: `6a1e959` (path/timing correction), `1c2f2c6` (standalone baseline record),
`267a64e` (authorization window, retired), `9d57a5c` (transfer fix and corrected manifest),
`c3e207f` (Phase VI-F record, VI-D clarification, R3 readiness).

Local evidence at `c3e207f`: `make test` green (lint, unit, qualification r2 30/0, identity 14/0,
manifest 4/4). The executed R2 binding was adapter `95451fb1…`, cleanup `eaecdf25…`, install
`841a1c9f…`, manifest `315f27a1…`; the corrected binding at the VI-F time was adapter `331c55da…`/manifest `52adfe0d…`; it is superseded by §15 (adapter `da5ac10c…`/manifest `5baf0326…`). The consumed authorization is
`docs/r2-authorization-vif.json` (`status: retired`, consumed 2026-11-28T22:37:39Z).

Acceleration remains **UNKNOWN** for the lab-VXLAN path; G1d remains release-blocking; R3 is not
ready because the provider-table and terminal-guard evidence does not exist. PR #1 remains draft
and unmerged; no tag or release was published.

## 15. Phase VI-G runs (one renewed R2 attempt; stage B failure and exact recovery)

Phase VI-G executed one renewed R2 session under an 180 s authorization. Stage A passed; stage B
failed on a harness sequencing defect (the source-specific route-get was checked before the lookup
rule, with the terminal rule present). The teardown falsely passed with an uninitialized
`RULE_ABSENT`, stopped the 150 s watchdog and removed the runtime directory while the terminal rule
and both table routes remained. The exact manual recovery restored the state; the after-snapshot at
23:52:22Z is outside the 23:51:15Z horizon and 23:51:45Z window, so cleanup/deadline compliance
failed for the run. The authorization is retired; no retry was made.

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`4dd3b93`, intermediate) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206203589> | **FAIL: `lint-and-unit` (manifest binding; `85596b5` omitted the adapter file)**; `netns`, `package` success |
| pull request #1 (`4dd3b93`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206208638> | **FAIL: `lint-and-unit` (same binding failure)**; `netns`, `package` success |
| push `feat/v0.1.0` (`956de99`, corrected head) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206238653> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`956de99`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46206243058> | success: `lint-and-unit`, `netns`, `package` |

Local evidence: `make test` green (r2 37/0, identity 14/0, manifest 4/4). The executed binding was
adapter `8f79b42…`/manifest `f6674d75…`; the corrected binding for a future authorization is adapter
`da5ac10c…`, profile `20dc2cbb…`, cleanup/install unchanged, manifest `5baf0326…`. The historical
VI-F verifier failure remains in `phase-vi-f/README.md`; the VI-G verifier used the unified explicit
SSH context and returned 0 after the exact manual recovery. Acceleration remains UNKNOWN; G1d
release-blocking; R3 not ready; PR #1 draft and unmerged; no tag or release.

## 16. Phase VII-B R3 review-gate runs

The R3 review gate disposed two independent review rounds and froze the executable binding at
commit `679e4e5` (R3 manifest `7ca6edd2ae221807a89d69353159fd8971c977275f487e1e079559f2137b887c`,
R1 manifest `bfd7431963727742c96a97338c8b19dd8f04e10068c7246b35098a6e7319a1f4`). The review
disposition record is `f28ea63`; `0b7521f` adds newer-shellcheck annotations to the R3 harnesses.

| Trigger | Run | Result |
|---|---|---|
| push `feat/v0.1.0` (`f28ea63`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46545589504> | **FAIL: `lint-and-unit` (shellcheck SC2329 on indirectly invoked harness functions)**; `netns`, `package` success |
| pull request #1 (`f28ea63`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46545597196> | **FAIL: `lint-and-unit` (same SC2329)**; `netns`, `package` success |
| push `feat/v0.1.0` (`0b7521f`, lint-fixed head) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46548423523> | success: `lint-and-unit`, `netns`, `package` |
| pull request #1 (`0b7521f`) | <https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46548433445> | success: `lint-and-unit`, `netns`, `package` |

Local evidence on the frozen tree: `make test` green (642 unit tests; lint; qualification r2 62/0,
r3 36/0, recover 20/0, manifest, profiles, identity, lock). The candidate binds adapter
`0b3e2aca…`, cleanup `23e3da71…`, install `aba1b8af…`, recover `9e4a355a…`, verifier `401c66c5…`.
The frozen binding was re-run on 2026-12-01: A–G PASS (result SHA-256 `6d6f770c…`); the matrix
re-run is 33/36 with the three-scenario harness cascade documented in `recovery-faults.md` section
6, while the historical 36/36 matrix remains. Read-only target readiness passed
(`readiness.md`); execution confirmation is pending. Acceleration remains UNKNOWN; G1a, G1d and G2
remain open; no production mutation was performed; PR #1 remains draft and unmerged; no tag or
release was published.
