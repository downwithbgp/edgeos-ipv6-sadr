# Phase VII-A — R2 operator readiness and manual recovery

**Status:** prepared for the one conditionally authorized full R2 session. No R2 mutation has been
performed yet. The exact IPv4 addresses are supplied in the readiness confirmation and are not
committed.

## 1. Frozen binding

| Item | Value |
|---|---|
| Execution manifest | `40bc091e3900e9d81b66e29b2b635e6c786d534759318ae4aa8392713f023c9b` |
| `r2-canary.sh` | `3e56c0c4627a3b4797fd50e7c708f161578ac8d048ff337e14de38cdf29d56a9` |
| `r2-install.sh` | `04936146966d150ed84b06d7e432a2fda5e5989b7a75405ad92e9c6fbd351771` |
| `r2-cleanup.sh` | `1fe49ceee5028f5ea59e329fb6370c0a425dd0cd3de776709cd636c2ed5e3bf4` |
| `r2-recover.sh` | `5dbf22106e83a84ea6338ca6bf5e67d190353dd2922ac1bbc829e8e61efccac8` |
| Independent verifier | `565fd0dfc652eaa40a4b46e5706185f851f1e0683189d2f01feee6c04bc6e31a` |
| Candidate | `docs/r2-authorization-vii-post-canary-candidate-v2.json`, SHA-256 `a6a336f8924ee81d0ea7a469e4c914d7c5349ed7a67817f7c4ab3e78db8169ca` |

## 2. Connections and privilege

- Controller: key-based SSH to the controller management address.
- Independent operator: a separate SSH session from the operator host to a different router
  management address. Reconnect with `ssh ubnt@<router-independent-management-address>`; keep it
  open until the controller confirms teardown.
- Privilege verification: `sudo -n true && echo privilege_ok`; optionally
  `sudo -n ip -6 rule show >/dev/null && echo ip_ok`.

## 3. Schedule and manual intervention threshold

| Point | Seconds from the mutation boundary |
|---|---|
| Mutation boundary | 0 |
| Normal execution budget (model + margin) | 93 |
| Mutation-admission cutoff | 110 |
| Watchdog activation | 120 |
| Maximum attempt budget (3 × (12 + 8) + 2 × 2) | 64 |
| Conservative recovery budget with overhead | 85 |
| Verified-absence deadline | 210 |
| Runtime teardown reserve | 30 |
| Final authorization boundary | 240 |

**Manual intervention threshold: 180 seconds after the first experimental R2 rule appears** (or
180 seconds after the mutation boundary, whichever the operator can observe first). If the exact
owned objects are still present at that point, run the reviewed cleanup below and record automatic
recovery as **FAIL**. The watchdog starts at 120 s; the 180 s threshold leaves 60 s before the final
240 s boundary.

## 4. The four owned R2 objects

1. lookup rule: `from fd42:901::a1 lookup 10001 pref 21030`;
2. synthetic unicast route in table `10001`: `fd42:900::a2/128 via fd42:900::a4 dev vxlan900`
   metric `1024` proto `194`;
3. table-level unreachable default in table `10001`: `unreachable default` metric `4096` proto
   `194`;
4. terminal rule: `from fd42:901::a1 unreachable pref 21031`.

## 5. Manual recovery procedure

**Primary (reviewed, lock-coordinated, window-closing):** run the deployed cleanup script with the
exact arguments. It takes the same lock as the watchdog, writes the `closed` marker, deletes the
lookup rule, unicast route and table guard, keeps the terminal rule until the provider lookup is
gone, deletes the terminal rule last, and performs positive absence verification. It never flushes a
table.

```sh
RUNDIR=$(ls -dt /run/sadr-r2-* 2>/dev/null | head -1)
test -n "$RUNDIR" && test -x "$RUNDIR/r2-cleanup.sh" || { echo "runtime not found"; exit 1; }
sudo -n sh "$RUNDIR/r2-cleanup.sh" fd42:901::a1 21030 21031 10001 \
  fd42:900::a2 fd42:900::a4 vxlan900 "$RUNDIR/cleanup.log" "$RUNDIR"
```

**Fallback explicit commands (only if the reviewed script is unavailable).** Order is mandatory:
lookup, unicast, table guard, terminal last. Do not flush.

```sh
sudo -n ip -6 rule del from fd42:901::a1 lookup 10001 pref 21030
sudo -n ip -6 route del fd42:900::a2/128 table 10001
sudo -n ip -6 route del unreachable default table 10001
sudo -n ip -6 rule del from fd42:901::a1 unreachable pref 21031
```

**Independent verification.** Check the read exit status first; an empty `grep` alone is not
verification. The protected rule count and table-41913 count prove the read was plausible.

```sh
rules=$(sudo -n ip -6 rule show) || { echo "RPDB read failed"; exit 1; }
[ "$(printf '%s\n' "$rules" | grep -cE '^1041[0-4]:')" -eq 5 ] || exit 1
[ "$(printf '%s\n' "$rules" | grep -c '^21030:')" -eq 0 ] || exit 1
[ "$(printf '%s\n' "$rules" | grep -c '^21031:')" -eq 0 ] || exit 1
! printf '%s\n' "$rules" | grep -q 'fd42:901::a1' || exit 1
table=$(sudo -n ip -6 route show table 10001) || { echo "table 10001 read failed"; exit 1; }
[ -z "$table" ] || exit 1
t41913=$(sudo -n ip -6 route show table 41913) || { echo "table 41913 read failed"; exit 1; }
[ "$(printf '%s\n' "$t41913" | grep -c .)" -eq 2 ] || exit 1
echo verified_absent
```

## 6. Operator confirmation required

Before the mutation, the operator must explicitly confirm:

- availability throughout the experiment;
- an independent, authenticated IPv4 management session;
- verified recovery privileges;
- understanding of the 180 s manual intervention threshold and the four-object procedure;
- no concurrent edgeos-vxlan, FRRouting or EVPN experiment.

If readiness is lost before the mutation, stop. If it is lost during execution, let the
device-local watchdog recover and report the readiness loss; do not initiate a controller-driven
recovery as a substitute for the independent device-local path.
