# Phase VI-H — off-device real-kernel qualification

**Status:** environment self-qualified; R2 A–F executed and passed off-device. The failure-injection
matrix, controller-loss watchdog qualification and the independent review are separate gates and are
not claimed here. No production object was read or mutated by this environment.

Harness: `test/recovery/run.sh` (root required; `sudo bash test/recovery/run.sh`). Evidence is kept
outside the repository under `$TMPDIR/vih-e2e-evidence/` (override with `SADR_RECOVERY_EVIDENCE`).

## 1. Environment

| Component | Value |
|---|---|
| Host kernel | `6.8.0-149-generic` (`CONFIG_IPV6_MULTIPLE_TABLES`, `FIB_RULES`) |
| `ip` | iproute2 6.1.0 |
| `systemd` | 255 (Ubuntu), host system state `running` |
| Target side | network namespace `sadr-r2-t` with a real VXLAN device `vxlan-t` |
| Controller side | namespace `sadr-r2-c`, plus the adapter's own `sadr-e1/e2/e3-*` macvlan endpoints |
| Transport between the two | VXLAN id 900 over a veth pair (real encapsulation, real next hop) |

The target namespace carries replayed protected foreign state: five source-qualified RPDB rules at
`10410–10414` (`2001:db8:6400::/56` and one host address; `10410` is `suppress_prefixlength`, two are
`unreachable`) and two table `41913` routes. None of them matches `fd42:901::a1`, so the SADR
priorities `21030`/`21031` are genuinely evaluated — that is what makes the terminal-rule phase (D)
and the protected-state invariants meaningful.

## 2. Real vs simulated

Real, and exercised by the actual reviewed files (`r2-install.sh`, `r2-canary.sh`, `r2-cleanup.sh`,
`r2-verify-clean.sh`):

- kernel RPDB rules, route tables, route lookups and forwarding in the target namespace;
- VXLAN overlays, macvlan endpoints in separate namespaces, and per-endpoint `tcpdump` captures;
- `systemd-run --on-active` transient timers on the host, executing `nsenter` into the target
  namespace (the watchdog path);
- command exit statuses, including real kernel failures (`ip` exits 2 on an unallocated table).

Simulated, and named as such:

| Simulated behaviour | Why | What is preserved |
|---|---|---|
| `ssh` | the target is a namespace, not a router | the shim parses the real `ssh` invocations (options, `sudo -n`, command string) and executes the same command line inside the target namespace through `nsenter`; the exit status is the real command's status (verified for 0/1/42/127 and a kernel exit 2) |
| device identity frame | no EdgeOS device is contacted | the `__SADR_ID_*` frame is a fixture carrying the recorded `ER-e50`/`4.14.54-UBNT` values and a deterministic fingerprint |
| `vtysh -c 'show ip bgp summary'` | no Quagga daemon | fixed neighbour/established counts, used only as a before/after invariant |
| EdgeOS userspace specifics | generic Linux, not EdgeOS | systemd 255 transient units, not systemd 232; no `vyatta` config layer, no hardware offload, no `ribd`/`nsm` refresh. This is **generic-Linux evidence, not target qualification** |

Everything routing-related happens inside the disposable namespaces. The host default namespace is
fingerprinted before the run and compared afterwards (`ip -6 rule show` plus the default routes with
`expires` stripped), and is checked for any experiment rule, selector or `proto 194` route.

## 3. Environment self-qualification (`env-qualification.log`)

Run before A–F is trusted:

```
rule add observed: 21040:	from fd42:9f::1 unreachable
rule remove observed: pref 21040 absent
route add observed: fd42:9f::2 dev vxlan-t metric 1024 pref medium
route remove observed: table 10002 empty
exit status preserved through the simulated transport: 0
exit status preserved through the simulated transport: 1
exit status preserved through the simulated transport: 42
exit status preserved through the simulated transport: 127
kernel failure status preserved: exit 2 (direct 2)
watchdog path fired independently: timer unit ran the target-namespace command
containment: no experiment rule/route/selector/proto-194 in the host default namespace
containment: host RPDB and default routes unchanged (e5e7e096…)
transport: every device command executes in sadr-r2-t through the shim; no network transport to any router exists
destination endpoint e2 capture: 2 selector datagram(s)
provider endpoint e3 capture:     2 selector datagram(s)
```

Captures are taken by `tcpdump` on the two endpoints' macvlan interfaces, i.e. outside the adapter's
own result processing.

## 4. A–F result (2026-11-29T02:09:38Z–02:09:54Z)

`verdict: pass` (experiment, orchestration, device cleanup, local cleanup); independent `--post`
verifier passed; owned state absent, protected state intact.

| Phase | Observation | Evidence |
|---|---|---|
| A | matching delivered on the pre-existing main path, control delivered | `matching=1/1 control=1/1`; e2 capture 1 selector datagram |
| boundary | authorization consumed, device deadline `02:11:14Z` (90 s), watchdog armed | `mutation-boundary.json`; timer `AccuracyUSec=1s` |
| B | terminal guard installed and verified terminal **before** the lookup; matching forwarded via `fd42:900::a4`, not delivered at DEST | `via fd42:900::a4 (1/1); delivered at DEST=0; main path=0`; e3 capture 1 selector datagram |
| C | provider-table `unreachable` default rejects independently (lookup still installed) | `0 delivered, 0 on main` |
| D | with table `10001` empty the lookup falls through to the terminal RPDB rule at `21031` | `0 delivered, 0 on main` |
| E | provider-path restoration: guard re-added, matching again via `fd42:900::a4` | `forwarding restored through fd42:900::a4 (1/1)` |
| F | lookup, both table routes and the terminal rule removed in order; original forwarding restored | `matching=1/1 via the main path`; e2 capture 1 selector datagram |

Stage B ordering is visible in the device log: `install terminal`, `install guard`, `install unicast`,
`install lookup` — the terminal rule exists before any lookup can steer traffic, and the provider
dataplane probe runs only after the lookup is in place.

Recovery timestamps recorded (RI-7), from `recovery.json`:

```
mutation_boundary 02:09:44Z   watchdog_armed 02:09:44Z   last_mutation 02:09:49Z
recovery_started  02:09:51Z   absence_verified 02:09:51Z runtime_removed 02:09:52Z
watchdog_teardown 02:09:52Z   final_verification 02:09:53Z
```

In A–F the teardown is controller-initiated with the watchdog armed: the recovery completed at
`02:09:51Z`, 83 s inside the `02:11:14Z` device horizon. Recovery driven **only** by the timer after
controller loss is the separate vih05 gate.

## 5. Defect found by running against a real kernel

On a real kernel, `ip -6 route show table 10001` for a table that has never been allocated exits 2
with `Error: ipv6: FIB table does not exist.` The reviewed adapter, cleanup and verifier treated any
non-zero read as untrusted, which would have made the pre-experiment "table is empty" check and the
post-recovery verification fail against a real kernel. Corrected in `r2-canary.sh` (batched snapshot
and preflight), `r2-cleanup.sh` (`table_routes`, also reused by `verify_owned_absence`) and
`r2-verify-clean.sh`: that exact message is read as "empty table"; any other non-zero status is still
untrusted. Regression: `test/qualification/test-r2.sh` `FAKE_ROUTE_SHOW_MODE=missing`.

The manifest was regenerated for the corrected adapter hashes.

## 6. Failure-injection matrix (vih04)

`test/recovery/matrix.sh` runs 25 scenarios over the same disposable environment. Each injects exactly
one failure at exactly one point, then states the result from plain `ip` reads in the target namespace
(`kernel_before_recovery` / `kernel_after_recovery`) plus systemd state — never from the adapter's
exit status or its self-reported verdict. Where the injection happens inside the transport, the shim
takes an extra independent snapshot *at the injection point* (`kernel_at_injection`). For the direct
scenarios (controller kill, partial/concurrent cleanup, foreign objects, deadline/closed window) the
recorded `before` state is itself the state at injection.

| Scenario | Injection point | exit | recovery | owned before→after | watchdog after | s |
|---|---|---|---|---|---|---|
| after_runtime_deploy | device command fails right after the runtime directory is deployed | 1 | PASS | 0→0 | inactive | 7 |
| after_watchdog_activation | device command fails right after the timer unit is active | 1 | PASS | 0→0 | inactive | 7 |
| after_terminal_install | device command fails after install terminal | 1 | PASS | 0→0 | inactive | 8 |
| after_guard_install | device command fails after install guard | 1 | PASS | 0→0 | inactive | 8 |
| after_unicast_install | device command fails after install unicast | 1 | PASS | 0→0 | inactive | 8 |
| after_lookup_install | device command fails after install lookup (all four objects present) | 1 | PASS | 0→0 | inactive | 7 |
| during_route_withdrawal | kernel refuses the unicast withdrawal in stage C (one shot) | 1 | PASS | 0→0 | inactive | 9 |
| during_guard_withdrawal | kernel refuses the table-guard withdrawal in stage D (one shot) | 1 | PASS | 0→0 | inactive | 10 |
| during_provider_restoration | stage E restoration fails after the guard is reinstalled | 1 | PASS | 0→0 | inactive | 12 |
| during_final_removal | the owned terminal rule cannot be deleted in the stage F cleanup | 1 | RECOVERY_FAILED | 0→1 | **active** | 13 |
| during_runtime_teardown | runtime-directory removal fails after verified absence | 1 | RECOVERY_FAILED | 0→0 | inactive | 15 |
| failed_rpdb_inspection | RPDB inspection fails during recovery | 1 | RECOVERY_FAILED | 0→2 | **active** | 8 |
| malformed_rpdb_inspection | RPDB inspection returns malformed output | 1 | RECOVERY_FAILED | 0→2 | **active** | 8 |
| empty_rpdb_inspection | RPDB inspection returns empty output | 1 | RECOVERY_FAILED | 0→2 | **active** | 8 |
| failed_route_inspection | provider-table inspection fails | 1 | RECOVERY_FAILED | 0→2 | **active** | 9 |
| recovery_command_failure | the deployed cleanup script itself fails | 1 | RECOVERY_FAILED | 0→4 | **active** | 9 |
| transport_loss | SSH transport dies right after install lookup | 1 | RECOVERY_FAILED | 0→4 | **active** | 7 |
| empty_recovery_vars | empty `RECOVERY_STATE`/`RULE_ABSENT`/`DEVICE_CLEANED`/`TIMER_ARMED`/`RUNDIR` | 0 | PASS | 0→0 | inactive | 15 |
| controller_timeout | SIGTERM to the controller 9 s in (mid-experiment) | 124 | PASS | 0→0 | inactive | 10 |
| sigpipe | controller stdout closed after one line | 0 | PASS | 0→0 | inactive | 16 |
| controller_kill | SIGKILL after install lookup, no trap runs | 137 | — | 0→4 | **active** | 7 |
| partial_cleanup | unicast withdrawn out of band, then the real cleanup | 0 | — | 3→0 | inactive | 1 |
| concurrent_cleanup | device watchdog and controller cleanup run together | 0 | — | 4→0 | inactive | 4 |
| foreign_objects | foreign rule installed at owned priority 21030 | 3 | — | 5→3 | inactive | 1 |
| deadline_and_closed | expired device deadline, then a delayed install after the window closed | 5/4 | — | 0→0 | inactive | 1 |

What the matrix establishes:

1. **Every mutation boundary recovers.** A failure at any point between deployment and the last
   removal still ends with verified-absent owned state, an inactive watchdog and no runtime
   directory. This includes the boundary the Phase VI-G run failed at (stage B) and every later one.
2. **Recovery stays armed when it cannot be verified.** Whenever owned state survives or cannot be
   read, the result is `RECOVERY_FAILED` with the watchdog **still active** and the runtime directory
   **retained**: no false success, and the recovery infrastructure is not destroyed while it is still
   needed (RI-1/RI-2/RI-6).
3. **Foreign state is preserved.** The protected rules `10410–10414` and the two table `41913` routes
   are intact in all 25 scenarios; a foreign rule planted at the owned priority is refused (exit 3)
   and preserved, and the terminal guard is kept while a lookup remains (RI-5).
4. **Delayed mutation is rejected.** An expired device deadline returns 5 without touching the
   kernel; an install after the cleanup closed the window returns 4 (RI-4).
5. **Empty recovery state cannot bypass recovery.** Exporting empty `RECOVERY_STATE`, `RULE_ABSENT`,
   `DEVICE_CLEANED`, `TIMER_ARMED` and `RUNDIR` changes nothing: the full A–F run still passes.
6. **Controller loss is not a recovery path.** After `SIGKILL` the owned state, an **active**
   watchdog and the runtime directory all survive — the controller-side teardown never runs. Whether
   that armed timer actually recovers is the separate vih05 gate, and it is not claimed here.

Two honest limits: `during_runtime_teardown` shows a `RECOVERY_FAILED` whose *routing* state is
already verified absent — the failure is the leftover runtime directory, reported truthfully rather
than as success. And `controller_kill` yields no verdict at all, by construction.

The matrix found no further implementation defect. The failures seen while building it were harness
bugs (a `LoadState`/`ActiveState` parse order, a wrong expectation about the direct cleanup removing
the runtime directory, and a recursion in the snapshot hook), each fixed before the run above.

## 7. Controller-loss watchdog qualification (vih05)

`test/recovery/watchdog.sh` runs the watchdog path with the controller gone. Three scenarios, all
passing; the watchdog is a real host systemd transient unit that `nsenter`s into the target namespace.
`SADR_TEST_MAXDUR=100` keeps the wait bounded (70 s device deadline, ~67 s armed), without touching
the "refuse to arm below 60 s" guard.

### 7.1 W1 — the device timer alone recovers (controller SIGKILL)

| Observation | Value |
|---|---|
| injection point | 2026-11-29T03:00:21Z: 4 owned objects present, timer `loaded/active`, runtime dir present |
| controller | SIGKILL immediately after; no trap, no controller-side teardown |
| device log first recovery line | `03:01:29Z` (`lookup: deleted exact rule pref=21030`) |
| device log final line | `03:01:30Z` (`cleanup finished rc=0`) |
| independent absence | `03:01:30Z`, 69 s after the kill and inside the 70 s device horizon |
| kernel after | owned 0, protected rules 5, table 41913 routes 2 |
| watchdog after | one-shot consumed: `not-found/inactive` |
| runtime dir after | retained with `cleanup.log` (deliberate diagnostic evidence) |
| delayed install | rc=4 — the closed marker rejects it |

RI-7 timestamps from this run: mutation boundary `03:00:20Z`, watchdog armed `03:00:20Z`, recovery
started `03:01:29Z`, recovery finished `03:01:30Z`, independently observed absence `03:01:30Z`.

### 7.2 W2 — the watchdog runs and fails

The recovery is made unable to delete the owned terminal rule, so the one-shot runs and fails:

```
03:01:33Z cleanup: final absence verification failed rc=1
03:01:33Z cleanup finished rc=4
unit result=exit-code, ExecMainStatus=4
owned after: 1 (the terminal rule)   watchdog after: not-found/inactive
```

With the fault cleared, the same deployed cleanup then returns 0 and removes the state. So the
recovery logic is sound and idempotent, but **nothing automatic is left to run it**: the one-shot is
consumed and its unit is inactive. That is exactly the state the instruction warns about — a retained
timer unit and a retained script do **not** establish an armed, effective recovery.

### 7.3 Watchdog failure semantics

| State | How it is established in evidence |
|---|---|
| armed, awaiting execution | timer unit `loaded/active`, runtime dir present, owned objects present |
| executing recovery now | cleanup lock held and `cleanup.log` growing |
| completed successfully | log ends `cleanup finished rc=0` with the absence line, owned state absent by independent read, timer inactive |
| executed but failed | log ends `rc≠0`, owned state still present, unit `exit-code`, timer inactive (W2) |
| no longer capable of executing | timer inactive/failed with no pending unit and owned state present: only an operator or a bounded retry can act (W2) |

### 7.4 Bounded device-local retries — investigation

A one-shot recovery that fails leaves owned state behind with no automatic mechanism (W2). A bounded
retry is therefore **necessary** for the "recovery remains effective" property, and W3 shows it is
**feasible** with every required property:

| Requirement | How W3 satisfies it |
|---|---|
| independent of the controller | the retry loop runs from the device timer via `nsenter`; no SSH, no controller |
| exact ownership boundaries | every attempt is the same deployed `r2-cleanup.sh`, exact tuples only |
| idempotent | each attempt is the reviewed idempotent cleanup (attempt 2 after a partial attempt 1) |
| rejects delayed mutations | attempt 1 writes the closed marker; later installs return 4 |
| no uncontrolled loop | at most 3 attempts, 2 s apart, stop on success |
| truthful deadline reporting | each attempt is timestamped in the device log |
| diagnostic evidence | `cleanup.log` and `retry.log` are retained |

Observed: `attempt 1 failed` (injected), `attempt 2 succeeded`, owned 0, protected state intact.

This is a harness experiment, not a change to the frozen candidate: adopting it would alter the
reviewed R2 binding, so it is recorded as a recommendation for the maintainer decision (see §9). It
never retries the *experiment*; it only re-attempts safe removal of owned state.

### 7.5 Platform limitation — explicit

This is **generic-Linux watchdog evidence, not target qualification**: systemd 255 on kernel 6.8
versus EdgeOS's systemd 232 with UBNT userspace, a host transient unit rather than the router's own
unit management, and no `vyatta` layer. Phase VI-A verified only that the target's `systemd-run`
exposes `--on-active`/`--timer-property` (read-only). Target watchdog behaviour, timer accuracy under
the router's load and its interaction with `ribd`/`nsm` remain unverified and are not claimed.

## 8. Open gates

1. independent recovery-focused review of the corrected implementation (vih06);
2. frozen manifest, CI, unsigned R2 authorization candidate (vih07).


