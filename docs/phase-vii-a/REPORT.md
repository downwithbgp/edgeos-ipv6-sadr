# Phase VII-A — full R2 target-platform qualification report

**Status: R2 PASS on the production ER-X. R3 is NOT AUTHORIZED and NOT EXECUTED. No release.**
The one authorized full R2 session was executed under the Phase VII-A conditional authorization;
the authorization was consumed at the mutation boundary and is retained as `r2-authorization.json`.

Evidence labels: **Verified (target)** — observed on the exact ER-X; **Verified (generic Linux)** —
reproduced in the disposable namespace lab; **Unverified** — requires a named experiment.

## 1. Production baseline and coexistence assessment

Read-only immediately before the run: ER-e50 / `EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407` /
kernel `4.14.54-UBNT` / systemd 232 / iproute2 `ss171113`. IPv6 RPDB: 7 rules, 5 protected at
`10410–10414`, 2 routes in table `41913`; table `10001` empty; `21030/21031` free; selector absent.
`edgeos-vxlan` 0.3.0 + kmod installed; no FRR package/process/config or EVPN state; vendor Quagga
`bgpd` active with 2 neighbors / 1 established; HWNAT and IPSec modules loaded; ~123 MiB memory
available; `/run` ~123 MiB free. No concurrent edgeos-vxlan/FRR/EVPN qualification was found; host
containers are foreign and disconnected; the inert FRR socket was left untouched.

The R2 envelope is disjoint from the protected production state: table `10001` and priorities
`21030/21031` only; table `41913`, rules `10410–10414`, the main table, table `10000`, interfaces,
VXLAN, FRR/EVPN and BGP were not modified.

## 2. Operator-readiness attestation

The independent operator session from `<operator-source>` to
`<router-independent-management-address>` (exact IPv4 addresses supplied in the readiness
confirmation, not committed) was staffed throughout. Recovery privilege was verified with
`sudo -n true`. The four-object procedure and the **180 s manual intervention threshold** were
accepted. The reviewed procedure is `docs/phase-vii-a/readiness-and-manual-recovery.md` (commit
`535147a`): lock-coordinated `r2-cleanup.sh` invocation, fallback order lookup → unicast →
unreachable default → terminal last, read-status-checked absence verification, no table flush. No
manual intervention was required. The operator session remained established before and after the
run.

## 3. Final executed artifact manifest

| Item | Value |
|---|---|
| Execution manifest | `40bc091e3900e9d81b66e29b2b635e6c786d534759318ae4aa8392713f023c9b` |
| `r2-canary.sh` | `3e56c0c4627a3b4797fd50e7c708f161578ac8d048ff337e14de38cdf29d56a9` |
| `r2-install.sh` | `04936146966d150ed84b06d7e432a2fda5e5989b7a75405ad92e9c6fbd351771` |
| `r2-cleanup.sh` | `1fe49ceee5028f5ea59e329fb6370c0a425dd0cd3de776709cd636c2ed5e3bf4` |
| `r2-recover.sh` | `5dbf22106e83a84ea6338ca6bf5e67d190353dd2922ac1bbc829e8e61efccac8` |
| Independent verifier | `565fd0dfc652eaa40a4b46e5706185f851f1e0683189d2f01feee6c04bc6e31a` |
| Candidate v2 | `docs/r2-authorization-vii-post-canary-candidate-v2.json`, SHA-256 `a6a336f8…` |
| Active authorization | SHA-256 `01e046fb…`, consumed at the boundary; retained record SHA-256 `5edc8f55…` |
| Sanitized result summary | `docs/phase-vii-a/r2-result-summary.json`, SHA-256 `b332472d…` |

The original reviewed v1 candidate remains at `docs/r2-authorization-vii-post-canary-candidate.json`
with its accepted SHA-256 `5ffd86cf…`; v2 revises only the timing schedule required by §6.

## 4. Authorization and mutation-boundary timestamps

| Event | UTC |
|---|---|
| Authorization `not_before` (actual execution initiation) | 2026-11-30T20:44:22Z |
| Authorization `not_after` (+600 s) | 2026-11-30T20:54:22Z |
| Mutation boundary / authorization consumed | 2026-11-30T20:45:58Z |
| Run finished | 2026-11-30T20:47:08Z |

The boundary is inside the authorization window; no timestamp was fabricated or extended.

## 5. Measured timing preflight and watchdog schedule

Measured controller→target latency: `ssh true` 800–980 ms (median ~840 ms); rule read 806–844 ms;
batched read 835–955 ms. Standalone baseline (final adapter): stage 0 4 s, target preflight 16 s,
stage A 4 s, 10/10 matching and 5/5 control. Model 78 s + 15 s margin = 93 s ≤ **110 s mutation
cutoff**. Watchdog activation **120 s**; attempt worst case `3 × (12+8) + 2×2 = 64 s`; conservative
budget **85 s**; `120+85 = 205 s ≤ 210 s` verified-absence deadline; `210+30 = 240 s` final
boundary.

The timer was armed at 20:46:07Z with `fires_in=110s`, `AccuracyUSec=1s`; it did not fire because
normal stage F restoration completed first. It was disarmed at 20:46:55Z after both verifiers
passed. The separate staffed canary proved the target timer fires and recovers independently.

## 6. A–F packet counts and forwarding observations

| Stage | Matching | Provider path | Delivered at DEST | Main path | Control |
|---|---|---|---|---|---|
| A original baseline | 10/10 | — | — | 10/10 | 5/5 |
| B provider selection | 10/10 sent | **10/10** | 0 | 0 | 5/5 |
| C table-guard rejection | 10/10 sent | 0 | 0 | 0 | 5/5 |
| D terminal-RPDB rejection | 10/10 sent | 0 | 0 | 0 | 5/5 |
| E provider restoration | 10/10 sent | **10/10** | 0 | 0 | 5/5 |
| F full restoration | 10/10 | — | 0 | **10/10** | 5/5 |

The provider next hop is a distinct controller endpoint; the main path is observed at the
destination endpoint. E1/E2/E3 captures were live and parsed; the raw capture statistics and
packets remain in the execution directory outside the repository. Control delivery was uninterrupted
in every stage. No unexpected main-table fallback occurred in C or D.

## 7. Exact RPDB and routing-table transitions (UTC)

| Time | Transition |
|---|---|
| 20:46:09 | terminal rule `from fd42:901::a1 unreachable pref 21031` added |
| 20:46:12 | provider-table unreachable default added in table 10001 |
| 20:46:13 | unicast route `fd42:900::a2/128 via fd42:900::a4` metric 1024 proto 194 added |
| 20:46:14 | lookup rule `from fd42:901::a1 lookup 10001 pref 21030` added |
| 20:46:20 | C: only the unicast route withdrawn |
| 20:46:25 | D: only the table-level unreachable default withdrawn; terminal retained |
| 20:46:31 | E: unreachable default restored |
| 20:46:32 | E: unicast route restored |
| 20:46:38 | F: lookup rule deleted |
| 20:46:39 | F: unicast, unreachable default, then terminal deleted last |
| 20:46:39–45 | positive absence verified by the cleanup and verifier |

## 8. Independent table-level terminal rejection (stage C)

With the unicast route withdrawn and the table-level unreachable default plus terminal RPDB rule
retained: 0 matching delivered, 0 observed on the main path, control 5/5. The rejection occurred at
the table guard; no main-table fallback.

## 9. Independent RPDB-level terminal rejection (stage D)

With the table guard withdrawn and the provider lookup plus terminal RPDB rule retained: the empty
table falls through to the terminal rule; 0 matching delivered, 0 on the main path, control 5/5.

## 10. Provider forwarding restoration (stage E)

The exact default and unicast route were restored: matching 10/10 through the provider next hop,
0 delivered at the destination, control 5/5.

## 11. Original forwarding restoration (stage F)

After ordered removal of the lookup rule, unicast route, table guard and terminal rule: matching
10/10 through the main table, control 5/5, recovery state `verified_final`. The terminal rule was
removed last.

## 12. Recovery-attempt evidence and deadline compliance

| Item | Result |
|---|---|
| Attempt | 1/3; 20:46:38–41Z |
| Elapsed / source | 3 s / monotonic |
| Monotonic values | 339935 → 339938 |
| `cleanup_rc` / `verify_rc` | 0 / 0 |
| `late` | 0 |
| Deadline breach | 0 s |
| Absence verified | 20:46:47Z |
| Final independent verification | 20:46:58Z |
| Watchdog teardown | 20:46:55Z |
| Runtime removed | 20:46:57Z |
| Final boundary | 20:49:58Z |

The run finished 170 s before the final boundary. The watchdog was armed and verified active;
normal restoration completed before it fired. The separate target canary proved the device-local
timer fires and recovers without the controller.

## 13. Verified rule, route, timer and runtime cleanup

Adapter: `cleanup.device=pass`, `cleanup.local=pass`, `rules.absent=true`, timer
`LoadState=not-found`, runtime directory absent. Independent controller-side
`r2-verify-clean.sh --post` returned 0. Final target state: 7 IPv6 rules, 5 protected at
`10410–10414`, 2 table-41913 routes, 0 rules at `21030/21031`, selector absent, table `10001`
empty, no timer or runtime.

## 14. Independent production-state comparison and observability

The pre-R2 baseline (7/5/2, table `10001` empty, no owned state) is restored by the observable
counts. IPv4 and IPv6 forwarding are 1/1; `vxlan41913` is UP; the Route64 gateway is reachable;
DNS is active and resolving; BGP remains 2 neighbors / 1 established with `bgpd` active; HWNAT and
IPSec modules are loaded; memory ~123 MiB available and `/run` ~123 MiB free; management, internal
IPv4 and lab VXLAN are reachable. No new ribd/nsm message appeared in `/var/log/messages` during the
20:45–20:47Z window; vendor services were not restarted or instrumented. Per-flow acceleration and
G1a remain UNKNOWN/UNQUALIFIED; this run does not establish accelerated SADR correctness or
established-flow transition safety.

## 15. Separate verdicts

| Verdict | Result |
|---|---|
| Experiment | **PASS** |
| Orchestration | **PASS** |
| Device cleanup | **PASS** |
| Controller cleanup | **PASS** |
| Recovery | **PASS** (verified_final) |
| Overall adapter result | **PASS**, no failure |

## 16. Exact commits and CI conclusions

| Commit | Purpose | CI push / PR |
|---|---|---|
| `29cc7e3` | VI-I monotonic deadline | `46494925818` / `46494935725` success |
| `31a2471` | VI-I readiness package | `46496226235` / `46496244004` success |
| `7dceb39` | elapsed-source evidence fix | `46498561829` / `46498572018` success |
| `e010a62` | VI-I evidence and candidate | `46500091302` / `46500106439` success |
| `b2bf464` | Phase VII-A split 240 s schedule | `46507293856` / `46507304688` success |
| `535147a` | R2 operator readiness and manual recovery | `46508310703` / `46508320897` success |

Each run contains `lint-and-unit`, `package` and `netns`; all jobs succeeded. The final evidence
commit's CI is reported in the delivery message.

## 17. Updated R3 readiness assessment

R2 passing satisfies the R3 contingency stated in `docs/phase-vi-e/r3-request.md`. R3 is the
internal-destination whitelist; the request is **NOT AUTHORIZED and NOT EXECUTED**. R3 requires a
fresh scoped authorization, a re-run timing model (it adds one probe phase and two device commands),
and operator readiness. G1a (acceleration-disabled SADR correctness) remains **BLOCKED**; G1d and G2
remain release-blocking; request C remains unauthorized. R3 execution is outside this instruction;
the next step is a separate R3 authorization request, not execution.

## Scope freeze

No R3 execution, SADR package installation, production migration, firewall exception, HWNAT/FOE
change, BGP withdrawal or reboot. The main table, table `10000`, protected table `41913`, protected
rules `10410–10414`, interfaces, VXLAN/FRR/EVPN configuration and unrelated packages/services were
not modified. G1d and G2 remain release-blocking. PR #1 remains draft and unmerged; no tag or
release was published. The experiment's only mutations were the authorized table-10001 and
`21030/21031` objects, all removed and independently verified absent.
