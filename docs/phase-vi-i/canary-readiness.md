# Phase VI-I — single-rule recovery canary: readiness and blocker (§7)

**Not executed.** The mandatory safety prerequisites cannot be established from this session, so the
authorized mutation was **not** performed. This document records what was verified, what is missing,
and the exact procedure that would run.

## Technical preconditions — verified read-only on the target

| Precondition | Result |
|---|---|
| Device identity | `EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407`, kernel `4.14.54-UBNT` (matches the frozen candidate) |
| Priority 21030/21031 availability | `0` rules at either priority |
| Selector availability | `fd42:901::a1` present in `0` rules and `0` routes |
| Provider table 10001 | `0` routes (empty) |
| Production baseline | 7 rules total, 5 protected at `10410–10414`, 2 routes in table `41913` |
| Device-local recovery infrastructure | reviewed `r2-recover.sh` proven on this target by the §6 rehearsal (timer invocation, session independence, bounded retry, cleanup) |
| Manual recovery procedure | `ip -6 rule del from fd42:901::a1/128 unreachable pref 21031` (exact rule only; not executed) |

## Mandatory prerequisites that are NOT established

1. **Operator availability to intervene.** No interactive operator session exists on the device
   (`who` returned no entries) and a human standby cannot be confirmed from this session. The
   instruction requires the operator to be available for manual recovery.
2. **Independent emergency management access / independent observation.** This session has a single
   management path from one host to the device. The canary requires an independent observer that
   remains available while the experiment's initiating controller is terminated, and an emergency
   management path that is not the experiment's own control channel. Neither exists here.

The instruction is explicit: *"Do not proceed if operator availability or any mandatory safety
prerequisite cannot be established."* Deliberately killing the only control channel while performing
the first-ever routing mutation recovery on production hardware would violate that, so the canary
stops at this gate.

## Procedure that would run once the prerequisites exist

1. Establish and record the production baseline (counts above, full `ip -6 rule show`).
2. Commit a fresh authorization record with `not_before`/`not_after`, the frozen manifest hash and
   the single-rule scope; deploy the frozen recovery assets (`r2-recover.sh`, `r2-cleanup.sh`,
   `r2-install.sh`) into `/run/sadr-r2-<epoch>-<pid>` and verify their hashes on the device.
3. Arm the device timer with the reviewed invocation, at **+10 s** from the mutation
   (`--on-active=10 --timer-property=AccuracySec=1s`), and verify `ActiveState`/`AccuracyUSec`.
4. Install exactly `ip -6 rule add from fd42:901::a1/128 unreachable pref 21031`.
5. Verify independently that the exact rule exists (exact body, priority, no other change).
6. Terminate only the experiment's initiating controller process (not the management path), so no
   controller-driven cleanup can run.
7. Let the device-local mechanism execute; the W3-class retry wrapper allows 3 attempts at 2 s.
8. Verify independently that the rule is absent and that the protected state is unchanged.
9. Verify the closed mutation window rejects a delayed install (no additional mutation).
10. Collect the durable device-local evidence (`recovery-attempts.log`, `cleanup.log`).
11. Remove the temporary units and runtime directory, then audit the production state.

If automatic recovery fails, the exact manual recovery command above is executed and the automatic
failure is reported; manual recovery never converts an automatic failure into a PASS.

## Window

Maximum mutation window 120 s; watchdog activation at +10 s leaves ~44 s beyond the measured
worst-case bounded recovery (3 × (12 s + 8 s + 2 s) = 66 s) for manual intervention. See
`recovery-timing.md`.
