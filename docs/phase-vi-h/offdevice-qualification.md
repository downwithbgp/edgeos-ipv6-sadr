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

## 6. Open gates

1. failure-injection matrix (vih04), independent kernel-state verification per injection;
2. controller-loss watchdog qualification and watchdog failure semantics (vih05);
3. independent recovery-focused review of the corrected implementation (vih06);
4. frozen manifest, CI, unsigned R2 authorization candidate (vih07).
