# Phase VI-F — standalone R2 baseline

**Status:** PASS. Standalone baseline for the renewed R2 experiment, executed on the production
ER-X with no device mutation. No device runtime was deployed, no timer was armed, no RPDB rule,
route, address, interface or routing protocol was changed, and `mutation_boundary_crossed` is
`false`.

Run: 2026-11-28T22:20:47Z – 2026-11-28T22:21:16Z (29 s). Raw artifacts are retained outside the
repository (see §6).

## 1. Execution context

| Item | Value |
|---|---|
| Target | EdgeOS 3.0.1 build 5862409 (`EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407`) |
| Kernel | `4.14.54-UBNT` |
| Identity fingerprint | `0896090dabbf415be33b51fe09e1edad5605e65febb95db9293bbe6b2d667440` |
| Management | `ubnt@<withheld>` with the previously used ED25519 identity; parameters withheld |
| Controller peer | `vxlan900c`, VNI 900, destination port 4789, `fd42:900::2/64` |
| Lab gateway | `fd42:900::1` on the target's `vxlan900` |
| Adapter | `qualification/adapters/r2-canary.sh`, mode `--baseline` |
| Adapter SHA-256 | `95451fb1f1bac805754f07117b1a2c59cf3f4f71bcb13c6e60905d7cc2709fcf` |

Derived tuple (from the lab `/64`, as in R1):

| Object | Value |
|---|---|
| Synthetic source | `fd42:901::a1/128` |
| Destination | `fd42:900::a2/128` |
| Control source | `fd42:900::a3/128` |
| Provider next hop | `fd42:900::a4/128` |
| Target egress interface | `vxlan900` |

The endpoint MAC addresses are local to the run and are recorded in the raw artifact, not here.

## 2. Reconstructed topology

The temporary controller-side `vxlan900c` was restored as the only new infrastructure. The
target's existing lab VXLAN `vxlan900` was only read:

- `vxlan900` is up with `fd42:900::1/64`; the target's route for the destination egresses
  `vxlan900`, and the ingress-aware lookup keeps both flows on-link on that interface.
- The target's `vxlan900` shows implausible VNI/port fields in the vendor `ip -d link` display.
  The tunnel is nevertheless operationally confirmed: bidirectional neighbour discovery and the
  forwarded UDP flows below succeed through it. The display is treated as a reporting anomaly; the
  interface was not touched.
- The pre-existing controller-side `vxlan903` (`2001:db8:903::/64`) was not touched.
- The historical allocations remain available: the selector does not appear in the target's
  addresses, rules or routes; table `10001` is empty; no `proto 194` route exists; priorities
  `21030`/`21031` are unoccupied. Rules `10410–10414` are present (5) and table `41913` retains its
  2 routes.

## 3. Dataplane baseline and the stale-neighbour correction

The first baseline attempt (22:16Z) failed with 0/10 matching and 0/5 control delivered. E1
transmitted both flows to the router MAC, but E2 and E3 captured nothing. Read-only diagnosis:
the target's neighbour cache still mapped the destination to the **previous** run's E2 MAC, which
no longer existed. The first phase therefore spent its whole window in NUD probing a dead MAC.
The target's entry for the control source had been refreshed by E1's gateway NS, which confirmed
the learning mechanism.

Correction (harness, controller-side, no target mutation): after the read-only preflight, E2 and
E3 each send one ICMPv6 neighbour solicitation sourced from their own global address to
`fd42:900::1`, and the adapter verifies read-only that the target's neighbour entry now names the
run's MAC for both the destination and the provider next hop. This changes only the target's
ephemeral neighbour cache, before the mutation boundary.

Passing run:

| Stage | Result | Started → finished (UTC) |
|---|---|---|
| `privilege` | pass | 22:20:47 → 22:20:47 |
| `stage0` controller preparation | pass | 22:20:47 → 22:20:50 |
| `stage1` read-only target preflight | pass | 22:20:50 → 22:21:13 |
| `stage_a` main-path baseline | pass | 22:21:13 → 22:21:16 |
| `exit_cleanup` | pass (device not attempted; local pass) | 22:21:16 → 22:21:16 |

Observed dataplane:

- E1 ingress: 15 UDP datagrams (10 matching, 5 control) plus the gateway NS, each frame addressed
  to the target's `vxlan900` MAC with hop limit 64.
- E2 destination: 15 frames from the target's `vxlan900` MAC; `listener.log` records exactly
  `10 × fd42:901::a1` and `5 × fd42:900::a3`.
- E3 provider: 0 frames. This is correct for the unmodified main-table path and confirms the two
  endpoints are distinguishable.
- Error counters on the target's `vxlan900` were 0 for RX and 0 dropped for the run; the TX carrier
  counter is historical (8) and unchanged by this run.

## 4. Measured timing and the deadline relationship

Measured on the target on 2026-11-28:

- Ten samples of `ssh ... true`: 1129–1357 ms, median 1175 ms.
- A batched three-command read: 1160–1191 ms.

Nearly all of the cost is connection setup, so the budget is charged per SSH **round trip**, not
per command. `stage1` took 23 s for roughly 19 read round trips, corroborating the measured
1.2 s cost.

The corrected model and its relationship to the two limits:

```
MAXDUR                    120 s   approved production mutation window
DEADLINE = MAXDUR - 30     90 s   device timer (--on-active); the enforced experiment window
RECOVERY_MARGIN            15 s   must fit INSIDE DEADLINE
```

The 30 s difference is the post-timer controller reserve; it is not a second recovery margin and
must not be counted twice.

```
deploy 11 s + 5 x 3.5 s probes + 25 x 1.4 s round trips + teardown 8 s + local 2 s = 73.5 s
73.5 s + 15 s margin = 88.5 s  <=  90 s DEADLINE  <=  120 s MAXDUR
```

The earlier 82 s model (2 s per command, 1 s per read) plus 15 s = 97 s fits the 120 s window but
**does not** fit the 90 s device-enforced deadline; comparing it with `MAXDUR` concealed that. The
82 s figure is superseded by the measured 73.5 s model, which the adapter now enforces before any
mutation.

## 5. State after the run

- No controller namespaces or macvlans remain; capture and listener processes are stopped.
- The target has no rules `21030`/`21031`, table `10001` is empty, and rules `10410–10414` and
  table `41913` are unchanged.
- No device timer, runtime directory or deployed helper exists.

## 6. Evidence

Raw evidence is outside the public repository: session scratch directory `vif-baseline3/` with
`adapter-result.json`, `stages.jsonl`, `adapter.log`, `listener.log`, `e1.pcap`, `e2.pcap`,
`e3.pcap`, `ssh.stderr.log` and `controller.err`. Management and underlay addresses are withheld;
the experiment uses only the approved documentation/ULA tuples above.
