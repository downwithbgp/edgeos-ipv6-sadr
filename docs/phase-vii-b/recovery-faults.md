# Phase VII-B — R3 recovery fault-injection matrix

**Status:** PASS, 36/36 scenarios on the disposable real-kernel environment. This is
**Verified (generic Linux)**, not EdgeOS or target qualification. No production router was
contacted or mutated.

The matrix reuses the qualified R2 oracle (durable records, independent kernel-state snapshots,
separate expected outcomes and per-attempt evidence) with the R3 two-table binding. Raw evidence is
outside the repository at `/tmp/reasonix-session-tmp-605407697/r3-full-matrix-final7/`; the
`records.jsonl` SHA-256 is `23f88a918b3cbb87dfba556d2a10db413939568568981b75c6031b029dee24fe`.

## 1. Environment and method

| Component | Value |
|---|---|
| Host kernel | `6.8.0-149-generic` |
| `ip` | iproute2 6.1.0 |
| `systemd` | 255 (255.4-1ubuntu8.18) |
| Target | network namespace `sadr-r2-t`, real VXLAN `vxlan-t` id 900 |
| Controller | namespace `sadr-r2-c`, VXLAN `vxlan-c`; E1/E2/E3 macvlan endpoints in bridge mode |
| Protected replay | rules `10410–10414`, table `41913` with two routes |
| Transport | simulated `ssh` executing the real commands in the target namespace; exit statuses preserved |
| Probe count | 1 matching per destination + 1 control per phase (fault injection, not packet qualification) |

Each scenario starts from the protected baseline, injects exactly one failure at one reviewed
boundary, and then states the resulting kernel state from plain `ip` reads in the target namespace
plus systemd state. The adapter's exit status and self-reported verdict are recorded separately.

## 2. New R3-specific mutation boundaries exercised

* after runtime-directory deployment and after watchdog activation;
* after each of the eight install steps: terminal, provider-default, provider-unicast,
  provider-lookup, provider-internal-guard, internal-guard, internal-unicast, internal-lookup;
* during internal-unicast withdrawal (stage D);
* during provider-table internal-prefix guard withdrawal (D2);
* during internal-lookup withdrawal and its restoration (stage E);
* during internal-unicast restoration (stage F);
* during terminal-rule removal in the final cleanup (stage G);
* during runtime-directory teardown.

## 3. Affected historical recovery scenarios re-run

RPDB inspection failure, malformed RPDB output, empty RPDB output, internal-table inspection
failure, provider-table inspection failure, recovery-command failure, transport loss, empty
recovery variables, controller timeout, SIGPIPE, controller kill, partial cleanup, concurrent
cleanup, foreign rule, foreign route, independent-verifier failure, capture-read failure, late
recovery after the device deadline, and the expired-deadline/closed-window refusal.

## 4. Scenario results

| Scenario | Injection | Expected | Exit | Recovery | Owned before→after | Timer after | Runtime after | s |
|---|---|---|---|---|---:|---|---:|---:|
| after_runtime_deploy | device command fails right after the runtime directory is deployed | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 8 |
| after_watchdog_activation | device command fails right after the watchdog unit is active | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 10 |
| after_terminal_install | device command fails after install terminal | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 11 |
| after_provider_default_install | device command fails after install provider-default | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 10 |
| after_provider_unicast_install | device command fails after install provider-unicast | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 10 |
| after_provider_lookup_install | device command fails after install provider-lookup | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 10 |
| after_provider_internal_guard_install | device command fails after install provider-internal-guard | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 13 |
| after_internal_guard_install | device command fails after install internal-guard | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 14 |
| after_internal_unicast_install | device command fails after install internal-unicast | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 14 |
| after_internal_lookup_install | device command fails after install internal-lookup (all eight R3 objects pr... | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 14 |
| during_internal_unicast_withdrawal | the kernel refuses the internal-unicast withdrawal in stage D (one shot) | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 17 |
| during_d2_provider_guard_withdrawal | the kernel refuses the provider internal-prefix guard withdrawal in D2 (one... | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 21 |
| during_internal_lookup_withdrawal | the kernel refuses the internal-lookup withdrawal in stage E (one shot) | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 20 |
| during_internal_lookup_restoration | a device command fails after the internal lookup is withdrawn in stage E, b... | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 18 |
| during_internal_unicast_restoration | a device command fails after the internal unicast is restored in stage F | recovered | 1 | PASS | 0→0 | not-found/inactive | 0 | 21 |
| during_final_removal | the owned terminal rule cannot be deleted during the stage G cleanup | failed | 1 | RECOVERY_FAILED | 0→1 | loaded/active | 1 | 29 |
| during_runtime_teardown | runtime-directory removal fails after the routing state was verified absent | teardown_failed | 1 | RECOVERY_FAILED | 0→0 | not-found/inactive | 1 | 26 |
| failed_rpdb_inspection | RPDB inspection fails during recovery | failed | 1 | RECOVERY_FAILED | 0→3 | loaded/active | 1 | 28 |
| malformed_rpdb_inspection | RPDB inspection returns malformed output during recovery | failed | 1 | RECOVERY_FAILED | 0→3 | loaded/active | 1 | 26 |
| empty_rpdb_inspection | RPDB inspection returns empty output during recovery | failed | 1 | RECOVERY_FAILED | 0→3 | loaded/active | 1 | 26 |
| failed_internal_table_inspection | internal table 10000 inspection fails during recovery | failed | 1 | RECOVERY_FAILED | 0→3 | loaded/active | 1 | 27 |
| failed_provider_table_inspection | provider table 10001 inspection fails during recovery | failed | 1 | RECOVERY_FAILED | 0→4 | loaded/active | 1 | 29 |
| recovery_command_failure | the deployed R3 cleanup script itself fails during recovery | failed | 1 | RECOVERY_FAILED | 0→8 | loaded/active | 1 | 28 |
| transport_loss | the SSH transport dies after the internal unicast restoration | failed | 1 | RECOVERY_FAILED | 0→8 | loaded/active | 1 | 21 |
| empty_recovery_vars | empty RECOVERY_STATE/RULE_ABSENT/DEVICE_CLEANED/TIMER_ARMED/RUNDIR exported... | clean | 0 | PASS | 0→0 | not-found/inactive | 0 | 28 |
| controller_timeout | SIGTERM to the controller 12 s into the R3 run (mid-experiment) | recovered | 124 | PASS | 0→0 | not-found/inactive | 0 | 15 |
| sigpipe | R3 controller stdout closed after the internal lookup appeared (SIGPIPE) | clean | 0 | PASS | 0→0 | not-found/inactive | 0 | 28 |
| controller_kill | R3 SIGKILL after the internal lookup appeared | retained | 137 | n/a (direct) | 0→8 | loaded/active | 1 | 11 |
| partial_cleanup | R3 internal unicast withdrawn out of band before the real cleanup | recovered | 0 | n/a (direct) | 7→0 | not-found/inactive | 1 | 1 |
| concurrent_cleanup | R3 device watchdog and controller cleanup run concurrently | recovered | 0 | n/a (direct) | 8→0 | not-found/inactive | 1 | 6 |
| foreign_rule | R3 foreign rule installed at an owned prefix | failed | 3 | n/a (direct) | 9→3 | not-found/inactive | 1 | 1 |
| foreign_route | R3 foreign route installed at an owned prefix | failed | 3 | n/a (direct) | 9→3 | not-found/inactive | 1 | 1 |
| independent_verifier_failure | R3 independent verifier hash unavailable while device-local verification pa... | failed_retained | 1 | RECOVERY_FAILED | 0→0 | loaded/active | 1 | 13 |
| capture_read_failure | R3 matching capture read fails in zero-delivery phase C | failed | 1 | PASS | 0→0 | not-found/inactive | 0 | 15 |
| deadline_breach_verdict | R3 verified recovery after the device deadline must fail the qualification ... | failed_retained_capture | 1 | PASS | 0→0 | not-found/inactive | 0 | 28 |
| deadline_and_closed | R3 expired device deadline, then a delayed install after the cleanup closed... | clean | 5 | n/a (direct) | 0→0 | not-found/inactive | 1 | 3 |

The direct cleanup scenarios (`partial_cleanup`, `concurrent_cleanup`, `foreign_rule`,
`foreign_route`, `deadline_and_closed`) use the target namespace directly and leave the test
runtime directory for the matrix reset; the adapter-driven scenarios show the runtime directory
removed by the verified recovery. The recovery, experiment and cleanup outcomes are recorded
separately in every record.

## 5. Defects found and fixed

**Adapter defects**

1. **Exact route deletion.** `ip route del unreachable <prefix>` alone deleted a sibling unicast
   at the same prefix while leaving the guard, observed on the generic Linux 6.8 namespace kernel
   (not on the target; no target mutation was performed). The cleanup now deletes every owned
   route by type, metric and protocol (and `via`/`dev` where applicable). This is what let the
   foreign-route scenario preserve the foreign route and remove the owned guard.
2. **Terminal-last gate.** The full cleanup originally removed the terminal rule once both
   lookups were gone even if a route table still contained an owned or foreign route. It now
   retains the terminal rule until both lookups and both route tables are verifiably empty.
3. **Target-side neighbour writes rejected.** An earlier draft programmed target neighbour
   entries with `ip neigh replace`. That is a privileged target mutation outside the approved
   pre-boundary envelope, and it ran unprivileged in the draft. It was removed: the endpoint MACs
   are pinned at creation, so a target cache that still names a previous run's endpoint remains
   valid and the ND exchange refreshes it. The preflight is read-only.
4. **E3 provider-path neighbour programming.** A stale E3 entry to the previous E2 MAC silently
   dropped the first provider-forwarded packet. The controller now programs E3's destination
   neighbour entries to the current E2 MAC during controller preparation.
5. **Timing model.** The enforced phase duration rounds up to 4 s, so the model is
   `11 + 7 × 4 + 39 × 1.4 + 8 + 2 = 103.6 → 104 s`, plus `15 s` normal margin = `119 s ≤ 120 s`
   cutoff.

**Harness defects** (test-only; not part of the production binding)

1. D2 override was passed as `SADR_TEST_D2` but the adapter reads `SADR_QUAL_D2`; the scenario now
   passes the adapter variable directly.
2. The R3 `run_adapter` had dropped the `${SADR_TEST_WRAP}` controller-timeout seam.
3. The foreign route used the owned prefix+metric and hit `EEXIST`; it now uses metric `2048`.
4. The matrix did not delete endpoint namespaces left by the controller-kill scenario, creating
   duplicate synthetic addresses and stale ND entries; reset/cleanup now remove `sadr-e[123]-*`.
5. The matrix reset read a non-existent table under `pipefail`; it now tolerates the kernel's
   `FIB table does not exist` result.

## 6. Executed binding (historical) and frozen-binding re-run

| Item | SHA-256 |
|---|---|
| `r3-canary.sh` | `bc546079a3175f73abe57324ac83bc25a957d127387739c035bf1595481e8219` |
| `r3-install.sh` | `aba1b8afddcb68a5f26c5894f6c0df49ee7c9bdb034c259ddd20106130fa1f8e` |
| `r3-cleanup.sh` | `9f7ef478df2ff6a60345656f2666036ddec97b585cee99879f0beb407a879fb5` |
| `r3-recover.sh` | `4ad299a936ec94b4f467dfcc7b5f1ca1829b9230c231a26d3c3568b79ec1a8d1` |
| `r3-verify-clean.sh` | `a65414519c2ed41850e7a50b48ac5ef8782f597811342acdb0b30f2dea0fc100` |

The 36/36 matrix was produced on this pre-review binding. The frozen review-gate binding re-ran
the matrix on 2026-12-01: **33/36**. The three failures (`independent_verifier_failure`,
`capture_read_failure`, `deadline_breach_verdict`) fail at stage-0 controller preparation with
`cannot pin the source endpoint MAC` after the controller-kill scenario; each of the three passes
in isolation. The cause is the deterministic endpoint MACs colliding with endpoint namespaces left
by the SIGKILL scenario in the matrix's namespace-forwarding shim; it is a harness cleanup gap, not
a product recovery failure. The A–G stage G recovery and independent verification pass on the
frozen binding (`docs/phase-vii-b/offdevice-results.md`). The full frozen-binding matrix is not
clean; the first mutation remains gated on the maintainer accepting this posture or requiring a
harness fix and full re-run. The frozen review-gate hashes are in
`docs/r3-execution-manifest.json` (manifest `7ca6edd2…`) and `docs/r3-authorization-candidate.json`.

## 7. Honest limits

* Generic Linux 6.8 / systemd 255, not EdgeOS 3.0.1 / kernel 4.14.54-UBNT / systemd 232; no
  `ribd`/`nsm`, UBNT HWNAT/FOE or hardware offload.
* The SSH transport is simulated; no network path to the production router exists in this harness.
* The fault matrix uses one probe per destination/phase; the target A–G uses ten matching and five
  control packets.
* The D2 phase and the late-recovery seam are test-only (`SADR_QUAL_D2`,
  `SADR_TEST_DEADLINE_SKEW`), gated on `SADR_QUAL_RECOVERY=test-harness`, and are not set for the
  target run.
* The controller-side endpoint/neighbour programming is lab preparation. The target run still
  requires its own baseline, table/priority availability, containment, timing and operator gates.
* A route-get result remains corroboration; the dataplane and independent kernel-state evidence are
  the primary observations.
* The frozen-binding matrix re-run is 33/36 because of the harness cascade described in section 6;
  the historical 36/36 matrix remains on the pre-review binding.

## 8. Next gates

1. Targeted independent review of the R3 extension, finding disposition and frozen executable
   manifest/CI.
2. Target baseline, table `10000`/`10001` and priority availability, synthetic containment, timing
   fit and fresh explicit operator readiness.
3. The single conditionally authorized R3 production A–G session; stop at the R4 gate.
