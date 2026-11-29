# Phase VI-H — Recovery safety incident and qualification

**Status:** incident classified; RI-1–RI-7 implemented as one recovery state machine; the mandatory
off-device qualification is complete — real-kernel A–F, a 26-scenario failure-injection matrix,
controller-loss watchdog recovery and an independent recovery-focused review, with its findings
corrected and re-verified. An unsigned R2 authorization **candidate** exists; nothing is activated.
**No production mutation is authorized or performed in this phase.**

The Phase VI-G execution evidence and artifact hashes are preserved and are not reclassified by
later code corrections. The corrected binding `5baf0326…` is a review candidate, not an accepted
execution artifact.

## 1. Incident classification

The Phase VI-G R2 attempt failed through six independent failures:

| # | Failure | VI-G evidence |
|---|---|---|
| I-1 | Stage B verification ran before the required provider lookup was installed | `lookup does not resolve via the synthetic provider next hop: RTNETLINK answers: Network is unreachable` at 23:49:04Z, after the terminal rule was installed and before `install_step lookup` |
| I-2 | An uninitialized recovery-state variable bypassed required cleanup | `RULE_ABSENT=""`; the teardown's integer tests failed and the cleanup block was skipped |
| I-3 | The watchdog was disarmed before owned-state absence was established | `systemctl stop sadr-r2-cleanup.timer` at 23:49:09Z with rule `21031` and both table `10001` routes still present |
| I-4 | Recovery infrastructure was destroyed while experimental state remained | `/run/sadr-r2-1795909725-1243189` removed; the cleanup script was gone while the owned state remained |
| I-5 | Manual intervention was required | exact manual deletion of the unicast route, the guard and the terminal rule |
| I-6 | Recovery deadline compliance could not be established | after-snapshot 23:52:22Z, outside the 23:51:15Z watchdog horizon and 23:51:45Z 180 s window; the recovery-completion and verifier-0 timestamps were not captured |

The original execution evidence (`$TMPDIR/vig-run` raw artifacts, `docs/phase-vi-g/README.md`) and the
executed hashes (adapter `8f79b42…`, manifest `f6674d75…`) remain unchanged.

## 2. Contributing architectural weaknesses

The immediate shell defects were not the whole cause:

1. **Absence was inferred from output content, not from a trusted read.** `device_snapshot` batched
   `rule show`/`route show`/`route get` and its exit status was the trailing `echo`, so a failed or
   truncated read could produce empty `RULES_NOW`/`TABLE_NOW`; `count_at` then returned 0 and the
   teardown declared the owned state absent. The device-local cleanup's post-delete re-reads
   (`delete_unicast_route`, `delete_default_guard`) treated a failed verification read as "already
   deleted". The external verifier's `! ip … | grep` and `[ -z "$(ip …)" ]` checks passed on a
   failed read. This is the RI-1 trust-boundary failure.
2. **Multiple loosely coordinated disarm branches.** `stage_f`, `teardown_device`, `on_exit`,
   `safe_runtime_dir_remove` and the profile each decided independently whether recovery was
   complete, using `RULE_ABSENT`, `RULE_DELETED`, `DEVICE_CLEANED`, `TIMER_ARMED`,
   `RUNDIR_CLEANUP_STATUS` and `DEVICE_CLEANUP_STATUS`. An empty or stale variable changed the
   decision. This is the RI-2/RI-6 failure.
3. **Disarm order and dependencies were not a single validated transition.** The timer stop was
   gated on the same unverified absence; the runtime directory was removed before a trusted final
   verification; the `test -e` failure (transport error) was read as "absent"; the timer could be
   stopped even when its stop command failed.
4. **The recovery verdict was derived from function returns and status variables**, not from one
   positive verification record. The VI-G result simultaneously reported `cleanup.device.status=pass`
   and `cleanup.rules.absent=false`.
5. **The controller was in the recovery trust path.** The timer was device-local, but the controller's
   teardown stopped it and removed its executable; no evidence demonstrated that device-local
   recovery survives controller loss (RI-3).
6. **No timestamped recovery state.** The RI-7 timestamps were not recorded; the VI-G recovery
   completion and independent verification times are unknown, so deadline compliance could not be
   established.
7. **The off-device tests did not exercise the real kernel/transport contract.** The install/cleanup
   tests used a fake `ip` and the canary's transport was not exercised end-to-end; the stage B
   ordering and the teardown failure therefore escaped to the target.
8. **Stage B's check sequence did not match the required protection order.** It checked effective
   provider forwarding before the provider lookup existed, with the terminal guard already installed.

## 3. Mandatory recovery invariants — implementation mapping

| Invariant | Contract | Implementation |
|---|---|---|
| RI-1 | Positive absence verification; empty/malformed/truncated output is never absence; a failed verification is never success | Device-local `r2-cleanup.sh --verify` (exact owned objects, explicit command exit statuses, line-format validation, exit 0/3/5) plus the controller-side `r2-verify-clean.sh` (explicit reads and status checks) |
| RI-2 | Watchdog, executable, lock and ownership manifest remain until RI-1 passes; no path disarms early | One `recovery_disarm` transition, called only from the state machine after a trusted `--verify` 0; failure retains the timer and runtime directory |
| RI-3 | Device-local recovery is independent of controller/SSH/stdout/orchestration | Timer target is the deployed cleanup script with all arguments; it writes durable `cleanup.log`/recovery evidence; controller-loss test |
| RI-4 | Delayed mutation rejected after recovery begins or the deadline expires | Existing `lock` + `closed` marker; installer refuses after closing/deadline |
| RI-5 | Remove only explicit owned objects; refuse foreign objects | Exact-match rules/routes; foreign at an owned priority/prefix reports 3 and is preserved; no flush |
| RI-6 | If recovery cannot be verified, report RECOVERY_FAILED; never infer success from a function return, timer stop or directory removal | `cleanup.recovery.status` / failure class `RECOVERY_FAILED`; the top-level cleanup is pass only at the single verified state |
| RI-7 | Record actual timestamps for boundary, watchdog activation, last mutation, recovery initiation, verified absence, watchdog teardown, runtime removal, independent verification; missing values stay null | `recovery.json` and the result's `cleanup.recovery` object; no estimated times |

## 4. Recovery-architecture audit — disarm and verdict paths

Every path in the VI-G candidate (`5baf0326…`) that could stop the timer, remove the runtime
directory, or return a successful cleanup verdict:

| Path | Location | Disarm / verdict action | Weakness |
|---|---|---|---|
| A | `stage_f` | sets `RULE_ABSENT=1` after the cleanup script, then the teardown disarms | absence from `device_snapshot`/`count_at`/`TABLE_NOW`, whose failed/truncated reads are indistinguishable from empty |
| B | `r2-cleanup.sh` full cleanup | deletes the exact objects; exit code is the caller's verdict | `delete_unicast_route` treats `prefix_present` 5 as "already deleted"; `delete_default_guard` treats a failed post-delete read as "already deleted"; output format not validated |
| C | `teardown_device` | runs the cleanup, declares absence from the same snapshot, then stops the timer and removes the runtime directory | snapshot trust; timer stop independent of a trusted verification; `test -e` transport failure read as absent |
| D | `on_exit` | calls `teardown_device`; pre-boundary timer stop/runtime removal branches | same as C; duplicate decisions; trap/timestamp gaps |
| E | `safe_runtime_dir_remove` | removes files/dir when the cleanup script fails | called after an unverified absence; its own `test -e` failure is read as success |
| F | `profile.sh` `run_cleanup`/`on_exit` | sets `CLEANED=1` on any cleanup-command exit 0 | the external command's false-pass; no verified device state; not manifest-bound |
| G | external verifier | `ssh … 'set -e; ! ip … | grep; [ -z "$(ip …)" ] …'` | failed reads pass several checks; not in the manifest |
| H | `arm_timer`/timer lifecycle | arms the watchdog; controller stop; timer target | no explicit activation timestamp; controller can stop/remove recovery; no controller-loss test |
| I | `r2-install.sh` | lock/closed/deadline; add/verify | controller-vs-device clock skew not checked; verify regex not literal |
| J | `cleanup_local`/controller | namespaces/captures only | not device recovery; still part of the orchestration verdict |
| K | `write_result` | derives `cleanup` from status variables | no single `RECOVERY_FAILED`/verified-state record; contradictory VI-G result |

**Consolidation rule:** all of A–E collapse into one state machine. The only transition that stops
the watchdog or removes the runtime directory is `verified → disarmed`, guarded by a trusted
`r2-cleanup.sh --verify` exit 0 and an explicit timer-stop state check. Everything else leaves the
watchdog armed and the runtime directory present and reports `RECOVERY_FAILED` when verification is
untrustworthy. The external verifier becomes a manifest-bound executable and uses explicit read
statuses. `profile.sh` treats its cleanup/verify step as independent verification, not as the device
recovery.

## 5. Stage B required order

1. Install the terminal RPDB guard.
2. Verify its terminal behaviour.
3. Install the provider-table unreachable default.
4. Install the owned provider unicast route.
5. Install the source-specific provider lookup.
6. Verify the complete effective RPDB lookup.
7. Run the provider-path dataplane probes.

The candidate already installs the lookup before the route-get; the off-device kernel test must
validate each intermediate state and the source protection before step 5.

## 6. Off-device qualification plan

- A disposable target network namespace with real kernel RPDB rules and table `10001`, a real VXLAN
  peer to the controller side, and real packet delivery through the target.
- A simulated SSH transport that executes the actual commands in the target namespace and returns
  real exit statuses; the identity frame is a fixture.
- The full A–F sequence, then the failure-injection matrix and independent kernel-state inspection.
- A device-local watchdog test with the controller killed; a host `systemd-run` timer runs the
  cleanup through `nsenter` into the target namespace. Where the host systemd/EdgeOS userspace
  differs, the limitation is recorded; this is generic-Linux evidence, not target qualification.
- An independent recovery-focused review with adversarial testing; any defect is reproduced,
  corrected, and the new regression is shown to fail against the defective implementation.

## 7. Scope freeze

No production RPDB/table mutation, no privileged temporary recovery deployment, no production timer
or fault injection, no package installation, no firewall/offload/BGP change, no reboot, no
migration, no new active production authorization. Table `41913` and rules `10410–10414` remain
protected. R3 is not authorized. PR #1 stays draft; no tag or release. G1d and G2 remain
release-blocking. The phase stops at the maintainer review gate.

## 8. Qualification outcome (vih07)

The off-device qualification required by the maintainer instruction is complete. Details and the raw
numbers are in `docs/phase-vi-h/offdevice-qualification.md`; the harness is `test/recovery/` and the
evidence is retained outside the repository (`$TMPDIR/vih-e2e-evidence/`).

| Gate | Result |
|---|---|
| Real kernel, reviewed scripts, simulated transport | target and controller network namespaces, real RPDB/table/VXLAN, the actual installer/adapter/cleanup/verifier; the transport preserves real exit statuses |
| A–F | pass: main path, provider selection via `fd42:900::a4`, independent rejection by the table guard and by the terminal rule, provider restoration, full restoration with verified absence |
| Failure-injection matrix | 26/26: every mutation boundary plus transport loss, SIGPIPE, SIGTERM/SIGKILL, partial and concurrent cleanup, foreign objects, failed/malformed/empty reads, a broken deployed cleanup, an unavailable independent verifier, empty recovery variables, expired deadline and closed window |
| Controller-loss watchdog | pass: SIGKILL after arm; the device timer alone removed exactly the owned state 69 s later, inside the 70 s horizon; foreign state preserved; delayed install refused; durable device-log evidence retained |
| Watchdog failure semantics | verified: a failed one-shot is reported as failed, consumed and no longer capable of executing; it is never presented as an armed, effective mechanism |
| Bounded device-local retries | investigated and demonstrated feasible with every required property; **not adopted** — adopting them changes the reviewed binding and needs a maintainer decision |
| Independent review | completed; 2 blocking evidence findings and 3 implementation defects corrected, with regressions demonstrated failing against the pre-correction tree |
| Frozen binding | manifest `ae20525186082f672ef1b0258555959ceb626ec13b4bf0e2ee2bb76248dd7ecc`, adapter `82c1c4ec…`, cleanup `bdab8791…`, install `841a1c9f…`, verifier `565fd0df…` |

**Explicitly not qualified:** target EdgeOS userspace (the evidence is generic Linux — systemd 255,
kernel 6.8 — against the target's systemd 232 with UBNT userspace), the target's own rendering of the
missing-FIB-table message, and any target-specific watchdog behaviour. None of this is target
qualification.

**Authorization boundary held:** no production RPDB/table mutation, no privileged recovery
deployment, no production timer, no production fault injection, no package/firewall/offload/BGP/
reboot/migration; table `41913` and rules `10410–10414` were never touched; R2 was not renewed and R3
was not executed; PR #1 stays draft and unmerged; no tag or release.

**Open:** the maintainer decision on bounded retries (§7.4 of the qualification document) and the
separate question of whether to sign an R2 authorization. The candidate
`docs/r2-authorization-vih-candidate.json` is unsigned, has no timing window, is marked
`activated: false`, and must not be used to execute anything.
