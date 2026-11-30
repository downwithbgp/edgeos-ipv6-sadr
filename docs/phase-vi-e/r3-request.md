# Phase VI-E — narrow R3 authorization request (internal whitelist)

**Status:** readiness superseded by Phase VII-B. R2 is accepted as **PASS** at `f05803d`, so the R3
contingency is met. One R3 production mutation session is **conditionally authorized** by the
maintainer's Phase VII-B decision, subject to the off-device, recovery, review, manifest, baseline,
timing and fresh operator-readiness gates. R3 has **not been executed**; no production mutation has
been performed under this request.

The Phase VI-G readiness note below is historical. The accepted design and exact R3 envelope are
`docs/phase-vii-b/design.md` and `docs/phase-vii-b/resource-manifest.json`; where this document and
the Phase VII-B design differ, the Phase VII-B design wins.

## 1. Why R3, and why it is contingent

R2 establishes the provider path and the terminal guard: a source is steered into an owned provider
table, and when that table cannot resolve a destination the terminal RPDB rule rejects it instead of
falling through to `main`. That is a *provider-side* guarantee.

R2 deliberately left table `10000` unpopulated. Without an internal whitelist, a constrained source
has exactly one reachable class: whatever the provider table can resolve. Internal destinations —
management, on-link peers, other internal subnets — are therefore either routed through the provider
or blocked by the terminal guard. Neither is correct for a source that must reach its own network.

**R3's objective is the internal-destination whitelist**, per ADR-0001 §4.2 and §4.4:

```text
table 10000:
    <internal-prefix>  [via ...] dev ... metric 1024 proto 194
    unreachable <internal-prefix> metric 4096 proto 194      # per-prefix guard

from <S> lookup 10000  pref p_internal
from <S> lookup T      pref p_provider
from <S> unreachable   pref p_terminal
```

R3 is **contingent on R2 passing**. If the provider selection or the terminal guard is not
established, the internal whitelist has nothing to be evaluated ahead of, and the experiment would not
be interpretable.

## 2. Proposed envelope (smallest set that can validate the whitelist)

| Object | Value |
|---|---|
| Source | `fd42:901::a1/128` (unchanged from R1/R2) |
| Internal table | `10000` |
| Internal lookup rule | `from <S> lookup 10000 pref 21029` |
| Provider table | `10001` (from R2, unchanged) |
| Provider lookup rule | `from <S> lookup 10001 pref 21030` (from R2) |
| Terminal rule | `from <S> unreachable pref 21031` (from R2) |
| Internal whitelist entry | **one** on-link internal prefix `<I>/64`, mirrored as a unicast route plus an `unreachable` guard at metric 4096, both `proto 194` |

Priority derivation: the accepted managed range is `20000–21031`, evaluated in ascending order, below
`main` (`32766`) and above the protected manual rules (`10410–10414`). The provider and terminal
priorities are already fixed at 21030/21031 by the maintainer's Phase VI-E decision, so the internal
lookup takes the immediately preceding `21029`. That makes the internal whitelist the **first** rule
evaluated for the source, which is required for it to shadow the provider, and keeps every rule inside
the managed range so no production selector is affected.

Explicitly **not** touched, matching R2: `main`, table `41913`, rules `10410–10414`, a second provider
table, any router interface or VXLAN tunnel, the firewall, BGP.

## 3. What must be demonstrated

| Test | Pass condition |
|---|---|
| Internal reachability | matching traffic to `<I>` is delivered through table `10000`, with a distinguishable path from the provider path |
| Provider precedence is preserved | traffic to a non-internal destination still selects `10001` and leaves by the provider next hop |
| Per-prefix guard | with only the `<I>` unicast route removed (guard retained), traffic to `<I>` is rejected rather than falling through to the provider table |
| No cross-provider exposure | an internal destination is never observed on the provider path, and a provider destination is never observed on the internal path |
| Nonmatching control | an unmanaged source is unaffected throughout |
| Restoration | all R3-owned objects removed in an order that retains the terminal guard last; original forwarding and production invariants verified |

The "distinguishable path" requirement carries over from R2 §4: a route-get naming table `10000` is
corroboration, not dataplane evidence. The internal path needs its own endpoint or next-hop MAC
observation.

## 4. Method and containment

Inherits the R2 harness unchanged: bounded UDP probes with per-phase, per-sequence identifiers and
per-phase counts; the three controller endpoints; the device-local `systemd-run` timer armed before
any mutation; exact-object deletion with foreign-state refusal and no blanket flush; the same
interruption-safe ordering; the same controller-deadline accounting and separated
experiment/orchestration/cleanup verdicts.

The timing model must be re-run with the R3 stage set. R3 adds one probe phase and two device commands
over R2's five phases and nine commands, so the model grows by roughly one phase (
≈4 s at the current parameters) plus one command round trip; the fit against the 120 s window must be
re-demonstrated, not assumed.

## 5. Authorization required

A fresh candidate-bound authorization naming the exact table, rules, the single internal prefix, the
`proto 194` routes, the window, the cleanup and the stop conditions. It must forbid: `main`, table
`41913`, `10410–10414`, a second provider table, firewall/interface/VXLAN/BGP changes, HWNAT changes,
package installation, migration, reboot, and any further experiment beyond R2 and R3.
