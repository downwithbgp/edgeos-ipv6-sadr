# Phase VI-E — R1 closure from retained evidence

**Disposition:** R1 dataplane qualification **PASS**; the outer orchestration ended with a separate
**FAIL** (SIGPIPE on the closed console after completion). The original adapter result
(`status: fail`, rc=141) is preserved unchanged, and the historical Phase VI-C failure remains its
own record. No new R1 mutation was executed.

## 1. Retained artifacts

Run directory `$TMPDIR/viid-r1` (outside the repository): `stages.jsonl`, `adapter-result.json`,
`adapter.log`, `listener.log`, `listener.py`, `send.py`, `e1.pcap`, `e2.pcap`, `icmp.pcap`,
`mutation-boundary.json`, `device-cleanup.log`, `ssh.stderr.log`, `controller.err`.

## 2. A2 cumulative-control attribution

The probes carry a payload `r1 <tag> <sequence>`, where the tag identifies the source class and
phase (`m-a1`, `c-a1`, `m-b`, `c-b`, `m-a2`, `c-a2`) and the sequence is per phase. Per-tag packet
counts from the captures:

| Tag | e1 (sent) | e2 (received) | Meaning |
|---|---:|---:|---|
| `m-a1` | 20 | 20 | A1 matching, sequences 0–19 |
| `c-a1` | 10 | 10 | A1 control, sequences 0–9 |
| `m-b` | 20 | 0 | B matching sent, all blocked (correct) |
| `c-b` | 10 | 10 | B control, sequences 0–9 |
| `m-a2` | 20 | 20 | A2 matching, sequences 0–19 |
| `c-a2` | 10 | 10 | A2 control, sequences 0–9 |

The `listener.log` totals agree: 30 control lines (10 × `c-a1`, `c-b`, `c-a2`) and 40 matching lines
(20 × `m-a1`, `m-a2`). The adapter's A2 stage reports `control=20` because it subtracts the A1
control count: 30 − 10 = 20 = `c-b` 10 + `c-a2` 10. It is not 20 A2 packets; A2 itself delivered 10
control packets, all with distinct `c-a2` sequence identifiers and A2-window timestamps.

## 3. Mutation timeline and 120 s compliance (UTC)

| Event | Time | Elapsed from boundary |
|---|---|---:|
| Mutation boundary / authorization consumed | 01:54:54 | 0 s |
| Deploy complete (runtime dir, hashes) | 01:55:05 | 11 s |
| B probes complete (0/20 matching, 10/10 control) | 01:55:30 | 36 s |
| Exact rule deletion started / verified absent | 01:55:30 / 01:55:35 | 36 / 41 s |
| A2 probes complete (20/20 matching, 10/10 control) | 01:56:02 | 68 s |
| Timer + runtime-directory teardown complete | 01:56:10 | 76 s |
| Controller cleanup / final audit | 01:56:10 | 76 s |

The approved 120 s mutation window was respected with 44 s margin. Rule deletion and verified
absence completed 41 s after the boundary; the required router-side cleanup (timer and
runtime-directory teardown) completed at 76 s.

## 4. SIGPIPE cause and evidence finalization

- The adapter started at 01:54:08 and the foreground tool command was capped at 2 minutes by the
  execution host; the cap closed the command's stdout pipe at about 01:56:08.
- All experiment stages, including `exit_cleanup` (`device=pass; local=pass`), completed at
  01:56:10; the stage event `uncaught exit rc=141` (128 + SIGPIPE) follows the final pass in
  `stages.jsonl`. The SIGPIPE occurred on a console write after the experiment and cleanup verdicts.
- `stages.jsonl` is durable and contains every stage result before the signal. `adapter-result.json`
  was written atomically by `on_exit` after the signal and is complete (probes, boundary, cleanup,
  failure class `harness`, rc=141). `adapter.log` is truncated at the point where the console pipe
  broke (last line 01:56:02), which is why the console cannot be the evidence source.
- The adapter result therefore remains `fail` with the orchestration failure; the experiment
  verdict is independent and is PASS.

## 5. Cleanup verification

Re-checked read-only after the run: no `21031`/selector rule, no `sadr-r1` timer, no
`/run/sadr-r1-*` directory; protected rules `10410–10414` = 5 and table `41913` = 2 routes unchanged;
controller namespaces/macvlans/captures and the temporary VXLAN peer are absent. The rule deletion
and absence were also verified inside the run; the runtime-directory cleanup used the validated
safe mode and verified the directory removed.

## 6. Findings and evidence gaps

- R1 dataplane: A1 20/20+10/10, B 0/20+10/10, A2 20/20+10/10 (the `control=20` stage value is the
  cumulative B+A2 count), exact rule deletion/absence, timer/runtime/controller cleanup — all
  established from independent captures, per-tag sequence identifiers, the durable stage log and the
  structured result.
- Orchestration: foreground timeout + SIGPIPE after completion; preserved as a separate failure.
- No qualification gap remains for R1 dataplane. The console/result coupling is a harness defect,
  addressed in `docs/phase-vi-e/harness-corrections.md` (Phase VI-E §2) for future experiments.
- Acceleration remains UNKNOWN (no read-only FOE interface).
