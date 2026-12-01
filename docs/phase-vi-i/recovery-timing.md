# Phase VI-I — recovery timing reassessment (§5)

Measured observations are separated from assumptions. All measurements are from the disposable
real-kernel environment or the target rehearsal; nothing here is inferred from a passing test count.

## Measured

| Component | Measurement | Source |
|---|---|---|
| Watchdog arming latency | armed 1 s after the mutation boundary; timer `ActiveState=active` verified before proceeding | off-device A–F (`recovery.json`: boundary → `watchdog_armed` = 1 s) |
| Timer scheduling latency on the target | `--on-active=6 --timer-property=AccuracySec=1s` armed at `17:12:19Z`, first attempt started `17:12:25Z` → ≤ 1 s lateness at 1 s accuracy | target rehearsal (§6) |
| Per-attempt duration (marker rehearsal) | 2 s per attempt, both attempts | target rehearsal attempt log |
| Per-attempt duration (real cleanup, off-device) | 1–2 s per attempt on a fully installed state | matrix attempt logs |
| Retry interval | exactly 2 s between attempt 1 end (`17:12:27Z`) and attempt 2 start (`17:12:29Z`) | target rehearsal |
| Attempt bound (hung command) | 2 s bound + ~2 s teardown = 4 s wall for a 2 s bound; no descendants survive | fallback probe, `SADR_TEST_FORCE_FALLBACK=1` |
| Verification within an attempt | verify runs inside the attempt; success recorded in the same attempt line | attempt logs |
| Recovery → verified absence (off-device) | boundary `04:00:30Z` → absence `04:00:38Z` → runtime removed `04:00:39Z` (8–9 s) | A–F `recovery.json` |
| Runtime teardown | timer stopped and runtime directory removed within ~1 s of verified absence | A–F; rehearsal showed units inactive and directory removed at observation |
| Monotonic clock | `date +%s%N` and `/proc/uptime` both available on the target; per-attempt `mono_start`/`mono_end` recorded | target survey; attempt logs |
| Absence of `timeout(1)` | no `timeout` binary, no busybox applet → the kill-based bound is the operative path (measured above) | target survey |

## Assumed (not measured on the target)

- Asset deployment duration: the adapter's model uses 11 s, taken from the earlier target measurement
  recorded in the adapter header; not re-measured in this phase.
- R2 stage durations: the adapter's model (28 post-boundary round trips at 1.4 s, five probe phases,
  8 s teardown) — model, not a fresh measurement.
- Manual intervention time: 30–45 s assumed for an operator acting on a known exact command.

## Derived schedules

**Single-rule canary (120 s maximum mutation window).**
Watchdog activation at **+10 s** from the rule install. Attempt bounds 12 s cleanup / 8 s verify,
2 s interval: worst case `3 × (12 + 8 + 2) = 66 s` from activation → recovery complete by ~+76 s,
leaving **~44 s** inside the window for manual intervention. Measured single-attempt time is 2 s, so
the normal case completes near +14 s.

**Full R2 (240 s mutation window, Phase VII-A split schedule).**
Measured preflight: SSH true median ~840 ms, rule read ~824 ms, batched read ~946 ms; standalone
baseline stage A 4 s, target preflight 16 s. Model: ~78 s (deployment 11 s + five probe phases +
28 round trips at 1.4 s + teardown 8 s + local 2 s) with a 15 s normal margin, fitting before the
110 s mutation cutoff. Watchdog activation is 120 s; the 12 s/8 s worst-case recovery is 64 s and
the conservative budget including overhead is 85 s, so verified absence is due by 205 s and the
210 s absence deadline is supported. The final 30 s is the teardown reserve inside 240 s. A run
finishing after the final boundary records `deadline_breach`. Shortening verification or recovery
to fit is not proposed.

## Monotonic enforcement — implemented

`/proc/uptime` is available on the target. At the mutation boundary the adapter reads the target
monotonic second count and sets `CUTOFF_UPTIME = boundary + 110`, `WATCHDOG_UPTIME = boundary + 120`,
`DEADLINE_UPTIME = boundary + 210` (verified-absence) and the final boundary at `boundary + 240`.
Installer admission uses `CUTOFF_UPTIME`; the watchdog offset uses `WATCHDOG_UPTIME`; the recovery
wrapper's lateness classification and the controller's late-recovery verdict use `DEADLINE_UPTIME`. UTC remains the audit form; it is a fail-closed
secondary bound at installer admission and the fallback for lateness when the monotonic clock is
unreadable, but it is not a bound for the watchdog offset or the monotonic lateness comparison. The
controller's own execution limit is measured from `/proc/uptime`, not bash `SECONDS`. A monotonic
clock that cannot be read at the boundary is a pre-mutation failure (execute); the arming read is
after deployment but before any routing mutation. A monotonic value below the boundary
base (a reboot reset) is never read as on-time: the wrapper records lateness (fail-closed) and still
recovers, and the controller records a breach. Backward- and forward-wall-clock cases and the
reboot-reset case are covered by `test/qualification/test-r2.sh` and `test-recover.sh`.

The adapter passes the reviewed **12 s cleanup / 8 s verify** bounds explicitly to the wrapper; the
wrapper's defaults remain 20 s/10 s for direct callers. The boundary, arming and post-recovery
lateness reads add three target clock reads (about 4.2 s at the measured 1.4 s per round trip). The
adapter's timing model default is therefore 28 post-boundary round trips (25 + 3); the canary's
margin absorbs them, and R2 must re-measure the added reads in preflight.
