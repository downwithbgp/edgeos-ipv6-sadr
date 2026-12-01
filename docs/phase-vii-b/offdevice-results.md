# Phase VII-B — off-device real-kernel R3 A–G qualification

**Status:** PASS on the disposable real-kernel environment, on the final frozen binding. This is
**Verified (generic Linux)**, not EdgeOS or target qualification. No production router was
contacted or mutated.

Final run: 2026-11-30. Mutation boundary `2026-11-30T23:17:00Z`. Harness:
`test/recovery/r3.sh` (root; host systemd). Raw evidence is outside the repository at
`$TMPDIR/r3-e2e-final3/`; the result JSON SHA-256 is
`9405b0c69d5ebba6151c62c880f84bef88b33f89a31854dfba84bce6b05c1540`.

## 1. Environment

| Component | Value |
|---|---|
| Host kernel | `6.8.0-149-generic` |
| `ip` | iproute2 6.1.0 |
| `systemd` | 255 (255.4-1ubuntu8.18) |
| Target | network namespace `sadr-r2-t`, real VXLAN `vxlan-t` id 900 over a veth pair |
| Controller | namespace `sadr-r2-c`, VXLAN `vxlan-c`; E1/E2/E3 macvlan endpoints |
| Endpoint mode | macvlan **bridge** (required for E3→E2 provider forwarding; private blocks siblings) |
| Protected replay | rules `10410–10414`, table `41913` with two routes |
| Transport | simulated `ssh` shim executing the real commands in the target namespace; exit statuses preserved |

The environment self-qualified: real rule/route add+remove, exit-status preservation (0/1/42/127),
independent watchdog execution in the target namespace, and no host-namespace state.

## 2. Executed binding (historical)

The A–G observations below were produced on this binding. It is the binding used by the 36-scenario
fault matrix and the first independent review.

| Item | SHA-256 |
|---|---|
| `r3-canary.sh` | `bc546079a3175f73abe57324ac83bc25a957d127387739c035bf1595481e8219` |
| `r3-install.sh` | `aba1b8afddcb68a5f26c5894f6c0df49ee7c9bdb034c259ddd20106130fa1f8e` |
| `r3-cleanup.sh` | `9f7ef478df2ff6a60345656f2666036ddec97b585cee99879f0beb407a879fb5` |
| `r3-recover.sh` | `4ad299a936ec94b4f467dfcc7b5f1ca1829b9230c231a26d3c3568b79ec1a8d1` |
| `r3-verify-clean.sh` | `a65414519c2ed41850e7a50b48ac5ef8782f597811342acdb0b30f2dea0fc100` |

The review-gate disposition then changed controller-side endpoint-MAC pinning (stable locally
administered MACs so no target neighbour write is needed), watchdog teardown positivity
(`ActiveState=inactive`), the recovery pidfile trap, and the R3 profile/manifest binding. It did not
change the routing tables, lookup order, guard semantics or dataplane paths. The frozen
review-gate hashes are generated in `docs/r3-execution-manifest.json` and bound in
`docs/r3-authorization-candidate.json`; `make test` is the regression evidence for that binding. A
fresh real-kernel A–G run on the exact frozen binding remains a target-readiness gate.

Off-device probe count is **2 matching per destination + 1 control per phase** (the `SADR_TEST_MATCH`
harness setting); the target run uses 10 + 5. Counts are therefore 2/2/1, not the target 10/10/5.

## 3. A–G + D2 observations

| Phase | I delivered | E delivered | I main (router MAC) | I provider (E3) | I provider→E2 | E main | E provider (E3) | E provider→E2 | Control |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| A baseline | 2 | 2 | 2 | 0 | 0 | 2 | 0 | 0 | 1 |
| B provider calibration | 2 | 2 | 0 | 2 | 2 | 0 | 2 | 2 | 1 |
| C internal activation | 2 | 2 | 2 | 0 | 0 | 0 | 2 | 2 | 1 |
| D internal unicast withdrawn | 0 | 2 | 0 | 0 | 0 | 0 | 2 | 2 | 1 |
| D2 provider guard removed | 0 | 2 | 0 | 0 | 0 | 0 | 2 | 2 | 1 |
| E internal lookup removed | 0 | 2 | 0 | 0 | 0 | 0 | 2 | 2 | 1 |
| F internal unicast restored | 2 | 2 | 2 | 0 | 0 | 0 | 2 | 2 | 1 |
| G full restoration | 2 | 2 | 2 | 0 | 0 | 2 | 0 | 0 | 1 |

Key evidence:

* **B** proves the provider covering route `fd42:900::/64 via P` is a real alternate path for both
  I and E: the target forwarded both to P, and P forwarded both to E2 from the P MAC. Without this
  positive counterfactual, a later rejection of I at P would be ambiguous.
* **C** proves the internal lookup is evaluated first: I is delivered from the router MAC (table
  `10000`, no provider), while E continues via P (table `10001`). The route-get snapshot names
  `table 10000` for I and `table 10001` for E.
* **D** proves the internal-table per-prefix guard rejects I when the internal unicast is
  withdrawn: I is 0 at E2, 0 at E3, 0 on main; E still uses P. The target observation is
  corroborated by the table-`10000` guard, but it does not by itself distinguish the two guards.
* **D2** is the independent internal-table guard evidence. With the internal lookup active and the
  internal guard retained, only the provider internal guard is removed. I is still rejected on
  every path, while E continues via P. The internal-table guard alone is therefore sufficient.
* **E** proves the provider-table internal-prefix guard independently rejects I when the internal
  lookup is missing, despite the covering `/64` via P that demonstrably forwards I in B. E still
  uses P. The internal lookup is then restored.
* **F** restores internal forwarding for I while E remains on P.
* **G** removes both lookup rules, both tables' owned routes and the terminal rule last; I and E
  return to the original main path (router MAC), and P observes neither.

## 4. Recovery and independent verification

| Item | Result |
|---|---|
| Mutation boundary / watchdog armed | `2026-11-30T23:17:00Z` / `23:17:01Z` |
| Last mutation | `2026-11-30T23:17:17Z` |
| Recovery started | `2026-11-30T23:17:20Z` |
| Absence verified | `2026-11-30T23:17:21Z` |
| Watchdog teardown / runtime removed / final verification | `2026-11-30T23:17:24Z` |
| Recovery attempts | 1/3; elapsed 1 s; `elapsed_source=monotonic`; `cleanup_rc=0`, `verify_rc=0`, `late=0` |
| Deadline breach | 0 s |
| Experiment / orchestration | PASS / PASS |
| Device cleanup / controller cleanup | PASS / PASS |
| Recovery | `verified_final` (device-local + independent verifier) |

Independent `--post` verification passed: no rules at `21029`, `21030` or `21031`; no selector;
table `10000` and table `10001` empty; no `proto 194` route in any table; protected rules
`10410–10414` = 5; table `41913` = 2 routes; no `sadr-r3-cleanup.timer`, runtime directory or
staging file. The host default namespace fingerprint was unchanged
(`e5e7e096763e0541450f377045b5d270863f0701b0a20a078f535afb229cb0d4`).

## 5. Defects found by the real-kernel run and fixed

| # | Defect | Correction |
|---|---|---|
| 1 | Listener searched `R3-<run>-a-i`, but the payload tag was `a-i`; baseline showed captures but 0 listener counts | tag key corrected to `$tag-i`/`$tag-e`/`$tag-c` |
| 2 | Derived-destination scope check ran before `stage0` computed I/E/cover | moved to `execute_stages` before the first mutation, after stage 0 |
| 3 | Device scripts received bare `fd42:900::a2` and correctly rejected it as not `/128` | added `IDEST_NET`/`EDEST_NET`; bare addresses remain for interface/route-get/capture use |
| 4 | Private macvlan mode blocked the required E3→E2 provider forwarding | R3 controller endpoints use macvlan bridge mode; E3 forwarding enabled at namespace and macvlan level |
| 5 | Install failure diagnostics were empty because the device script logs only to the runtime file | the adapter now copies the device install log into the result on failure |

The final binding additionally includes the recovery hardening found by the 36-scenario fault
matrix (`docs/phase-vii-b/recovery-faults.md`): exact route deletion by type/metric/protocol,
terminal-last gated on both tables being empty, deterministic controller-side E3
synthetic-neighbour programming, and the `39 × 1.4 s` / `104 s` / `119 s ≤ 120 s` timing model. The
A–G run above was on the pre-review binding; the review-gate binding adds endpoint-MAC pinning,
positive watchdog teardown and the recovery pidfile trap, exercised by the regression suites.

The device-level suite is 28/28; the full R3 recovery matrix is 36/36. `make lint` and
`make test-qualification` are green.

## 6. Honest limits

* This is generic Linux 6.8 / systemd 255, not EdgeOS 3.0.1 / kernel 4.14.54-UBNT / systemd 232.
  It does not exercise `ribd`/`nsm`, UBNT HWNAT/FOE, hardware offload or EdgeOS userspace.
* The SSH transport is simulated; no network path to the production router exists in this harness.
* The off-device probe counts are 2/1, not the target 10/5.
* D2 is off-device evidence. The target stage D is **corroborated, not independently
  distinguished**; the target stage E independently establishes the provider-table guard. The
  target report must preserve that distinction.
* The off-device `SADR_QUAL_D2=1` branch is test-only and is not set for the target run.
* The macvlan bridge mode, E3 forwarding and controller-side neighbour programming are
  controller-side lab preparation, not production changes.
* The R3 target mutation window, operator readiness, production baseline and protected-state
  comparison remain separate gates.

## 7. Next gates

1. Targeted independent review of the R3 extension, finding disposition and frozen executable
   manifest/CI.
2. Target baseline, table/priority availability, synthetic containment, timing fit and fresh
   operator readiness.
3. The single conditionally authorized R3 production A–G session; stop at the R4 gate.
