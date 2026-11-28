# Phase VI-E — refined request C (HWNAT maintenance window)

**Status:** request only, **NOT AUTHORIZED, NOT EXECUTED.** Nothing in this document was performed.
No acceleration state, configuration, procfs flag, hardware register or FOE entry was modified, and
no `/proc/mt7621/hw_nat` write was attempted. This supersedes `docs/phase-vi-d/request-c.md` and
`docs/phase-vi-c/maintenance-window-request-c.md`.

Vendor-source analysis is from the exact tree at `/home/vadim/kernel_e50`
(`CONFIG_RA_HW_NAT=y`, `CONFIG_DTB_UBNT_ER=y`, `CONFIG_RALINK_MT7621=y`, `CONFIG_HNAT_V2=y`,
`CONFIG_RA_HW_NAT_TBL_16K=y`, `CONFIG_RA_HW_NAT_BINDING_THRESHOLD=30`,
`CONFIG_RA_HW_NAT_UNB_MNP=1000`, `CONFIG_RAETH_GMAC2` unset).

## 1. Newly answered by source

These were listed as open in the VI-C and VI-D requests.

### 1.1 The procfs flag, hook detachment and effective forwarding

`/proc/mt7621/hw_nat` is **not** an independent hardware register. It is a *derived view* of whether
the driver's receive and transmit hooks are installed:

```c
/* ra_nat.c:3993 */
static int hwnat_proc_show(struct seq_file *seq, void *v)
{ seq_puts(seq, (ra_sw_nat_hook_rx && ra_sw_nat_hook_tx) ? "1\n" : "0\n"); }
```

A write of any value other than `'1'` performs, in order and under `mdio_nest_lock`
(`ra_nat.c:3973-3982`):

1. `SetGdmaFwd(0)` — every frame class (unicast, broadcast, multicast, other) on
   `FE_GDMA1_FWD_CFG` is redirected to the **CPU** instead of the PPE (`ra_nat.c:3738-3800`);
2. `ra_sw_nat_hook_rx = NULL; ra_sw_nat_hook_tx = NULL` — hooks detached;
3. `memset(PpeFoeBase, 0, FOE_4TB_SIZ * sizeof(struct FoeEntry))` — the whole 16K-entry FOE table
   (DMA-coherent, `dma_alloc_coherent`, `ra_nat.c:191-223`) is zeroed.

A write of `'1'` re-attaches `PpeTxHandler`/`PpeRxHandler` and calls `SetGdmaFwd(1)`.

So the flag, the hook state and the fast-path forwarding configuration are **three views of one
action**, and a read of `0` does imply hooks detached. Two caveats matter:

- the disable path does **not** call `PpeEngStop()` (that runs only at module exit,
  `ra_nat.c:4165`), so the PPE global FOE enable is not cleared — the forwarding change is carried by
  `SetGdmaFwd(0)` plus the table erase, not by stopping the engine;
- the write holds `mdio_nest_lock` while the transmit hook runs under a **different** mutex,
  `hwnat_mutex` (`mtk_eth_soc.c:982`), and the hook pointer is tested *outside* that lock
  (`mtk_eth_soc.c:976`) and re-read at the call site. There is no `synchronize_rcu` /
  `synchronize_net` / `rcu_assign_pointer` on these pointers anywhere in the tree. The handover is
  therefore racy, not atomic.

### 1.2 Whether already-bound flows can bypass the stack after a disable

Source answer: **the machinery that would allow it is removed.** A bound flow needs a live FOE entry
and frames steered to the PPE. Disable zeroes every entry and steers every frame class to the CPU.
`PpeFoeBase` is the engine's own table base (`RegWrite(PPE_FOE_BASE, PpePhyFoeBase)`,
`ra_nat.c:217`), so the erase is the engine's table, not a shadow copy.

Source answer: **the handover is not clean.** Because of the lock mismatch and the absence of an RCU
barrier, frames already in flight during the write may still be handled by the hook, and the `memset`
races with concurrent engine lookups. Some interruption is expected; how much, and whether forwarding
recovers in milliseconds or seconds, is **only observable on the target** and is exactly what the
window must measure.

This is the §8 warning made concrete: retaining the software RPDB protections does **not** guarantee
correct forwarding while HWNAT is active, because a bound flow is rewritten and forwarded inside the
PPE without consulting the RPDB.

### 1.3 Boot ordering

The E50 build initialises the built-in module with `SetGdmaFwd(0)` and both hooks `NULL`
(`ra_nat.c:4068-4073`, vendor comment: "hwnat module is built-in, so please enable hook via proc
setting"), and zeroes the FOE table at allocation (`ra_nat.c:223`). Acceleration is therefore **off
after driver init**, and a userspace write of `'1'` is what turns it on.

The boot risk is consequently the inverse of the usual one: boot guards install while acceleration is
off, and a later userspace enable switches the fast path on underneath them. `BootGuard.pm` does not
consult acceleration at all, so it cannot react. Which userspace component performs the enable write,
and when relative to the boot guard, is **not determined by the kernel tree** — it needs the boot
trace already tracked as G2.

### 1.4 The vendor FOE interface remains unreachable

`/dev/hwnat0` is dead code: `class_create`/`class_device_create` sit under
`#if 0  //we cannot use GPL-only symbol` (`ra_nat.c:4094-4097`). There is no module parameter for
enablement. Agrees with the VI-C runtime observation.

## 2. Supported disable and restore commands

**Disable:** EdgeOS configuration mode, `set system offload hwnat disable` then `commit`.
**Restore:** `set system offload hwnat enable` then `commit`.

These are the only supported operator paths. The `/proc/mt7621/hw_nat` write is the kernel's
interface, not a supported operator interface, and this request does **not** authorise using it.

### 2.1 Commit, service restart or reboot?

**Not established, and this is the single most important unknown.** The kernel side needs no restart:
the write takes effect immediately in `hwnat_proc_write`. Whether the EdgeOS config engine performs
that write on `commit`, or only at boot, is userspace behaviour absent from this tree.

The consequence is concrete and must be planned for: because the module on E50 starts with hooks
**detached**, a `commit` that does not write the proc file would leave acceleration still off with a
configuration that says `disable` — harmless but inconclusive — and a later `enable` commit could
equally fail to take effect until reboot. **The window must therefore treat "did the change actually
take effect" as a measured question, not an assumption**, and must be authorised to reboot if, and
only if, reverting to the prior configuration is confirmed first.

## 3. Divergence between configuration and runtime state

The product already classifies these conservatively (`Acceleration.pm`, reviewed in
`docs/phase-vi-e/compatibility-review.md`):

| Configured | Effective | Product state | Behaviour |
|---|---|---|---|
| disabled | disabled | `compatible` | supported |
| disabled | enabled | `incompatible` | first activation refused; existing policies CRITICAL, health exit 10 |
| enabled | disabled | `inconsistent` | refused until resolved |
| unreadable | enabled | `incompatible` | refused |

Recovery for a divergent state is: resolve the configuration to match the intended effective state,
commit, confirm the proc flag, then reconcile. The product never writes the flag and never disables
acceleration.

## 4. Proposed window, duration and outage budget

Proposed for maintainer approval; all values are proposals.

| Parameter | Proposal | Rationale |
|---|---|---|
| Total window | 45 minutes | inventory + two transitions + restore + reporting, with slack |
| Forwarding outage budget, disable | ≤ 60 s | source shows a register write + hook detach + 16K-entry memset; a config-engine service restart could dominate |
| Forwarding outage budget, restore | ≤ 60 s | same transition in reverse |
| Abort-and-restore deadline | 10 minutes into the window | leaves >30 min to restore and verify |
| Hard stop | 30 minutes into the window | restore begins regardless of stage |
| Reboot | **not authorised** in the first grant | a reboot is the fallback only after the prior configuration is confirmed restorable; a second grant would name it |

Staged sequence (each stage records evidence; any stop condition ends the run and begins restore):

| Stage | Action | Evidence | Stop condition |
|---|---|---|---|
| 0 | Read-only inventory: `show configuration commands \| grep offload`, `/proc/mt7621/hw_nat`, module state, counters, `ip -6 rule/route`, BGP summary, CPU baseline | sanitised inventory | any protected-state difference |
| 1 | Snapshot config/routes/rules; confirm operator presence and an independent recovery path; arm the abort deadline | snapshot hashes, authorization record | no independent recovery |
| 2 | Baseline **with acceleration as found**: correct forwarding and the full performance set (§5) | captures, counters, throughput/loss/pps/latency/CPU, timeline | wrong-provider packet or unexplained loss |
| 3 | `set system offload hwnat disable; commit`. Record interruption start/end, the proc flag, config text, forwarding recovery | timeline, proc/config, captures, liveness probes | forwarding not recovered in 60 s, or protected state changed |
| 4 | Repeat the identical correctness and performance set | same instruments, same parameters | any invariant violation |
| 5 | `set system offload hwnat enable; commit`. Verify proc/config, forwarding and performance against stage 2 | before/after comparison | restore failure → independent recovery |
| 6 | Report; sanitised evidence only; no package installation, migration, firewall change or release claim | report | — |

## 5. Performance methodology

Requirement from §9: TCP throughput, UDP loss, packet rate, latency under load and CPU utilisation,
with native routed forwarding **separated** from VXLAN forwarding, and Internet speed tests not used
as the sole comparison.

Instruments: `iperf3` on the controller (present) against a dedicated target-side receiver, plus the
existing capture/listener harness. All runs paired: identical parameters in stage 2 and stage 4, and
again after restore, so every number is a difference between acceleration states rather than an
absolute claim.

Per path (native routed, then VXLAN), with acceleration on and off:

| Metric | Method |
|---|---|
| TCP throughput | `iperf3 -t 30`, 1 stream and 8 streams; report bits/s and retransmits |
| UDP loss and packet rate | `iperf3 -u -b <rate>` swept upward until loss appears; report pps, loss %, and the rate at first loss |
| Latency under load | ICMPv6 or `iperf3 --get-server-output` RTT while the UDP sweep runs at ~90 % of the loss-free rate |
| CPU utilisation | `/proc/stat` sampled before/during/after on the target; report user/sys/softirq and the forwarding-core share |
| Interruption | timestamped liveness probes across the transition; report the exact gap |

Native routed and VXLAN are reported separately and never averaged: the VXLAN path adds
encapsulation and its offload behaviour is **UNKNOWN** on this firmware (no FOE visibility), so a
combined number would be uninterpretable. No claim of hardware-accelerated forwarding is made for
either path.

## 6. Independent recovery prerequisites

1. A second, independent management path that does not share the dataplane under test (console,
   separate management interface, or physical access), confirmed working **before** stage 3.
2. The exact prior `system offload` stanza recorded verbatim, plus a human able to paste it back and
   commit.
3. Confirmation that a reboot would return the device to a forwarding state *without* this window's
   changes, established read-only before the window.
4. The abort deadline armed on a machine that does not depend on the device under test.

## 7. Authorization required

A separate maintenance-window grant naming: the device, the exact commands, the 45-minute window and
the 60 s per-transition outage budget, the abort/restore deadlines, the evidence set, the operator,
the independent recovery path, and whether a reboot may be used. It must forbid firewall changes,
interface/VXLAN/BGP changes, package installation, migration, R2 execution, R3 execution and any
direct `/proc/mt7621/hw_nat` write, register write or FOE manipulation.
