# Phase VI-E — compatibility review (failure scenarios)

**Scope:** read-only code review against the exact vendor kernel tree at `/home/vadim/kernel_e50`
(`CONFIG_RA_HW_NAT=y`, `CONFIG_DTB_UBNT_ER=y`, `CONFIG_RALINK_MT7621=y`, `CONFIG_RAETH_GMAC2` unset).
No device contact, no acceleration change, no procfs write, no FOE or register access.

This closes the five scenarios §8 asked to investigate, and supplies the source-backed facts
request C was missing.

## 1. Source facts (new, from the vendor tree)

| Fact | Evidence |
|---|---|
| The proc flag is a *derived view of hook state*, not an independent register | `hwnat_proc_show` prints `1` iff both `ra_sw_nat_hook_rx` and `ra_sw_nat_hook_tx` are non-NULL (`ra_nat.c:3993-3996`) |
| Writing any value other than `'1'` performs three actions in order | `SetGdmaFwd(0)` → both hooks `NULL` → `memset(PpeFoeBase, 0, FOE_4TB_SIZ * sizeof(struct FoeEntry))` (`ra_nat.c:3973-3982`) |
| Writing `'1'` attaches both hooks and routes GDMA to the PPE | `ra_nat.c:3983-3986` |
| The disable path does **not** stop the PPE engine | `PpeEngStop()` appears only at module exit (`ra_nat.c:4165`); the proc write never calls it, so `PpeSetFoeGloCfgEbl(0)`/`PpeSetFoeEbl(0)` are not applied |
| On this firmware the built-in module starts **disabled** | E50 branch at init: `SetGdmaFwd(0)`, hooks `NULL`, with the vendor comment "hwnat module is built-in, so please enable hook via proc setting" (`ra_nat.c:4068-4073`) |
| `SetGdmaFwd(0)` sends every frame class to the CPU | unicast/broadcast/multicast/other → `GDM1_*FRC_P_CPU` for `FE_GDMA1_FWD_CFG` (and `FE_GDMA2_FWD_CFG` when built) (`ra_nat.c:3738-3800`) |
| The FOE table is DMA-coherent memory, size from Kconfig | `FoeAllocTbl(FOE_4TB_SIZ)`, `dma_alloc_coherent` (`ra_nat.c:191-223`, `2823`); `FOE_4TB_SIZ` = 1K/2K/4K/8K/16K (`foe_fdb.h:33-41`) |
| There is **no** FIB/RPDB notifier anywhere in the driver | no `register_*_notifier` in `net/nat/hw_nat/*.c` (confirms the VI-C finding from source) |
| `/dev/hwnat0` is dead code | `class_create`/`class_device_create` sit under `#if 0  //we cannot use GPL-only symbol` (`ra_nat.c:4094-4097`) |
| No module parameter controls enablement | no `module_param` in `ra_nat.c` |
| Ageing is on by default for unbind state and (HNAT_V2) non-TCP/UDP | `DFL_FOE_UNB_AGE=1`, `DFL_FOE_NTU_AGE=1` (`frame_engine.h:696-698`) via `PpeSetAgeOut()` (`ra_nat.c:2879-2891`) |

### 1.1 The proc write is not atomic with the datapath

The disable path holds `mdio_nest_lock` (`ra_nat.c:3972`), but the transmit hook is invoked under a
*different* mutex, `hwnat_mutex` (`mtk_eth_soc.c:982`), and the hook pointer is tested **outside**
that lock:

```c
if (ra_sw_nat_hook_tx != NULL) {            /* mtk_eth_soc.c:976 — unsynchronised read */
    mutex_lock(&hwnat_mutex);
    if (ra_sw_nat_hook_tx(skb, 1) == 1) {   /* re-read at call site */
```

Consequences worth stating plainly, because they bound what any disable window can claim:

- the two locks do not exclude each other, so a hook detach can interleave with an in-flight
  transmit;
- there is no `synchronize_rcu`/`synchronize_net` and no `rcu_assign_pointer` on the hook pointers;
- the re-read at the call site means a detach landing between the two loads would call a NULL
  function pointer — a kernel oops risk, not merely a lost fast path;
- the `memset` of the FOE table races with the engine's own lookups, and the engine is not stopped.

This is **why** request C must *measure* interruption and recovery rather than assume a clean
handover, and why the window must include a forwarding-liveness check immediately after the change.

## 2. The five failure scenarios

### 2.1 Acceleration detection changes between validation and policy installation

**Gap — confirmed.** `Reconcile.pm` reads acceleration once per attempt, at line 529, and never
re-reads it before mutating:

```
529  my $acc = $self->acceleration_state();   # validation
...
566  my $self->apply_ops(\@pre);              # mutation, no re-check
```

The re-read immediately before mutation covers the *desired configuration generation* (lines
551-557), not acceleration. A HWNAT enable landing between line 529 and line 566 therefore installs
policies with acceleration active.

Mitigation already present: `_health_after_apply` re-detects and records the state, so the run
*would not falsely claim* a qualified result. It does not prevent the mutation.

### 2.2 Effective acceleration state changes during reconciliation

**Partially covered.** Post-apply health re-detects (`Reconcile.pm:500-509` →
`Health.pm:279-289`). But reconcile only fails on `failed`, not on `unqualified`:

```
582  die "post-apply health failed: ..." if ($health->{state} // '') eq 'failed';
```

So a transition to enabled during reconciliation yields `state: unqualified` written to
`status.json` and a successful reconcile exit. The operator is notified; the run is not aborted and
nothing is rolled back. That is the documented G1d boundary, now confirmed at the code level.

### 2.3 A failed acceleration-state read

**Covered, with one asymmetry.** `effective_state` returns `unknown` when the proc read fails →
`detect` yields `indeterminate` → first activation refused, existing policies logged CRITICAL. Good.

`configured_state` failing yields `unknown`; combined with `effective = disabled` the classification
is `compatible`. That is defensible — the effective state is the runtime truth — but it means an
unreadable `/config/config.boot` does not by itself block activation.

The sharper asymmetry: `driver_state` uses `-e`, and an **absent** proc path classifies as
`compatible` ("no acceleration driver"). If the firmware ever moved the interface, or the path were
shadowed, this would report compatible while acceleration could be active. On this target the path
is registered unconditionally at init (`ra_nat.c:4119-4120`), so the risk is not live here; it is
recorded as a portability limit.

### 2.4 HWNAT activation while policies already exist

**Detected, not enforced.** The next reconcile or monitor cycle re-detects and logs
`CRITICAL: ... SADR invariants are not enforceable for already-bound flows`
(`Reconcile.pm:537-539`), health reports `unqualified` (exit 10), and no rule, guard or table is
touched. `Monitor.pm` never calls the detector directly — it inherits detection through
`reconcile('active')` (lines 78, 154, 166), so the detection latency is the next netlink-triggered
reconcile or the periodic resync (`resync` default 300 s).

This is exactly the maintainer's warning: retaining the software RPDB protections does **not**
guarantee correct forwarding once HWNAT is active, because an already-bound FOE entry rewrites and
forwards the frame inside the PPE without consulting the RPDB at all. The product reports the
condition; it cannot undo it.

### 2.5 Boot ordering between acceleration initialization and SADR protection

**Ordering is now established from source, and it favours SADR.** On this firmware the built-in
module initialises with `SetGdmaFwd(0)` and both hooks `NULL` (`ra_nat.c:4068-4073`). Hardware
acceleration is therefore **off after the driver initialises**, and something in userspace must
write `'1'` to `/proc/mt7621/hw_nat` to turn it on. The FOE table is zeroed at allocation
(`ra_nat.c:223`).

So the boot-time risk is not "HNAT already forwarding before guards exist"; it is the inverse:
**boot guards install while acceleration is off, and a later userspace enable switches the fast path
on underneath them.** That transition is scenario 2.4, and `BootGuard.pm` never consults acceleration
(0 references), so the boot guard cannot react to it.

Limit of the evidence: which userspace component performs the enable write, and when relative to the
boot guard, is *not* determined by the kernel tree. That requires the target boot trace already
tracked as G2, and remains BLOCKED.

## 3. What this means for the supported-mode boundary

The detection, refusal and critical-status behaviour all hold up under review. What does not hold up
is any claim that the boundary is *enforceable*:

- the validation→installation window (2.1) is not closed;
- a mid-reconciliation transition (2.2) does not fail the run;
- an already-bound flow (2.4) bypasses the RPDB entirely;
- the boot guard (2.5) has no acceleration input.

No intrusive vendor hook or global commit interception is proposed, per §8. G1d therefore stays
release-blocking until the maintainer either accepts these operational limits explicitly or
authorises a mechanism that closes them.
