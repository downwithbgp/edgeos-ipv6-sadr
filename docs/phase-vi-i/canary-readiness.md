# Phase VI-I — single-rule recovery canary: readiness and procedure (§7)

**Status: prepared, awaiting the maintainer's explicit readiness confirmation.** No routing
mutation has been performed. The technical preconditions are verified; the missing input is the
operator's confirmation that the independent session is staffed and that no edgeos-vxlan
qualification will overlap.

## 1. Frozen binding

| Item | Value |
|---|---|
| Commit | `29cc7e3fdcb0b3f9e9af9bc5da6354a12b9b1a84` |
| Execution manifest | `3751604fc94c7175750ad19363d75438b98916ea1f24cd629d32d84a7955063f` |
| `r2-recover.sh` | `7114fbe18cb26dc39811e8b3884710ad56b621247fbc0bd9452a126de4ba6da1` |
| `r2-cleanup.sh` | `1fe49ceee5028f5ea59e329fb6370c0a425dd0cd3de776709cd636c2ed5e3bf4` |
| `r2-install.sh` | `e01fe02a1c8395990e01f86ff80b596f2fdea270220974247acd25b8231fc5f8` |
| Independent verifier | `565fd0dfc652eaa40a4b46e5706185f851f1e0683189d2f01feee6c04bc6e31a` |
| Device | ER-e50 / `EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407` / `4.14.54-UBNT` / systemd 232 |
| Device fingerprint | `0896090dabbf415be33b51fe09e1edad5605e65febb95db9293bbe6b2d667440` |

## 2. Exact management and recovery commands

The exact IPv4 addresses are provided in the operator readiness confirmation and the short-lived
authorization record; they are deliberately not committed (repository address hygiene).

- **Controller (this agent):** `ssh ubnt@<router-controller-management-address>` (key-based, existing audit path).
- **Independent operator:** the existing `ubnt` session from `<operator-source>` to `<router-independent-management-address>`
  (pts/0). This is a different management address and SSH connection from the controller and
  survives termination of the controller. Reconnect with `ssh ubnt@<router-independent-management-address>`.
- **Privilege verification:**
  `sudo -n true && echo privilege_ok`; optionally
  `sudo -n /opt/vyatta/bin/vyatta-op-cmd-wrapper show ubnt offload >/dev/null && echo op_ok`.
- **Manual recovery (exact rule only):**
  `sudo -n ip -6 rule del from fd42:901::a1/128 unreachable pref 21031`
  Verify: `sudo -n ip -6 rule show | grep -c '^21031:'` must print `0`.
- Never flush a table, change another rule/route, or touch table `41913` / rules `10410–10414`.

## 3. Duration and manual-intervention threshold

- Maximum mutation window: **120 s**, including recovery and teardown.
- Watchdog: armed before the rule at `--on-active=10 --timer-property=AccuracySec=1s`; normal
  recovery is ~2–4 s. Total operator standby: **3–5 minutes** including setup and verification.
- **Manual intervention threshold: +30 s after the rule install.** If the exact rule is still
  present at +30 s, run the manual recovery command and record automatic recovery as **FAIL**.
  The automatic retry worst case is `3 × (12 + 8 + 2) = 66 s`, so +30 s leaves 90 s of the
  authorized window and does not wait for exhaustion.

## 4. Verified technical preconditions (2026-11-30, read-only)

| Precondition | Result |
|---|---|
| Identity / kernel | matches the frozen candidate / `4.14.54-UBNT` |
| RPDB | 7 rules; 5 protected at `10410–10414`; table `41913` = 2 routes |
| Owned priorities | 0 rules at `21030` / `21031` |
| Selector | `fd42:901::a1` in 0 rules and 0 routes |
| Provider table | `10001` empty |
| SADR units / runtime | none |
| Lab VXLAN | `vxlan900` / `vxlan900c` reachable, `fd42:900::1` and `fd42:900::2` |
| Resources | 122 MiB available; load 1.22; `/run` 123 MiB free |
| Exclusive lock | `/run/sadr-qualification.lock` free |
| Operator session | `<operator-source> → <router-independent-management-address>:22` established, idle |

## 5. Procedure

1. Record the baseline and the frozen hashes; confirm the operator session and the exclusive lock.
2. Generate a fresh short-lived authorization record bound to the manifest and target identity.
3. Deploy `r2-recover.sh`, `r2-cleanup.sh` and `r2-install.sh` into a root-owned 0700
   `/run/sadr-r2-<epoch>-<pid>`; verify their hashes on the device.
4. Read `BOUNDARY_UPTIME`; set `DEADLINE_UPTIME = BOUNDARY_UPTIME + 120` and
   `DEADLINE_EPOCH = now + 120`.
5. Arm `systemd-run --unit=sadr-canary-<tag> --on-active=10 --timer-property=AccuracySec=1s`
   invoking `r2-recover.sh` with `3 2 12 8 "$DEADLINE_UPTIME" "$BOUNDARY_UPTIME"`; verify
   `ActiveState=active` and `AccuracyUSec=1s`.
6. Install exactly `ip -6 rule add from fd42:901::a1/128 unreachable pref 21031`.
7. Independently verify presence (`pref 21031`, body `from fd42:901::a1 unreachable`) and the
   protected invariants.
8. Terminate only the initiating controller child; confirm it is gone. No controller cleanup runs.
9. Allow the device timer to recover; independently verify exact absence, timer inactive, and the
   `closed` marker.
10. Attempt a delayed install with the same arguments; expect exit 4 (closed) and no rule.
11. Collect `recovery-attempts.log`, `cleanup.log`, timer/journal state; remove the timer and the
    runtime directory; verify `LoadState=not-found` and the runtime absent.
12. Compare the production state with the baseline. If manual intervention occurred, record
    automatic recovery as **FAIL**.

## 6. Confirmation required

One explicit confirmation is required before the mutation:

- the independent session from `<operator-source>` to
  `<router-independent-management-address>` is the operator's and will be staffed for the canary;
- no edgeos-vxlan qualification (or other experimental work) will overlap;
- the exact 120 s single-rule mutation and the manual recovery command are accepted;
- the operator will not terminate unrelated processes or remove other projects' resources.

Without that confirmation the canary does not proceed.
