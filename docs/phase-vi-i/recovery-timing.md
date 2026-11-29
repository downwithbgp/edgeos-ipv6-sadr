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
- R2 stage durations: the adapter's model (25 post-boundary round trips at 1.4 s, five probe phases,
  8 s teardown) — model, not a fresh measurement.
- Manual intervention time: 30–45 s assumed for an operator acting on a known exact command.

## Derived schedules

**Single-rule canary (120 s maximum mutation window).**
Watchdog activation at **+10 s** from the rule install. Attempt bounds 12 s cleanup / 8 s verify,
2 s interval: worst case `3 × (12 + 8 + 2) = 66 s` from activation → recovery complete by ~+76 s,
leaving **~44 s** inside the window for manual intervention. Measured single-attempt time is 2 s, so
the normal case completes near +14 s.

**Full R2 (180 s mutation window).**
Model: ~79 s (deployment 11 s + five probe phases + 25 round trips at 1.4 s + teardown 8 s + local
2 s + 15 s recovery margin). Adding the bounded-recovery worst case: 66 s with the 12 s/8 s bounds →
~145 s, leaving ~35 s. With the current 20 s/10 s bounds the worst case is 96 s → ~175 s, i.e. no
usable margin. **Recommendation:** keep 180 s and adopt the 12 s/8 s attempt bounds for R2; the
alternative is a revised duration of 240 s. Shortening verification or recovery is not proposed.

## Monotonic enforcement

`/proc/uptime` is available on the target and the wrapper already records monotonic values per
attempt. For both the canary and R2 the deadline should be computed monotonically
(`deadline = arm_uptime + horizon`) so a clock step cannot extend the mutation window, while UTC
timestamps remain the evidence form. UTC-only enforcement remains in place at this commit; the
monotonic form is the recommended change for the execution candidate.
