# Phase VI-E — narrow R2 provider-table experiment (request)

**Status:** implemented and qualified off-device; **NOT AUTHORIZED, NOT EXECUTED.** Execution
requires a fresh candidate-bound authorization (Phase VI-E §7).

This supersedes `docs/phase-vi-d/r2-request.md`, which proposed two provider tables, a source rule
pair and a more-specific `main`-table route injection. The maintainer's Phase VI-E decision removed
the `main`-table change; this document is the corrected, minimal envelope.

## 1. What this experiment decides

Whether a source-dependent RPDB lookup selects an owned provider table, whether the provider route is
the one actually used on the wire, and whether the terminal RPDB guard still rejects the source when
the provider table can no longer resolve it — without any fallback to `main`.

Out of scope: the internal-destination whitelist (R3), the more-specific external route bypass, and
hardware-accelerated transitions.

## 2. Approved envelope (exactly these objects)

| Object | Value |
|---|---|
| Synthetic source | `fd42:901::a1/128` |
| Provider table | `10001` (the only provider table) |
| Provider lookup rule | `from <S> lookup 10001 pref 21030` |
| Terminal rule | `from <S> unreachable pref 21031` |
| Scoped unicast route | `<D>/128 via <E3> dev <iface> metric 1024 proto 194` in table `10001` |
| Table guard | `unreachable default metric 4096 proto 194` in table `10001` |

Explicitly **not** touched: `main`, table `10000` (not populated in R2), any second provider table,
any router interface or VXLAN tunnel, table `41913`, rules `10410–10414`.

`<D>` and the control source are derived from the lab VXLAN `/64` at run time, as in R1.

### 2.1 Priority derivation

ADR-0001 §4.1 fixes the managed rule range at `20000–21031` and the terminal guard at slot 6. The
maintainer fixed the terminal rule at `21031`. The provider lookup takes the immediately preceding
priority, `21030`:

- `21030 < 21031`, so the provider lookup is evaluated **before** the terminal rule;
- both sit inside `20000–21031`, below `main` (`32766`), and above the protected manual rules
  (`10410–10414`), so neither can shadow a production selector;
- the adapter refuses to run unless the lookup precedes the terminal rule and both are in range.

### 2.2 Managed route protocol

Routes are installed with `proto 194`, the extension's ownership marker. The installer reads the
table back after every add and **fails** if the target did not retain `proto 194`; this is how the
previously unverified "target route protocol 194" item gets exercised rather than assumed.

## 3. Distinguishable provider path

A route-get naming table `10001` is corroboration, not dataplane evidence. R2 therefore uses a third
controller-side endpoint (E3) as the synthetic provider next hop, with its own MAC address, distinct
from the destination endpoint (E2):

- **provider path** — frames arrive at E3 with `ROUTER_MAC > E3_MAC`, hop limit decremented;
- **main-table path** — frames arrive at E2 with `ROUTER_MAC > E2_MAC`.

The adapter refuses to start if `E3_MAC == E2_MAC` ("the provider next hop is not distinguishable"),
and stage B fails if any matching packet appears on the main path or if E3 sees fewer than the sent
count. Three independent captures (E1 ingress, E2 destination, E3 provider) are correlated.

## 4. Stage sequence

| Stage | Mutation | Must demonstrate |
|---|---|---|
| A | none (pre-boundary) | matching + nonmatching delivered through the existing main-table path |
| B | terminal → table guard → unicast → lookup | matching traverses E3; zero at E2; nonmatching unaffected |
| C | remove the unicast route only | matching rejected; nonmatching unaffected; **no** fall-through to `main` |
| D | remove the table guard only | empty table lookup falls to the terminal RPDB rule, not `main` |
| E | restore guard and unicast route | forwarding through E3 restored |
| F | lookup, then table routes, then terminal rule last | original main-path forwarding restored; owned objects absent |

Stage F removes the terminal rule **last**, and only after the provider lookup is verifiably absent.

## 5. Timing fit

The 120 s window covers everything on or after the mutation boundary: deployment, stages B–F and the
final router cleanup. Stage A runs before the boundary.

Model (`r2-canary.sh --plan`, conservative: every ssh round trip charged 2 s, every read-back 1 s):

```
deploy 11 s + 5 probe phases x 4 s + 12 device commands x 2 s + 19 read-backs x 1 s + teardown 8 s
= 82 s
recovery margin 15 s
= 97 s required, against a 120 s window -> 23 s spare
```

The adapter refuses before any mutation if the model plus the margin does not fit the authorized
window, and returns a duration or splitting request instead of compressing checks. The device-local
`systemd-run` timer remains the independent enforcement of the mutation window on the router.

**Phase VI-G execution window:** the maintainer's Phase VI-G decision raises this execution's
maximum window to 180 s: a 150 s device watchdog horizon measured from the mutation boundary plus
the 30 s controller reserve. The measured model (73.5 s + 15 s = 88.5 s) fits the 150 s horizon.
The 120 s figures above are the historical Phase VI-E request and are superseded for this execution
only.

## 6. Containment and cleanup

`qualification/adapters/r2-cleanup.sh` owns every exact R2 object and is the timer target:

- ordered deletion — lookup, unicast route, table guard, then the terminal rule;
- **no blanket flush**: never `flush table`, never a wildcard rule delete;
- **foreign state preserved**: an object whose body or attributes differ from the owned tuple is
  refused, never deleted, even at the owned priority or prefix; an unreadable table is a failure;
- **interruption-safe**: every step is idempotent and the order is fixed, so re-running after an
  interruption at any point completes the remaining deletions;
- **no delayed mutations**: the installer and cleanup share a lock and a closed marker.

Stages C and D withdraw one object each through the same exact-match code (`--step unicast|guard`),
so the staged experiment cannot delete anything the full cleanup would refuse.

## 7. Authorization still required

A fresh candidate-bound authorization naming these exact objects, the selector, the `/128`
destination, the window, the cleanup and the stop conditions. It must still forbid: `main`, table
`10000`, a second provider table, `41913`/`10410–10414`, firewall, interface/VXLAN/BGP, HWNAT,
package installation, migration, reboot and any further experiment.
