# Phase VI-I — monotonic deadline enforcement

**Status:** implemented, independently reviewed, and re-qualified on the disposable real target.
UTC timestamps remain the audit form; the mutation window is anchored on the target monotonic clock.

## 1. Why the UTC-only form was insufficient

Five enforcement points were wall-clock based:

1. `r2-install.sh` admitted mutation when `date +%s < DEADLINE_EPOCH`. A backward clock step after
   the true horizon could reopen the window.
2. `r2-canary.sh arm_timer()` computed the watchdog offset as
   `DEADLINE_EPOCH - date +%s - 2`. A backward step made the offset larger, delaying the watchdog
   beyond the authorized horizon.
3. `r2-recover.sh` classified lateness from the UTC attempt start. A backward step could hide a
   late recovery and turn a qualification failure into a pass.
4. The controller's `deadline_check()` used bash `SECONDS`, which is wall-clock derived.
5. The controller's late-recovery verdict used `date +%s - DEADLINE_EPOCH`.

## 2. Implemented design

At the mutation boundary the adapter reads the target's `/proc/uptime` and records the split
Phase VII-A schedule:

```
BOUNDARY_UPTIME    target monotonic seconds at the boundary
CUTOFF_UPTIME      BOUNDARY_UPTIME + 110   installer admission cutoff
WATCHDOG_UPTIME    BOUNDARY_UPTIME + 120   watchdog activation
DEADLINE_UPTIME    BOUNDARY_UPTIME + 210   verified-absence / lateness deadline
FINAL_BOUNDARY     BOUNDARY_UPTIME + 240   final authorization boundary
```


The UTC `BOUNDARY_EPOCH`, `DEADLINE_EPOCH` and `DEADLINE_UTC` are retained in
`mutation-boundary.json` and the evidence log.

* **Installer admission** (`r2-install.sh`): `CUTOFF_UPTIME` is authoritative; a value at or
  beyond it is refused (`exit 5`), and an unreadable monotonic clock is a refusal, not a UTC
  fallback. UTC is a fail-closed secondary bound at admission.
* **Watchdog offset** (`r2-canary.sh`): `left = WATCHDOG_UPTIME - device_uptime_now - 2`. The
  timer is therefore independent of both the controller and target wall clocks. A monotonic value
  below `BOUNDARY_UPTIME` (a reboot reset) refuses to arm. The 210 s value is the absence deadline,
  not the watchdog start.
* **Recovery wrapper** (`r2-recover.sh`): lateness is `attempt_mono >= DEADLINE_UPTIME`; a value
  below `BOUNDARY_UPTIME` is a reset and is recorded as late (fail-closed) while recovery still
  proceeds. A missing monotonic clock falls back to UTC with a recorded warning. Per-attempt
  elapsed uses the monotonic clock when available and records `elapsed_source`.
* **Controller** (`r2-canary.sh`): the execution limit is measured from controller `/proc/uptime`;
  the late-recovery verdict uses target `DEADLINE_UPTIME`. A reset below `BOUNDARY_UPTIME` records
  a failure even if the UTC fallback would look early.
* **Bounds:** the adapter passes the reviewed **12 s cleanup / 8 s verify** bounds explicitly
  (3 attempts, 2 s apart); the wrapper defaults remain 20 s/10 s for direct callers.
* **Timing model:** the boundary, arming and post-recovery reads add three target clock reads;
  the default model is 28 post-boundary round trips (25 + 3), measured SSH latency ~840 ms. The
  240 s split schedule is: normal model 78 s + 15 s margin <= 110 s cutoff; watchdog 120 s +
  85 s recovery budget = 205 s <= 210 s absence; 210 s + 30 s teardown = 240 s final boundary.
  A run finishing after the final boundary records `deadline_breach`.

## 3. Tests

* `test/qualification/test-r2.sh`: backward wall-clock step with a future UTC and expired monotonic
  deadline is refused and leaves the RPDB unchanged; a forward step with an expired UTC deadline is
  also refused (UTC is a fail-closed secondary bound at admission); an unreadable monotonic clock
  is refused; a valid monotonic admission still succeeds. 62/62.
* `test/qualification/test-recover.sh`: monotonic lateness survives a backward step; a forward step
  does not create false lateness; a missing clock falls back to UTC and still recovers; a reset
  below the boundary is fail-closed and still recovers. 16/16.
* Real kernel: A–F **PASS**; injection matrix **28/28 PASS** (including the deterministic
  `deadline_breach_verdict` with `deadline_breach_seconds=38`, source `monotonic`); watchdog
  **3/3 PASS** (controller loss, truthful failure, bounded retry).
* Full unit suite: 642/642. Lint and shellcheck clean.

## 4. Preserved behaviour

The recovery state machine, exact-tuple deletion, foreign-state refusal, closed-window marker,
bounded retry policy, positive absence verification and dual-verifier verdict are unchanged. The
only behavioural changes are the source of the deadline horizon and the explicit 12 s/8 s bounds
already described in the VI-I candidate.
