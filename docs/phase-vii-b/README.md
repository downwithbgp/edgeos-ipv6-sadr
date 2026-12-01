# Phase VII-B — R3 internal-destination whitelist qualification

**Status:** design and resource manifest prepared; off-device real-kernel A–G and the 36-scenario
recovery fault matrix are **PASS** on the final frozen binding. One R3 production mutation session
is **conditionally authorized** by the maintainer's Phase VII-B decision. **R3 has not been
executed** and no production mutation has been performed. The remaining gates are the targeted
independent review, frozen executable manifest/CI, target baseline/availability/containment/timing
and fresh operator readiness.

## Artifacts

| Artifact | Purpose |
|---|---|
| [`design.md`](design.md) | accepted R3 topology, sequence A–G, evidence rules, recovery, timing, production gates and scope freeze |
| [`resource-manifest.json`](resource-manifest.json) | exact tables, rules, routes, priorities, protocol, install/withdraw/cleanup commands and absence requirements |
| [`offdevice-results.md`](offdevice-results.md) | off-device real-kernel A–G and D2 discrimination evidence on the final binding |
| [`recovery-faults.md`](recovery-faults.md) | 36-scenario R3 failure injection and affected-scenario re-run |
| [`readiness.md`](readiness.md) | target baseline, timing, operator attestation and manual recovery (added at the target gate) |
| [`REPORT.md`](REPORT.md) | final deliverable report (added after the target run) |

## Preserved R2 binding

The Phase VII-A R2 executed artifacts and hashes are unchanged at `f05803d`; R2 adapters are not
rewritten. R3 uses new hash-bound `qualification/adapters/r3-*` files. Historical R2 evidence is in
[`../phase-vii-a/REPORT.md`](../phase-vii-a/REPORT.md).

## Current gate

Targeted independent review, frozen executable manifest/CI, then target baseline/availability/
containment/timing and fresh explicit operator readiness. The target mutation boundary is not
crossed until every gate in `design.md` §8 passes.
