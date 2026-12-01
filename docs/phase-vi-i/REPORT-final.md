# Phase VI-I — final report (resumed session, 2026-11-30)

**Status:** single-rule target recovery qualification complete on the production ER-X; the fresh
unsigned R2 candidate is prepared but **not activated and not executed**. No R2/R3 execution, package
installation, migration, release or hardware-qualification claim is made.

Evidence labels follow the project vocabulary: **Verified (target)** is an observation on the exact
ER-X; **Verified (generic Linux)** is the disposable namespace lab; **Unverified** names an open
experiment.

## 1. Repository and executable-binding status

| Item | Value |
|---|---|
| Branch / PR | `feat/v0.1.0`; PR #1 open, **draft**, unmerged |
| HEAD at the qualification | `7dceb391301c3f6be1f56855e48ccf4f021eaea4` |
| Execution manifest | `5d96420946d8986c6414a9b9bebb6f1aac1e695eab88f17bc9de372ae9719968` |
| `r2-canary.sh` | `9f04c824f3e72feca0e2d0b4c14f67b6ebfbcd4472fac14a297f6044c0098a1b` |
| `r2-install.sh` | `e01fe02a1c8395990e01f86ff80b596f2fdea270220974247acd25b8231fc5f8` |
| `r2-cleanup.sh` | `1fe49ceee5028f5ea59e329fb6370c0a425dd0cd3de776709cd636c2ed5e3bf4` |
| `r2-recover.sh` | `5dbf22106e83a84ea6338ca6bf5e67d190353dd2922ac1bbc829e8e61efccac8` |
| Independent verifier | `565fd0dfc652eaa40a4b46e5706185f851f1e0683189d2f01feee6c04bc6e31a` |

Commits in this session (oldest first):

| Commit | Purpose | CI (push / PR) |
|---|---|---|
| `29cc7e3` | Monotonic deadline implementation, tests, docs, manifest `3751604f…` | `46494925818` / `46494935725` — all jobs success |
| `31a2471` | Canary readiness package | `46496226235` / `46496244004` — success |
| `7dceb39` | Elapsed-source evidence fix, manifest `5d964209…` | `46498561829` / `46498572018` — all jobs success |

Each CI run contains `lint-and-unit`, `package` and `netns`; all completed successfully. The final
evidence commit's CI is reported in the delivery message.

## 2. Production baseline delta since the last accepted SADR qualification

Read-only survey on 2026-11-30. No production object was changed.

| Item | Observation |
|---|---|
| Identity / firmware / kernel / systemd / iproute2 | unchanged (`ER-e50`, `v3.0.1.5862409.250924.1407`, `4.14.54-UBNT`, systemd 232, iproute2 `ss171113`) |
| IPv6 RPDB | 7 rules total; 5 protected at `10410–10414`; `0` at `21030`/`21031`; selector absent |
| Table `41913` | 2 routes via `vxlan41913` (production Route64 state, untouched) |
| Table `10001` | empty; proto `194` count 0 |
| Lab VXLAN | `vxlan900`/`vxlan900c` present and reachable in both directions; `fd42:900::1` and `fd42:900::2` |
| FRRouting / EVPN | no FRR package, process, config or EVPN state; an inert `/run/frr/zserv.api` socket remains from the paused development (no listener/process; left in place) |
| Vendor Quagga | `bgpd` active; 1 established neighbor with 0 prefixes, 1 active; production BGP, untouched |
| edgeos-vxlan | 0.3.0 + kmod installed; production `vxlan41913`; foreign, untouched |
| HWNAT / offload | configured enabled; HWNAT and IPSec modules loaded; statistics unavailable; unchanged |
| Resources | ~122 MiB available; `/run` ~123 MiB free; load ~1.2 |
| SADR units/runtime | none |

Delta: the routing counts and protected priorities are unchanged; the lab VXLAN is now present
(removing the VI-E topology blocker). No unexpected experimental residue was found on the router
apart from the inert FRR socket. The previous seven-rule/five-protected/two-route baseline therefore
still holds.

## 3. Cross-project coexistence and resource collision

- `edgeos-vxlan` owns the production `vxlan41913`, table `41913` and rules `10410–10414`; these were
  never touched. R2 uses only table `10001` and priorities `21030`/`21031`, so the envelopes do not
  overlap.
- No active edgeos-vxlan qualification harness was found. Host-side FRR/EVPN containers
  (`frr-mips-build`, `frr-mips-runtime`, `frr-mips-gdb`, `rc3-peer`, buildkit) are foreign, have no
  established connection to the ER-X and were left untouched.
- The single-rule canary used only priority `21031`; it did not use the lab VXLAN, BGP, firewall or
  any package.

## 4. Exclusive qualification access

- No SADR process, unit, timer, runtime directory or lock was active on the router; the controller's
  `/run/sadr-qualification.lock` was free.
- Only two management sessions existed: the controller and the independent operator session on a
  separate management address. The operator session was staffed for the qualifying re-run and was
  verified present before and after the mutation.
- No other project lock or resource was removed.

## 5. Deadline implementation disposition

The five wall-clock enforcement points (installer admission, watchdog offset, wrapper lateness,
controller elapsed limit and late-recovery verdict) are now anchored on the target monotonic clock:

- At the boundary the adapter reads `/proc/uptime` and records `BOUNDARY_UPTIME` and
  `DEADLINE_UPTIME = BOUNDARY_UPTIME + DEADLINE`; UTC remains the audit form.
- Installer admission refuses at or beyond `DEADLINE_UPTIME` and refuses an unreadable clock; UTC is
  a fail-closed secondary bound at admission.
- The watchdog offset is `DEADLINE_UPTIME - device_uptime - 2`; a value below the boundary (reboot
  reset) refuses to arm.
- The wrapper records lateness from the monotonic start, treats a reset as fail-closed, and records
  `elapsed_source`; a missing clock falls back to UTC with one recorded warning.
- The controller limit and the late-recovery verdict use monotonic time; a reset is recorded as a
  breach.
- The adapter passes the documented 12 s cleanup / 8 s verify bounds explicitly; the timing model
  charges the three added clock reads (28 post-boundary round trips).

Tests: backward/forward wall-clock cases, an unreadable clock, and a reboot reset in both `test-r2`
and `test-recover`; full unit suite 642/642; A–F PASS; 28/28 injection matrix; 3/3 watchdog. The
first canary exposed a label-only defect (`elapsed_source=utc` from a command substitution); it was
fixed in `7dceb39`, and the staffed re-run records `elapsed_source=monotonic`.

## 6. Operator readiness

The exact IPv4 management addresses were supplied in the readiness confirmation and are deliberately
not committed. The package was:

- controller path: key-based SSH to the router's controller management address;
- independent operator path: a separate SSH session from the operator host to a different router
  management address, surviving controller termination;
- privilege check: `sudo -n true && echo privilege_ok`;
- manual recovery, emergency only:
  `sudo -n ip -6 rule del from fd42:901::a1/128 unreachable pref 21031`, verified by
  `sudo -n ip -6 rule show | grep -c '^21031:'` returning `0`;
- maximum mutation window 120 s; watchdog at +10 s; normal recovery 2–4 s; standby 3–5 minutes;
- **manual intervention threshold: +30 s after the rule install**, with automatic recovery recorded
  as FAIL if intervention is needed.

The first run was executed after the chat confirmation but the independent session had ended at
19:33Z; the re-run was explicitly directed and staffed. No manual intervention was needed in either
run.

## 7. Single-rule autonomous recovery evidence

### Staffed qualifying run (2026-11-30)

| Event | UTC |
|---|---|
| Authorization valid | 19:50:04Z |
| Baseline verified | 19:50:08Z |
| Assets deployed and hash-verified | 19:50:12–15Z |
| Boundary / monotonic deadline | 19:50:19Z; uptime 336552 / 336672 |
| Exact rule installed and verified at `21031` | 19:50:20Z |
| Initiating controller killed | 19:50:21Z |
| Watchdog attempt 1/3 | 19:50:27–30Z; cleanup 0, verify 0, `late=0`, `elapsed=2s`, `elapsed_source=monotonic`, mono 336564→336566 |
| Exact rule absent, closed marker present | 19:50:31Z |
| Independent verifier `--owned` | rc 0 |
| Delayed install after closure | rc 4; no rule added |
| Before/after RPDB and table-41913 diffs | empty |
| Units/runtime after teardown | timer `LoadState=not-found`; runtime absent |

Recovery log SHA-256 `40f22782…`; cleanup log SHA-256 `e3f49458…`. The operator session was
established before and after the run and remained logged in; no manual intervention occurred.

### First run (retained, readiness-deviated)

Automatic recovery also succeeded: rule verified 19:37:38Z, controller killed 19:37:38Z, attempt 1/3
succeeded 19:37:47Z, exact rule absent 19:37:48Z, independent verifier 0, delayed install 4. The
independent operator session had ended at 19:33Z, before the mutation; the run is retained as
technically passing but is not counted as the qualifying run. Recovery log SHA-256 `9933c7b6…`;
cleanup log SHA-256 `87e76f06…`.

**No controller-driven cleanup performed the recovery in either run.** The exact rule was removed by
the device-local watchdog, and the initiating controller was terminated before recovery.

## 8. Independent production-state comparison

The staffed run's before/after `ip -6 rule show` and `ip -6 route show table 41913` files are
identical (empty diffs); the final state is 7 rules, 5 protected at `10410–10414`, 2 table-41913
routes, 0 owned rules, table `10001` empty, no selector, no SADR timer or runtime. The independent
verifier returned 0. The operator session was independently present before and after. The production
state therefore matches the pre-canary baseline; the only mutation was the authorized exact rule,
and it was removed.

## 9. Commits, artifact hashes and CI

See §1. The fresh unsigned R2 candidate is
`docs/r2-authorization-vii-post-canary-candidate.json`, SHA-256
`5ffd86cf085d748c5c58e82262b810df96454ac7e293d8b56895679ee6d564e7`, `status: candidate`,
`activated: false`.

## 10. Fresh unsigned R2 candidate

The candidate preserves the accepted envelope: synthetic source `fd42:901::a1/128`, provider table
`10001`, lookup priority `21030`, terminal priority `21031`, one exact synthetic unicast route and
one unreachable default with proto `194`, existing lab VXLAN. It proposes a **240 s** maximum
mutation window, a **210 s** device deadline and a **30 s** controller reserve, with the 12 s/8 s
bounded recovery and monotonic deadline. It binds to manifest `5d964209…` and the executable hashes
above. The topology was revalidated against the current router state (vxlan900/vxlan900c reachable;
table `10001` empty; priorities free; protected state intact). **It is not an authorization, is not
activated and must not be executed.**

## Scope freeze and release gates

No R2 or R3 execution, no SADR package installation, no production migration, no firewall exception,
no HWNAT or FOE change, no BGP withdrawal, no reboot, and no change to production VXLAN, FRRouting or
EVPN. Table `41913` and rules `10410–10414` are preserved. **G1d and G2 remain release-blocking.**
PR #1 remains draft and unmerged; no tag or release was published.
