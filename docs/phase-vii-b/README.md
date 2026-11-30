# Phase VII-B — R3 internal-destination whitelist qualification

**Status:** design and resource manifest prepared. One R3 production mutation session is
**conditionally authorized** by the maintainer's Phase VII-B decision. **R3 has not been executed**
and no production mutation has been performed. The phase proceeds through the off-device,
recovery, review, manifest/CI, target-readiness and operator-readiness gates before the mutation
boundary.

## Artifacts

| Artifact | Purpose |
|---|---|
| [`design.md`](design.md) | accepted R3 topology, sequence A–G, evidence rules, recovery, timing, production gates and scope freeze |
| [`resource-manifest.json`](resource-manifest.json) | exact tables, rules, routes, priorities, protocol, install/withdraw/cleanup commands and absence requirements |
| [`offdevice-results.md`](offdevice-results.md) | off-device real-kernel A–G and D2 discrimination evidence (added after execution) |
| [`recovery-faults.md`](recovery-faults.md) | R3-specific failure injection and affected-scenario re-run (added after execution) |
| [`readiness.md`](readiness.md) | target baseline, timing, operator attestation and manual recovery (added at the target gate) |
| [`REPORT.md`](REPORT.md) | final deliverable report (added after the target run) |

## Preserved R2 binding

The Phase VII-A R2 executed artifacts and hashes are unchanged at `f05803d`; R2 adapters are not
rewritten. R3 uses new hash-bound `qualification/adapters/r3-*` files. Historical R2 evidence is in
[`../phase-vii-a/REPORT.md`](../phase-vii-a/REPORT.md).

## Current gate

Off-device R3 implementation and real-kernel qualification. The target mutation boundary is not
crossed until every gate in `design.md` §8 passes.
