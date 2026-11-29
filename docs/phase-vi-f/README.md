# Phase VI-F — operational blockers removed; R2 execution attempt

**Status:** management access, the lab topology and the standalone baseline were restored. The
renewed R2 authorization was issued and **consumed** by one execution attempt on 2026-11-28. Stage A
passed and the mutation boundary was crossed, but **deployment failed on a harness defect**; stages
B-F did not execute. The harness was corrected off-device, cleanup and production invariants were
verified, and **no retry was made**. R2 is **not qualified**, R3 is **not ready**, and any further
R2 attempt requires a fresh authorization bound to the corrected manifest.

Acceleration remains **UNKNOWN**; G1d remains release-blocking. PR #1 remains draft and unmerged; no
tag or release was published.

## 1. Management access restored

The previously successful context was recovered rather than replaced: `ubnt@<withheld>` with the
existing ED25519 identity, `BatchMode=yes`, `StrictHostKeyChecking=yes` and an explicit known-hosts
file. No new credentials were created, no private key was copied into the repository, no SSH server
setting was changed, host-key verification was not disabled, and no persistent authentication change
was made. The router's framed identity response matched the VI-D record:
`EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407`, kernel `4.14.54-UBNT`, fingerprint
`0896090dabbf415be33b51fe09e1edad5605e65febb95db9293bbe6b2d667440`. Management and underlay
addresses are withheld from the repository.

## 2. Lab topology reconstructed

Only the temporary controller-side peer was recreated: `vxlan900c`, VNI 900, destination port 4789,
`fd42:900::2/64`, with the target's `vxlan900` at `fd42:900::1/64`. The target's existing
`vxlan900` and `vxlan41913` were read only; the controller-side `vxlan903` was not touched. The
target's `vxlan900` reports implausible VNI/port fields in the vendor `ip -d link` display, but
bidirectional neighbour discovery and the forwarded baseline traffic prove the tunnel operates; the
display is treated as a reporting anomaly and the interface was not modified.

The target-side containers of the experiment remained inside the approved envelope: rules
`10410–10414` = 5 and table `41913` = 2 routes were preserved; priorities `21030`/`21031`, table
`10001` and the selector were free before the attempt.

## 3. Standalone baseline

The standalone baseline passed on 2026-11-28 (22:20:47Z–22:21:16Z): 10/10 matching and 5/5 control
delivered through the unmodified main table, E1 ingress to the router MAC, E2 receiving from the
router MAC, E3 zero. No device runtime, timer, rule, route or interface change was made.

The first attempt failed 0/10 because the target's neighbour cache still mapped the destination to
the previous run's E2 MAC; the adapter now refreshes both endpoint entries with an NS sourced from
each endpoint's own global address and verifies the target's cache read-only before stage A. See
[`baseline.md`](baseline.md). Commits: `6a1e959` (path/timing correction and manifest) and
`1c2f2c6` (baseline record). `make test` was green at both.

## 4. Measured timing and deadline

Measured on the target: ten `ssh ... true` samples were 1129–1357 ms (median 1175 ms); a batched
three-command read cost the same 1160–1191 ms. The cost is connection setup, so the model is charged
per SSH **round trip**. The corrected post-boundary model is:

```
deploy 11 s + 5 x 3.5 s probes + 25 x 1.4 s round trips + teardown 8 s + local 2 s = 73.5 s
73.5 s + 15 s recovery margin = 88.5 s (89 s)  <=  90 s DEADLINE  <=  120 s MAXDUR
```

`DEADLINE = MAXDUR - 30 s = 90 s` is the device timer (`systemd-run --on-active`); the 30 s
difference is the post-timer controller reserve, not a second margin. The earlier 82 s model plus
15 s = 97 s fits the 120 s window but **not** the 90 s device-enforced deadline; comparing it only
with `MAXDUR` concealed that. The 82 s model is superseded.

The actual attempt validated the authorization with roughly 555 s remaining, spent 28 s in
pre-boundary stages (22:37:11–22:37:39), used 14 s from the boundary to the completed teardown
(22:37:39–22:37:53), and finished at 22:37:54. The mutation window was respected, but stages B-F
never ran.

## 5. Authorization

`docs/r2-authorization-vif.json` was issued with the deterministic policy:

| Field | Value |
|---|---|
| `not_before` | 2026-11-28T22:36:26Z |
| `not_after` | 2026-11-28T22:46:26Z (not_before + 600 s) |
| `max_duration_seconds` | 120 |
| test id | `R2-provider-table` |
| device | `Ubiquiti EdgeRouter`, fingerprint `0896…7440` |
| executed adapter | `95451fb1f1bac805754f07117b1a2c59cf3f4f71bcb13c6e60905d7cc2709fcf` |
| executed manifest | `315f27a17d1662af65b23e83d8aa6e94ac1ca6fe05194cc9d5986346a21908e0` |
| consumed | 2026-11-28T22:37:39Z at the production mutation boundary |

The record is bound to the Phase VI-F maintainer instruction (§3/§4), the approved resource
manifest, the target identity and the frozen executable manifest. It was retired after consumption;
`authorization.py` rejects the retired record. Commit `267a64e`.

## 6. R2 execution attempt

| Stage | Result | Started → finished (UTC) |
|---|---|---|
| `privilege` | pass | 22:37:11 → 22:37:11 |
| `stage0` controller preparation | pass | 22:37:11 → 22:37:14 |
| `stage1` read-only target preflight | pass | 22:37:14 → 22:37:36 |
| `stage_a` main-path baseline | pass: 10/10 matching, 5/5 control | 22:37:36 → 22:37:39 |
| `boundary` | pass: authorization consumed | 22:37:39 |
| `deploy` | **fail** | 22:37:39 → 22:37:43 |
| `device_teardown` | pass | 22:37:43 → 22:37:53 |
| `exit_cleanup` | pass (device=pass, local=pass) | 22:37:53 → 22:37:54 |

Stage A is the only dataplane stage that ran. It proved the original main path: E1 frames to the
router MAC, E2 frames from the router MAC, 10 matching and 5 control delivered, E3 zero. The
provider table, the provider path and the terminal guard were **not exercised**.

Deploy created `/run/sadr-r2-1795905459-1115623` and installed `r2-install.sh`, then failed while
reading the installed hash. Root cause: `rsudo()` prefixes only the **first** command with
`sudo -n`; the combined `install && rm && sha256sum` chain ran `rm` and `sha256sum` as `ubnt`, and
`sha256sum` could not read the root-only 0700 runtime directory. The install itself succeeded; the
deploy failed closed. No rule or route was installed, so the device-local timer was never armed and
was not needed. Teardown removed the runtime directory; no staging file remains.

Independent verdicts:

- **Experiment:** FAIL — deploy did not complete; B-F not executed.
- **Orchestration:** FAIL — the profile is incomplete (canary fail, deploy fail).
- **Cleanup:** PASS — adapter device teardown and local cleanup pass; the profile's cleanup step
  failed only because the external verifier omitted `UserKnownHostsFile` and, as root, used
  `/root/.ssh/known_hosts` (SSH rc 255). With the explicit known-hosts path the same read-only
  verifier returns 0.

## 7. Restoration, cleanup and invariants

Read-only verification after the attempt:

| Check | Result |
|---|---|
| rules `21030`/`21031` | absent |
| selector `fd42:901::a1` in rules/routes | absent |
| table `10001` | empty |
| `proto 194` routes | none |
| `sadr-r2-cleanup.timer` | not found |
| `/run/sadr-r2-*` runtime directory | absent |
| `/tmp/.sadr-r2.*` staging file | absent |
| protected rules `10410–10414` | 5 |
| table `41913` | 2 routes |
| controller namespaces / macvlans | absent |

Production snapshot comparison: `rules.before`/`rules.after` byte-identical, `config.boot`
byte-identical, `dpkg -l` byte-identical; `ip -6 route show table all` differs only in normal
kernel/RA lifetime counters (`expires …sec`), not in any route. The corrected independent verifier
returned 0. Raw evidence is outside the repository in the session scratch (`vif07-run`,
`vif07-verify`, `vif08-verify`).

## 8. R2 evidence gaps

Because deployment failed before any `install_step`:

- provider-table and terminal-guard results: **not produced**;
- B-F routing-state transitions: **none**;
- per-stage B-F packet counts, provider-path observations and device-timer compliance: **not
  produced**;
- rule/route removal: nothing was installed; absence verified;
- runtime/controller cleanup and invariant comparison: **pass** as recorded above.

R2 is therefore **not qualified**, and this attempt cannot support R3.

## 9. Harness defect and correction

The deploy defect was introduced by `6a1e959`, which combined the transfer's install, staging-file
removal and hash read into one `rsudo` call without accounting for `rsudo`'s single-command sudo
scope. The correction wraps the whole chain in one privileged shell:

```sh
rsudo_err "sh -c 'install -m 0755 -o root -g root \"$tmp\" \"$2\" && rm -f \"$tmp\" && sha256sum \"$2\"'"
```

The failure message now carries the remote error (`rsudo_err`), and the hash is extracted from
the hash line, so a benign remote warning cannot turn a successful install into a post-boundary
mismatch. A structural regression guard in
`test/qualification/test-r2.sh` asserts the single privileged shell. The corrected adapter hash is
`331c55da360d70afd8e474c89b7821c15290bd58645f7256e38720b36c65638e`; the corrected manifest is
`52adfe0da49a5708f385e2f8dc15a6b9d6c1741c8d5d139bad3475b519a3d6dd`. This corrected manifest is
**not** covered by the consumed authorization; a fresh authorization must bind it. The correction
is verified by inspection and the structural guard; the command has not been executed on the
target since the failed attempt, so its device behavior is unproven until the next authorized run.
Phase VI-G later corrected the same harness again; the current corrected binding for a future
authorization is adapter `da5ac10c…bc5f5`/manifest `5baf0326…c746` (Phase VI-G §7), not the VI-F
values above.

## 10. VI-D SIGPIPE clarification

The exact ordering is now recorded in
[`../phase-vi-e/r1-closure.md`](../phase-vi-e/r1-closure.md) §4.1: the final stage verdicts were
already durable in `stages.jsonl`; the host's foreground cap then closed stdout; the console
`tee` received SIGPIPE and the pipeline ended 141; the EXIT trap ran **after** the signal and wrote
`adapter-result.json` atomically (temporary file then rename). The SIGPIPE triggered, and did not
interrupt, result finalization. The VI-D result and the console-truncated `adapter.log` are not
reclassified. This is a documentation clarification only; R1 was not repeated.

## 11. Executed artifacts and corrected manifest

| Artifact | Executed (consumed) | Corrected (not authorized) |
|---|---|---|
| `r2-canary.sh` | `95451fb1…09fcf` | `331c55da…638e` |
| `r2-cleanup.sh` | `eaecdf25…569e` | `eaecdf25…569e` |
| `r2-install.sh` | `841a1c9f…f737a` | `841a1c9f…f737a` |
| manifest | `315f27a1…08e0` | `52adfe0d…d6dd` |

The executed adapter and manifest are the ones bound by the retired authorization. The corrected
manifest re-freezes the transfer fix and the unchanged cleanup/install helpers.

Phase VI-G later corrected the same harness again (stage B ordering, teardown state, whole-run
timeout); the current corrected binding for a future authorization is manifest
`5baf0326…c746`/adapter `da5ac10c…bc5f5` (Phase VI-G §7). The table above is the VI-F-time binding,
not a current claim.

## 12. R3 readiness

**R3 is not ready.** The narrow R3 request is contingent on R2 establishing provider selection and
the terminal guard; neither was exercised. The prerequisites are now:

1. the correction is verified by inspection and the structural guard (`r2` suite 37/0 at the current corrected suite); the
   command has not been executed on the target, so device behavior is unproven until the next
   authorized run;
2. issue a fresh authorization bound to manifest `5baf0326…c746` (current corrected manifest at Phase VI-G), the same target identity and the
   same approved resource manifest;
3. execute R2 exactly once under that authorization, this time reaching B-F;
4. only after R2 passes, reconsider the R3 request and its timing model.

No R3 execution, package installation, migration, firewall exception, acceleration change, BGP
withdrawal or reboot was performed.

## 13. Commits and CI

| Commit | Contents |
|---|---|
| `6a1e959` | Path/timing correction and manifest re-freeze; standalone baseline subsequently passed |
| `1c2f2c6` | Standalone baseline record |
| `267a64e` | Renewed R2 authorization window (later retired) |
| `9d57a5c` | Transfer fix, structural regression guard, corrected manifest |
| `c3e207f` | Phase VI-F record, VI-D SIGPIPE clarification, retired authorization, R3 readiness |

Both triggers at the executable head `c3e207f` are green:

| Run | Event | Jobs |
|---|---|---|
| [46200177958](https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46200177958) | push | `lint-and-unit`, `netns`, `package` — success |
| [46200182433](https://github.com/downwithbgp/edgeos-ipv6-sadr/actions/runs/46200182433) | pull request #1 | `lint-and-unit`, `netns`, `package` — success |

Local gate: `make test` green at `c3e207f` (lint, unit, qualification including the r2 regression
guard and manifest binding). The CI record commit that follows is documentation only and does not
change the executable binding.

## 14. Scope freeze

No R3 execution, package installation, migration, firewall exception, hardware-acceleration change,
FOE manipulation, BGP withdrawal or reboot. Table `41913` and rules `10410–10414` were preserved.
PR #1 remains draft and unmerged; no tag or release was published. Acceleration is UNKNOWN; G1d
remains release-blocking.
