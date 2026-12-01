# Phase VII-B — R3 target readiness (read-only)

**Status:** read-only readiness checks PASS on the production ER-X; **no target RPDB mutation** has
been performed. The first privileged router-side deployment remains gated on explicit execution
confirmation and on the disclosed frozen-binding matrix-harness gap (section 5).

## 1. Operator readiness

* Fresh operator attestation for the read-only baseline and timing preflight, 2026-12-01.
* The independent IPv4 emergency management session was visible to the target (one reference) and
  the qualification lock was free; the readiness run acquired and released it.
* Exclusive hardware qualification access for the one conditionally authorized R3 session.

## 2. Production baseline

| Item | Observation |
|---|---|
| Firmware / kernel | EdgeOS 3.0.1 build 5862409 / `4.14.54-UBNT` |
| RPDB rules | 5 protected at `10410–10414`; 0 at `21029`, `21030`, `21031`; selector absent |
| Tables | `10000` empty; `10001` empty; `41913` = 2 routes; no `proto 194` route |
| Watchdog | `sadr-r3-cleanup.timer` not loaded/active; no `/run/sadr-r3-*` |
| Target egress | `vxlan900` present; I and E route via `vxlan900` |
| Resources | 125 MB available memory at the check |
| Recovery mechanism | `systemd-run` present; systemd 232 |
| Protected state | `main`, table `41913`, rules `10410–10414` unchanged by the read-only checks |

## 3. Timing preflight

* Ten SSH round-trip samples: average **1.16 s**, maximum **1.26 s**.
* R3 model at the measured average: **95 s**; plus the 15 s normal margin = **110 s ≤ 120 s**
  mutation cutoff.
* Conservative model at the design's 1.40 s assumption: **104 s**; plus 15 s = **119 s ≤ 120 s**.
* Watchdog schedule: admission cutoff **120 s**, watchdog activation **130 s**, verified-absence
  deadline **220 s**, final boundary **240 s**; recovery budget 85 s; teardown reserve 20 s.
* The target run must re-measure if the transport changes before the boundary; the 240 s window is
  not extended.

## 4. Adapter preflight and standalone baseline

* `r3-canary.sh --preflight`: **PASS** (read-only identity, table/priority availability, synthetic
  containment and neighbour exchange).
* `r3-canary.sh --baseline`: **PASS** (controller-side endpoints and A1 probes; target RPDB
  unchanged; no owned state or runtime directory left).

## 5. Frozen-binding off-device evidence

* A–G on the frozen review-gate binding: **PASS**. Result JSON SHA-256
  `6d6f770c0f7b4094b7e0e9b3c1041cd2349b3e555db465d1f093e16f76faf993`; experiment, orchestration,
  device cleanup, local cleanup and recovery all pass; D2 discrimination pass; deadline breach 0.
* Matrix on the frozen binding: **33/36**. The three failures (`independent_verifier_failure`,
  `capture_read_failure`, `deadline_breach_verdict`) fail at stage-0 controller preparation with
  `cannot pin the source endpoint MAC` after the controller-kill scenario; each of the three passes
  in isolation. The historical 36/36 matrix on the pre-review binding remains.
* The gap is a test-harness namespace-cleanup interaction with the deterministic endpoint MACs: the
  SIGKILL scenario leaves endpoint namespaces that the matrix's forwarding shim does not remove, so
  the next run's fixed MAC cannot be pinned. It is not a product recovery failure: the A–G stage G
  recovery and independent verification pass, and the three scenarios pass when run alone.
* The full frozen-binding matrix is therefore **not clean**. The first mutation remains gated on
  the maintainer either accepting this evidence posture (historical 36/36 plus the frozen-binding
  A–G and isolated scenario passes) or requiring a harness fix and full matrix re-run.

## 6. Manual recovery and watchdog

* Exact manual procedure: `docs/phase-vii-b/design.md` section 9 — both tables, all three rules,
  exact type/metric/protocol tuples, terminal rule last, independent absence verification before
  disarm.
* The device-local watchdog and the three bounded recovery attempts are present and will be
  exercised by the target session; they were not armed during the read-only readiness gate.

## 7. Remaining gate

Explicit execution confirmation before the first privileged router-side deployment. No production
mutation, package installation, migration, firewall/HWNAT/FOE/BGP/VXLAN change or reboot has been
performed.
