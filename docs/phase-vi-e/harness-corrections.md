# Phase VI-E — harness result-handling corrections

Scope: Phase VI-E §2 of the maintainer decision. These are narrowly scoped
corrections to the existing R1 harness (`qualification/adapters/r1-canary.sh`,
`qualification/lib/probes.sh`). They fix how an experiment result is recorded;
they do not change the R1 mutation, its authorization model or any historical
record. No new R1 mutation was executed.

## 1. Defects found and corrected

### 1.1 A broken console could abort the run before the result existed

`stdout` is not the authoritative result, but the adapter duplicated it into
fd 3 with an unguarded `exec 3>&1`. Under `set -e` that duplication fails when
the console is already gone (closed fd, or a pipe whose reader exited), and the
adapter died **before** `trap on_exit EXIT` was installed — so no
`adapter-result.json` was written at all. Reproduced off-device: `--preflight`
with `1>&-` produced a directory with logs but no result.

Corrected by duplicating guarded (`if ! exec 3>&1 2>/dev/null; then exec
3>/dev/null; fi`) and by making the log redirection non-fatal. All console
writes are best-effort (`>&3 2>/dev/null || true`).

### 1.2 SIGPIPE was still able to kill the process

The adapter relied on each write failing harmlessly, but the default SIGPIPE
disposition terminates the process. `trap '' PIPE` is now installed before any
console write, so a broken pipe yields `EPIPE` on that one write instead of
killing the shell mid-recovery.

### 1.3 Stage results were coupled to the console

`say()` piped through `tee` to the console on every line. It now appends only to
`$OUT/adapter.log`, and the whole run is redirected to that log, so the durable
stage log (`stages.jsonl`) and the log are written independently of any console.

### 1.4 The verdict conflated orchestration with the experiment

Previously any non-zero outer exit rewrote a completed `pass` into `fail` with
the harness class, and an interrupted run could not be told apart from a
dataplane failure. `on_exit` now records three independent verdicts:

| Field | Meaning |
|---|---|
| `experiment.status` | did the dataplane observation complete and pass? |
| `orchestration.status` / `.exit_status` / `.signal` / `.interrupted` | how did the process end? |
| `cleanup.device` / `cleanup.local` / `cleanup.rule` / `cleanup.timer` / `cleanup.runtime_dir` | did every owned resource go away? |

The top-level `status` is the qualification verdict (experiment **and** cleanup).
An orchestration failure alone no longer rewrites a completed experiment; it is
recorded beside it and still sets the outer exit status, so a caller cannot
mistake an orchestration failure for a qualified run.

### 1.5 The controller deadline did not bound the whole run

Added `SADR_QUAL_CONTROLLER_DEADLINE` (default 300 s), enforced at stage entry in
`stage_enter` — never from the exit path, so it cannot suppress the final result
just as it is written. A budget that cannot cover baseline, the mutation window
and restoration is refused up front rather than truncating the run.

The **production mutation deadline remains independently enforced on the router**
by the device-local `systemd-run` timer and the install-time epoch check; the
controller deadline is a separate, additional bound.

### 1.6 Cumulative packet counters were attributed to the wrong phase

The listener log is cumulative, and A2 subtracted only A1, so B's control packets
were counted as A2's (the `control=20` reading in the VI-D stage detail is
10 × B + 10 × A2, not 20 A2 packets). Counting now goes through
`qualification/lib/probes.sh`:

- `sadr_count_src <log> <src>` — cumulative count for a source
- `sadr_phase_delta <log> <src> <baseline>` — that phase's contribution

B and A2 both subtract the full preceding baseline, and A2 now asserts
`control == CONTROL_N` instead of the cumulative sum. Per-phase counts are what
the structured result records.

## 2. Regression evidence

`test/qualification/test-cleanup.sh` gained four off-device tests:

| Test | Proves |
|---|---|
| probe counters handle cumulative, per-phase and missing logs | §1.6, including a missing listener log |
| adapter plan survives a closed console (SIGPIPE-safe) | §1.2 |
| a closed console cannot suppress the durable result | §1.1, and the three verdicts are present |
| a broken stdout pipe cannot suppress the durable result | §1.1 with a vanished reader |
| an interrupted run still reports experiment, orchestration and cleanup separately | §1.4: `SIGTERM` mid-run yields `interrupted: true`, `signal: "15"`, `status: fail` with a complete result |

Observed results: `cleanup tests: pass=33 fail=0`, `identity tests: pass=14
fail=0`, unit `Files=11, Tests=642`. The candidate manifest was regenerated with
`qualification/finalize-candidate.sh`; the historical VI-C and VI-D
authorization records and the original archived `adapter-result.json` are
unchanged.

## 3. What was deliberately not done

- No change to the R1 mutation, its selector, priority or window.
- No new orchestration system: the corrections reuse `on_exit`, the stage log and
  the existing atomic result writer.
- No automatic mutating retry.
- The VI-D adapter result (rc=141, `status: fail`) stays as it was recorded; the
  new fields describe future runs and do not reinterpret that artifact.
