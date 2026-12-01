# Phase VI-I — target watchdog rehearsal (§6)

Production ER-X, `EdgeRouter.ER-e50.v3.0.1.5862409.250924.1407`, kernel `4.14.54-UBNT`. **No routing
state was modified**: the rehearsal's recovery script only creates and verifies marker files inside a
private runtime directory. No rule, route, table, interface, firewall, acceleration or vendor service
was touched.

## What ran

- Private runtime directory `/run/sadr-r2-1795972329-3349703` (root-owned 0700), removed afterwards.
- Deployed assets: the **reviewed** `r2-recover.sh` (`f9026ea6…`) and a rehearsal-only
  `r2-cleanup.sh` (`c236ea45…`) that only writes/verifies `marker-ok` and an attempt counter. Both
  hashes were verified on the device before arming.
- Control file `fail-first=1`: attempt 1 must fail its own verification, attempt 2 must succeed — the
  bounded-retry semantics under test.
- Unit `sadr-rehearsal-1795972329-3349703` armed with the reviewed invocation
  `systemd-run --on-active=6 --timer-property=AccuracySec=1s /bin/sh <RUNDIR>/r2-recover.sh … 0 3 2 30 10`.
- The arming SSH session ended before the timer fired; observation was a separate session afterwards.

## Observed

Arming (`17:12:19Z`, first session):

```
armed_at=2026-11-29T17:12:19Z
LoadState=loaded  ActiveState=active  AccuracyUSec=1s
list-timers: Sun 2026-11-29 17:12:24 UTC  5s left  sadr-rehearsal-…timer  → …service
```

Execution (second session, `17:12:31Z`), with no controller and no SSH session alive at fire time:

```
service: Result=success  ExecMainStatus=0  ActiveState=inactive  SubState=dead
attempt=1/3 started=17:12:25Z ended=17:12:27Z elapsed=2s mono=240681→240683 cleanup_rc=4 verify_rc=1 late=0 verdict=retryable
attempt=2/3 started=17:12:29Z ended=17:12:31Z elapsed=2s mono=240685→240688 cleanup_rc=0 verify_rc=0 late=0 verdict=success
cleanup-attempt=1 / verify: marker absent / cleanup-attempt=2 / marker created on attempt 2
marker_present attempts=2
```

Production invariants immediately after the rehearsal:

```
rules=7  protected(10410-10414)=5  table41913=2  owned priorities(21030,21031)=0  table10001 routes=0
```

Cleanup: `runtime_removed=yes`, `sadr-rehearsal-…timer LoadState=not-found`.

## What this establishes, and what it does not

Establishes on the actual target: transient timer creation with 232-supported options; an observable
effective schedule (`AccuracyUSec=1s`); execution of the device-local service **independent of the
initiating SSH session**; the reviewed retry wrapper running on EdgeOS with the **kill-based bound**
(the target has no `timeout`), retrying after a failed attempt at the configured 2 s interval and
stopping on positively verified success; the real failing path executing on real `systemd 232`; actual
elapsed times and monotonic timestamps; complete removal of the temporary units and runtime directory;
and unchanged production invariants.

Does **not** establish routing-state recovery: no RPDB rule or route was installed. That is the
separate single-rule recovery canary (§7), which has not been executed.
