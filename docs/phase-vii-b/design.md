# Phase VII-B — R3 internal-destination whitelist qualification design

**Status:** design prepared; one R3 production mutation session is conditionally authorized by the
Phase VII-B maintainer decision. R3 has **not been executed** and no production mutation has been
performed. This design supersedes the envelope in `docs/phase-vi-e/r3-request.md` where they differ.

Normative sources, in precedence order: the maintainer's Phase VII-B decision,
`docs/v0.1.0-refinements.md`, `docs/architecture/ADR-0001-routing-model.md`,
`docs/architecture/ADR-0002-sadr-implementation-review.md`, the accepted Phase VII-A R2 evidence, and
the Phase VI-E R3 request.

## 1. What R3 must establish

R3 qualifies the internal-destination whitelist on the target:

1. an internal destination takes the internal lookup ahead of the provider lookup;
2. a destination outside the whitelist still takes the provider path;
3. when the owned internal unicast route is withdrawn, the internal-table per-prefix guard rejects
   the internal destination instead of falling through to the provider;
4. when the owned internal lookup is missing, the provider-table internal-prefix guard rejects the
   internal destination even though the provider table has a covering route that can forward it;
5. unmanaged traffic is unaffected;
6. every owned object is restored, removed and independently verified absent from both tables and
   all three priorities.

The internal prefix is a synthetic **/128 host route**. R3 does **not** qualify production route
mirroring, `/64` lifecycle behaviour, connected-route refresh, or the production priority allocator.
Those remain separate v0.1.0 gates.

## 2. Discriminating topology

The existing lab VXLAN is reused without changing the router's production interfaces, `main`, the
VXLAN configuration or any protected object.

```text
controller host
  vxlan900c  fd42:900::2/64  ─────────────  router vxlan900  fd42:900::1/64
                                                   │
       ┌───────────────────────────────────────────┼───────────────────────────┐
       │                                           │                           │
  E1 namespace                                E2 namespace                E3 namespace
  S    fd42:901::a1/128                       I fd42:900::a2/128          P fd42:900::a4/128
  C    fd42:900::a3/128                       E fd42:900::a5/128          IPv6 forwarding on
  source + control sender                     listener + captures         provider capture
```

* `S` is the existing synthetic source. It is assigned only inside `E1`, never on the router.
* `I` and `E` are two controlled destination addresses in the existing lab prefix, both on `E2`.
* `P` is the existing distinguishable synthetic provider next hop on `E3`.
* `E3` has IPv6 forwarding enabled (namespace and macvlan) and the connected lab prefix on its
  macvlan. When the router sends a packet addressed to `I` or `E` to `P`, `E3` forwards it on-link
  to `E2`. The controller programs E3's destination neighbour entries to the current `E2` MAC before
  the probes, so a stale entry from a previous run cannot drop the first provider packet.
* The target-side preflight remains read-only: it exchanges ND with the controller endpoints but
  never writes a target neighbour entry. The endpoint MACs are pinned locally administered
  addresses at creation, so a target cache that still names a previous run's endpoint remains
  valid; the ND exchange refreshes it without a target-side write.
* The R3 controller endpoints use **macvlan bridge mode**. R2's `private` mode blocks sibling
  macvlan communication, which would prevent the required `E3 -> E2` provider forwarding. The
  change is controller-side lab preparation only; it does not touch the router, `main`, the
  production VXLAN or any protected object.
* `E2` therefore observes **two distinguishable ingress paths**: frames from the router MAC
  (main-table or internal-table forwarding) and frames from the `E3` MAC (provider forwarding).
* The source capture (`E1`), destination capture (`E2`) and provider capture (`E3`) are independent
  `tcpdump` processes. Capture health and drop statistics are recorded every phase.

The provider table must be able to forward to `I` when the internal protection is absent. This is
what makes the provider-table internal-prefix guard causally meaningful rather than a rejection
caused by an unrouteable destination.

### 2.1 Kernel-preference verification

Verified (generic Linux) in a disposable privileged container on 2026-11-30 with the reviewed
command forms:

| Property | Observation |
|---|---|
| `fd42:900::/64 via fd42:900::a4 dev v0` installs in table `10001` | route rendered with `proto 194 metric 1024` |
| same-prefix unicast vs unreachable in table `10000` | unicast `metric 1024` is selected; the `unreachable` `metric 4096` is retained but not preferred |
| internal unicast withdrawn, both lookups active | `ip -6 route get I from S` returns exit 2 (`No route to host`); `E` still selects `table 10001 via P` |
| provider internal `/128` guard vs provider covering `/64` | the `/128` guard wins for `I`; `E` uses the `/64` via `P` |
| internal lookup removed, provider guard present | `I` is rejected; `E` still selects `P` |
| internal lookup active, provider guard removed, internal unicast withdrawn | `I` is still rejected by the table-`10000` guard; `E` still selects `P` |
| `ip -6 route get ... table` | unsupported by the target-relevant iproute2 form; route-decision evidence uses the real RPDB rules, never a synthetic `table` query |

The last row is the **D2 discrimination**: with the internal lookup active and only the
provider-table internal guard removed, the internal-table guard alone rejects `I`. It is executed
off-device on the real kernel and is not added to the target sequence.

## 3. Exact resource envelope

| Resource | Value |
|---|---|
| Synthetic source `S` | `fd42:901::a1/128` |
| Internal destination `I` | `fd42:900::a2/128` |
| External destination `E` | `fd42:900::a5/128` |
| Provider next hop `P` | `fd42:900::a4/128` |
| Lab prefix | `fd42:900::/64` |
| Internal table | `10000` |
| Provider table | `10001` |
| Internal lookup priority | `21029` |
| Provider lookup priority | `21030` |
| Terminal priority | `21031` |
| Route protocol | `194` |
| Preferred metric | `1024` |
| Guard metric | `4096` |

The machine-readable manifest is `docs/phase-vii-b/resource-manifest.json`. The target command forms
are:

```text
# rules
ip -6 rule add from fd42:901::a1 unreachable pref 21031
ip -6 rule add from fd42:901::a1 lookup 10001 pref 21030
ip -6 rule add from fd42:901::a1 lookup 10000 pref 21029

# table 10001 — provider path and guards
ip -6 route add unreachable default metric 4096 proto 194 table 10001
ip -6 route add fd42:900::/64 via fd42:900::a4 dev vxlan900 metric 1024 proto 194 table 10001
ip -6 route add unreachable fd42:900::a2/128 metric 4096 proto 194 table 10001

# table 10000 — internal whitelist
ip -6 route add unreachable fd42:900::a2/128 metric 4096 proto 194 table 10000
ip -6 route add fd42:900::a2/128 dev vxlan900 metric 1024 proto 194 table 10000
```

The provider covering route is the **narrowest** route that reaches both controlled destinations:
the verified lab prefix only. There is no unicast default. The provider internal guard is more
specific than the covering route. There is no competing exact-prefix provider unicast route for
`I`.

Install order for the target sequence:

```text
B: terminal → provider default guard → provider covering unicast → provider lookup
C: provider internal-prefix guard → internal-prefix guard → internal unicast → internal lookup
D: withdraw internal unicast
E: withdraw internal lookup → restore internal lookup
F: restore internal unicast
G: remove internal lookup → provider lookup → internal unicast → internal guard
   → provider internal guard → provider covering unicast → provider default guard
   → terminal rule (last)
```

The terminal rule is retained until every experimental lookup and route is gone. No table is ever
flushed. Every deletion is an exact owned tuple; a foreign object at an owned priority or prefix is
refused and preserved.

## 4. Experimental sequence

Each phase sends **ten** matching datagrams to each controlled destination and **five** control
datagrams, with unique experiment/phase/destination/sequence payload tags. “Delivered” means the
listener observed the payload; “path” means the endpoint capture observed the frame with the
expected source MAC. A zero is only accepted when the sender capture and capture health are valid.

| Stage | Mutation / state | Required observation |
|---|---|---|
| A | Original baseline; no R3 objects | `I` 10/10 and `E` 10/10 delivered at `E2` from the router MAC; `E3` 0; control 5/5; both destinations traverse the ER-X |
| B | Terminal, provider default, provider covering `/64` via `P`, provider lookup | `I` and `E` each 10/10 observed at `E3` and forwarded to `E2` from the `E3` MAC; 0 router-MAC deliveries; control 5/5; no internal whitelist yet |
| C | Provider internal guard, internal guard, internal unicast, internal lookup | `I` 10/10 at `E2` from the router MAC, 0 at `E3`; `E` 10/10 at `E3`/`E2` from the `E3` MAC; control 5/5; route-get names table `10000` for `I`, table `10001` for `E` |
| D | Withdraw only the owned internal unicast; both guards and both lookups retained | `I` 0 at `E2`, 0 at `E3`, 0 main-path; `E` 10/10 via `P`; control 5/5; table `10000` shows the guard, table `10001` shows its guard and covering route; route-get rejects `I`. Independent internal-guard discrimination is the off-device D2 test, not this target observation |
| E | Withdraw only the owned internal lookup; provider guard and covering route retained | `I` 0 at `E2`, 0 at `E3`, 0 main-path even though the provider `/64` can forward `I`; `E` 10/10 via `P`; control 5/5; restore the internal lookup in the safe order |
| F | Restore the exact internal unicast | `I` 10/10 internal (router MAC at `E2`, 0 at `E3`); `E` 10/10 provider; control 5/5 |
| G | Close the mutation window; ordered full cleanup; independent absence; original forwarding | all owned rules/routes absent at priorities `21029/21030/21031` and in both tables; `I` and `E` 10/10 on the original main path; control 5/5; watchdog, runtime and staging artifacts gone |

Stage D's target rejection is corroborated by the actual table states and the RPDB order. The
independent internal-table guard evidence is the off-device D2 packet-path test: it removes only the
provider guard, keeps the internal lookup and internal guard, withdraws the internal unicast, and
shows actual `I` rejection (0 at `E2`, 0 at `E3`, 0 main) while `E` continues via `P`. The target
report must not claim that distinction from stage D alone.

## 5. Evidence rules

* Ten matching packets per tested destination per phase; five control packets per phase.
* Unique payload tags `R3-<run>-<phase>-<destination>-<sequence>`.
* Sender observation from `E1`; independent listener observation at `E2`; independent provider
  observation at `E3`.
* Every capture read checks the capture process is still live and the file is non-empty and
  parseable. Kernel drop statistics are recorded.
* Explicit intended and unintended path counts per phase and destination.
* Actual `ip -6 rule show`, `ip -6 route show table 10000`, `ip -6 route show table 10001` and
  `ip -6 route get ... from S iif <if>` observations. Route-get is corroboration only.
* The experiment, orchestration, device cleanup and controller cleanup verdicts are separate.

## 6. Recovery and ownership

R3 preserves RI-1 through RI-7 and the qualified R2 recovery design:

* monotonic mutation deadline anchored on the target clock at the boundary;
* device-local `systemd-run` watchdog, three bounded recovery attempts, permanent mutation-window
  closure, exact ownership checks, positive absence verification, independent verification before
  disarm, separate verdicts, exclusive qualification lock;
* the watchdog and runtime are `sadr-r3-*`; R2 artifacts are untouched.

R3 adds these owned-object boundaries: internal table `10000`; provider-table internal-prefix
guard; internal-prefix guard; internal unicast; internal lookup at `21029`. Recovery removes
**all** of them, verifies both tables and all three priorities, and retains the terminal rule until
the lookups and routes are gone. The independent verifier must check:
`21029`, `21030` and `21031` absent; no selector anywhere; table `10000` empty/absent; table `10001`
empty/absent; no `proto 194` route in any table; protected rules `10410–10414` = 5; table `41913` =
2; no `sadr-r3` timer, runtime or staging artifact.

Fault injection covers the new boundaries: after each new install step, at each new withdrawal,
during internal lookup restoration, at internal-table foreign-object refusal, at two-table
verification failure, and at the new teardown points. The affected historical recovery scenarios are
re-run against the R3 binding.

## 7. Timing

The R2 split schedule is not inherited blindly. The R3 model is:

* deploy 11 s;
* seven probe phases at 4 s = 28 s (the modelled phase allowance rounds the measured
  `10 × 0.2 + 1.5 = 3.5 s` phase up to 4 s);
* 39 charged SSH round trips at 1.4 s = 54.6 s;
* teardown 8 s and local cleanup 2 s;
* total model 103.6 s, rounded up to 104 s; plus the 15 s normal-sequence margin = 119 s.

Proposed schedule inside the 240 s maximum:

| Point | Seconds from the mutation boundary |
|---|---|
| Mutation-admission cutoff | 120 |
| Watchdog activation | 130 |
| Verified-absence deadline | 220 |
| Final authorization boundary | 240 |
| Recovery budget (3 × (12 + 8) + 2 × 2, with overhead) | 85 |
| Teardown reserve | 20 |

Checks: `119 ≤ 120`; `130 + 85 = 215 ≤ 220`; `220 + 20 = 240`. The model uses the R2 measured
per-round-trip figure of 1.4 s; the target readiness preflight must re-measure SSH latency and
recompute before the boundary. If the measured model plus margin does not fit 120 s, the run stops
before mutation and returns a split-experiment or revised-duration request. The 240 s window is not
extended.

## 8. Production gates before mutation

All of the following must pass, in order:

1. off-device real-kernel R3 A–G with actual packet paths and the D2 discrimination;
2. R3-specific recovery fault injection and re-run of the affected recovery scenarios;
3. targeted independent review of the R3 extension with findings dispositioned;
4. frozen executable manifest and green CI on the exact commit;
5. exact route/rule tuples bound in the authorization candidate;
6. current production baseline, table `10000`/`10001` availability and priorities
   `21029/21030/21031` available;
7. synthetic traffic containment and standalone plus in-session baseline qualification;
8. conservative timing fit from fresh measurements;
9. fresh explicit operator readiness, independent IPv4 emergency session, recovery privilege and
   acceptance of the manual procedure and intervention threshold;
10. device-local recovery mechanism verified.

The authorization is consumed at the first privileged temporary router-side deployment. No
automatic mutating retry is permitted. If independent guard discrimination would require resources
outside this envelope, stop and return a narrowly scoped amendment request.

## 9. Manual recovery (two tables, three rules)

Primary: the deployed `r3-cleanup.sh` with the exact arguments, which locks, writes the closed
marker, removes in the reviewed order and verifies absence. Fallback exact commands, only if the
script is unavailable:

```sh
sudo -n ip -6 rule del from fd42:901::a1 lookup 10000 pref 21029
sudo -n ip -6 rule del from fd42:901::a1 lookup 10001 pref 21030
sudo -n ip -6 route del fd42:900::a2/128 dev vxlan900 metric 1024 proto 194 table 10000
sudo -n ip -6 route del unreachable fd42:900::a2/128 metric 4096 proto 194 table 10000
sudo -n ip -6 route del unreachable fd42:900::a2/128 metric 4096 proto 194 table 10001
sudo -n ip -6 route del fd42:900::/64 via fd42:900::a4 dev vxlan900 metric 1024 proto 194 table 10001
sudo -n ip -6 route del unreachable default metric 4096 proto 194 table 10001
# Only after reading both tables and all three priorities and confirming that
# every owned lookup and route is absent:
sudo -n ip -6 rule del from fd42:901::a1 unreachable pref 21031
```

Every route deletion uses the exact type/metric/protocol tuple, because a type-only
`ip route del` can remove a sibling route at the same prefix. Do not flush either table. The
terminal rule is last and is retained while any owned or unreadable object remains. Independent
verification must read both tables and all three priorities, check the protected rule count and
table `41913`, and treat an unreadable/empty/truncated read as unverified, never as absence.

## 10. Scope freeze

No R4 execution, package installation, migration, firewall exception, HWNAT/FOE change, BGP
withdrawal or reboot. Do not modify `main`, table `41913`, rules `10410–10414`, production
interfaces or VXLAN/FRR/EVPN configuration. No additional provider table. G1a, G1d and G2 remain
unresolved release gates; request C remains unauthorized; PR #1 stays draft; no release tags or
package publication.
