# Phase VI-E — R2 execution gate report (NOT EXECUTED)

**Status:** R2 was **not executed** and **not authorized**. No mutation was performed, no privileged
temporary execution infrastructure was deployed, and no R2 stage data exists. This report records the
gate failures that stopped the run, per Phase VI-E §7 ("stop and report if any gate fails") and the
adapter's own pre-mutation contract.

The adapter and its device-local helpers are implemented and qualified off-device (commit
`2bdd924`); execution was blocked by the environment, not by the implementation.

## 1. Gate results

| §7 condition | Required | Verified state | Result |
|---|---|---|---|
| Successful R1 evidence closure | yes | `docs/phase-vi-e/r1-closure.md`, `9d58640` | PASS |
| Targeted harness regression tests | yes | `d89e21b`; cleanup 33/0, r2 22/0 | PASS |
| Frozen executable manifest | yes | regenerated, binds r2 adapters + probes.sh | PASS |
| Verified device-local deadline and recovery mechanism | yes | r2-cleanup.sh, r2 timer, interruption-safe tests | PASS |
| Exact candidate-bound commands and route tuples | yes | `docs/phase-vi-e/r2-request.md` §2 | PASS |
| Verified collision-free table and rule allocations | yes | requires a device session | **BLOCKED** |
| Successful standalone baseline qualification | yes | requires a device session | **BLOCKED** |
| Successful in-session baseline qualification | yes | requires a device session | **BLOCKED** |
| Revalidation of production invariants | yes | requires a device session | **BLOCKED** |
| Fresh authorization record and expiry | yes | **none exists** — see §2 | **BLOCKED** |
| Reuse the successful lab VXLAN topology | yes (§3) | **topology absent** — see §3 | **BLOCKED** |

## 2. Authorization blocker

No R2 authorization record exists. `grep -rl R2-provider-table docs/` returns nothing, and no
`docs/r2-authorization-*.json` exists.

`docs/r1-authorization-candidate.json` is unusable as an R2 grant:

| Field | Value |
|---|---|
| `status` | `retired` |
| `test_ids` | `["R1-guard-only"]` |
| `not_after` | `<MAINTAINER-SET-UTC-DEADLINE>` (unfilled placeholder) |
| `max_duration_seconds` | `120` |

Writing a fresh record with a self-chosen `not_after` would be self-authorizing a production
mutation — exactly what §7 forbids ("Fresh authorization record and expiry"). The expiry is a
maintainer-set value, so the record cannot be created by the implementer.

## 3. Device-access blocker

The target's management address (withheld here; retained only in the private evidence notes) answers
with the EdgeOS banner, so the device is reachable and alive, but authentication fails:

```
admin@<target>: Permission denied (publickey,password)
vyatta@<target>: Permission denied (publickey,password)
```

`~/.ssh/` contains only the pre-existing `id_ed25519` (dated 2026-02-02); no `config`, no agent, no
additional key. `admin@2001:db8:903::1` gives `No route to host` with neighbour state `FAILED`.

## 4. Topology blocker (independent of the other two)

Phase VI-D executed R2's required topology as: controller interface `vxlan900c`, gateway
`fd42:900::1`, prefix `fd42:900::`, target egress `vxlan900` (from the retained VI-D
`adapter-result.json`).

This host has **only** `vxlan903` carrying `2001:db8:903::2/64` — a documentation prefix, not the
VI-D ULA — and no `fd42:900::/64` route. R2 §3 requires "the successful lab VXLAN topology"; that
topology is not present. Even with a credential and a grant, R2 could not satisfy its own topology
requirement here without first re-establishing the VI-D lab VXLAN, which is a privileged
infrastructure change outside this phase's scope.

## 5. Timing-fit caveat

The vie03 timing model (82 s + 15 s margin = 97 s against 120 s) charges **2 s per ssh round trip and
1 s per read-back**. Those are assumptions, not measurements: no baseline ran, so no real latency was
sampled. The first authorized R2 preflight must record actual round-trip latency and re-evaluate the
fit before crossing the mutation boundary.

## 6. What is required to proceed

1. A fresh `docs/r2-authorization-*.json` with a maintainer-set `not_after`, `test_ids:
   ["R2-provider-table"]`, `profile: canary`, `target_class: production`, the exact object tuples,
   and hashes bound to the current manifest (`c58cc80…` was the manifest at implementation time;
   regenerate if the executables change).
2. A management credential for the target.
3. The VI-D lab VXLAN re-established (`vxlan900c` / `fd42:900::1`) or written confirmation that a
   different topology is acceptable, since the distinguishable-provider-path requirement depends on
   it.
