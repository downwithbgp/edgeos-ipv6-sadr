#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Off-device tests for the R2 device-local install/cleanup scripts.
#
# A stateful fake `ip` emulates the RPDB and one provider table so the exact
# deletion, foreign-state refusal, no-flush and interruption-safety properties
# can be exercised without a router.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP="${TMPDIR:-/tmp}/sadr-r2-test.$$"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP"

SEL=fd42:901::a1
LOOKUP=21030
TERM=21031
TABLE=10001
DEST=2001:db8:2::a2/128
VIA=2001:db8:1::9
DEV=vxlan1
RUNDIR="$TMP/run"

# Stateful fake `ip`: RPDB rules in $FAKE_RULES (PREF<TAB>BODY), provider-table
# routes in $FAKE_ROUTES (one rendered route per line).
cat >"$TMP/fake-ip" <<'EOF'
#!/bin/bash
set -u
rules=${FAKE_RULES:?}
routes=${FAKE_ROUTES:?}

rule_show() { cat "$rules" 2>/dev/null || true; }

render_routes() { cat "$routes" 2>/dev/null || true; }

case "$*" in
  "-6 rule show")
    if [ "${FAKE_RULE_SHOW_MODE:-ok}" = "fail" ]; then exit 2; fi
    if [ "${FAKE_RULE_SHOW_MODE:-ok}" = "garbage" ]; then echo 'this is not a rule'; exit 0; fi
    rule_show
    ;;
  "-6 route show table "*)
    if [ "${FAKE_ROUTE_SHOW_MODE:-ok}" = "fail" ]; then exit 2; fi
    if [ "${FAKE_ROUTE_SHOW_MODE:-ok}" = "garbage" ]; then echo 'this is not a route'; exit 0; fi
    if [ "${FAKE_ROUTE_SHOW_MODE:-ok}" = "missing" ]; then
        echo 'Error: ipv6: FIB table does not exist.'; echo 'Dump terminated'; exit 2
    fi
    render_routes
    ;;
  "-6 rule add from "*" unreachable pref "*)
    if [ "${FAKE_ADD_MODE:-ok}" = "fail" ]; then exit 2; fi
    pref=${*: -1}
    sel=$5
    printf '%s:\tfrom %s unreachable\n' "$pref" "$sel" >>"$rules"
    ;;
  "-6 rule add from "*" lookup "*" pref "*)
    if [ "${FAKE_ADD_MODE:-ok}" = "fail" ]; then exit 2; fi
    pref=${*: -1}
    sel=$5
    tbl=$7
    printf '%s:\tfrom %s lookup %s\n' "$pref" "$sel" "$tbl" >>"$rules"
    ;;
  "-6 rule del from "*" unreachable pref "*)
    pref=${*: -1}
    awk -F'\t' -v p="$pref:" '$1 != p' "$rules" >"$rules.tmp" && mv "$rules.tmp" "$rules"
    ;;
  "-6 rule del from "*" lookup "*" pref "*)
    pref=${*: -1}
    awk -F'\t' -v p="$pref:" '$1 != p' "$rules" >"$rules.tmp" && mv "$rules.tmp" "$rules"
    ;;
  "-6 route add unreachable default metric 4096 proto 194 table "*)
    if [ "${FAKE_ADD_MODE:-ok}" = "fail" ]; then exit 2; fi
    if [ "${FAKE_STRIP_PROTO:-0}" = "1" ]; then
      printf 'unreachable default metric 4096\n' >>"$routes"
    else
      printf 'unreachable default metric 4096 proto 194\n' >>"$routes"
    fi
    ;;
  "-6 route add "*" via "*" dev "*" metric 1024 proto 194 table "*)
    if [ "${FAKE_ADD_MODE:-ok}" = "fail" ]; then exit 2; fi
    pfx=$4
    if [ "${FAKE_STRIP_PROTO:-0}" = "1" ]; then
      printf '%s via %s dev %s metric 1024 pref medium\n' "$pfx" "$6" "$8" >>"$routes"
    else
      printf '%s via %s dev %s metric 1024 proto 194 pref medium\n' "$pfx" "$6" "$8" >>"$routes"
    fi
    ;;
  "-6 route del unreachable default table "*)
    if [ "${FAKE_DEL_ROUTE_MODE:-ok}" = "fail" ]; then exit 2; fi
    grep -v '^unreachable default' "$routes" >"$routes.tmp" || true
    mv "$routes.tmp" "$routes"
    ;;
  "-6 route del "*" table "*)
    pfx=${4%/128}
    if [ "${FAKE_DEL_ROUTE_MODE:-ok}" = "fail" ]; then exit 2; fi
    awk -v d="$pfx" '{ p=$1; sub(/\/128$/, "", p); if (p != d) print }' "$routes" >"$routes.tmp" && mv "$routes.tmp" "$routes"
    ;;
  *) exit 9 ;;
esac
EOF
chmod +x "$TMP/fake-ip"

pass=0
fail=0
ok() { echo "PASS: r2: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: r2: $*" >&2; fail=$((fail + 1)); }

reset_state() {
    : >"$TMP/rules"
    : >"$TMP/routes"
    # A protected foreign rule and a foreign route must survive every operation.
    {
        printf '10410:\tfrom all lookup main suppress_prefixlength 0\n'
        printf '10411:\tfrom all lookup main\n'
        printf '10412:\tfrom all lookup main\n'
        printf '10413:\tfrom all lookup main\n'
        printf '10414:\tfrom all lookup main\n'
        printf '32766:\tfrom all lookup main\n'
    } >>"$TMP/rules"
}

run_install() { # step deadline [deadline_uptime]
    FAKE_RULES="$TMP/rules" FAKE_ROUTES="$TMP/routes" \
        SADR_IP_BIN="$TMP/fake-ip" \
        SADR_UPTIME_FILE="${SADR_UPTIME_FILE:-$TMP/uptime}" \
        bash "$ROOT/qualification/adapters/r2-install.sh" "$1" "$SEL" "$LOOKUP" "$TERM" \
        "$TABLE" "$DEST" "$VIA" "$DEV" "$2" "$RUNDIR" "${3:-0}"
}

run_verify() {
    FAKE_RULES="$TMP/rules" FAKE_ROUTES="$TMP/routes" \
        FAKE_RULE_SHOW_MODE="${FAKE_RULE_SHOW_MODE:-ok}" \
        FAKE_ROUTE_SHOW_MODE="${FAKE_ROUTE_SHOW_MODE:-ok}" \
        SADR_IP_BIN="$TMP/fake-ip" \
        bash "$ROOT/qualification/adapters/r2-cleanup.sh" --verify \
        "$SEL" "$LOOKUP" "$TERM" "$TABLE" "$DEST" "$VIA" "$DEV" "$TMP/log"
}

run_cleanup() {
    FAKE_RULES="$TMP/rules" FAKE_ROUTES="$TMP/routes" \
        SADR_IP_BIN="$TMP/fake-ip" \
        bash "$ROOT/qualification/adapters/r2-cleanup.sh" "$SEL" "$LOOKUP" "$TERM" \
        "$TABLE" "$DEST" "$VIA" "$DEV" "$TMP/log" "$RUNDIR"
}

fresh_rundir() {
    rm -rf "$RUNDIR"
    mkdir -p "$RUNDIR"
}

future=$(( $(date -u +%s) + 300 ))

# ---- installation -----------------------------------------------------------
reset_state
fresh_rundir
for step in terminal guard unicast lookup; do
    if ! run_install "$step" "$future"; then
        bad "install step $step failed"
    fi
done
rules_after=$(cat "$TMP/rules")
routes_after=$(cat "$TMP/routes")
if printf '%s\n' "$rules_after" | grep -qx "$(printf '%s:\tfrom %s unreachable' "$TERM" "$SEL")" &&
    printf '%s\n' "$rules_after" | grep -qx "$(printf '%s:\tfrom %s lookup %s' "$LOOKUP" "$SEL" "$TABLE")"; then
    ok "install adds the exact terminal and lookup rules"
else
    bad "install did not add the expected rules: $rules_after"
fi
if printf '%s\n' "$routes_after" | grep -q "^$DEST via $VIA dev $DEV metric 1024 proto 194" &&
    printf '%s\n' "$routes_after" | grep -qx 'unreachable default metric 4096 proto 194'; then
    ok "install adds the owned unicast route and table guard with proto 194"
else
    bad "install routes: $routes_after"
fi
if printf '%s\n' "$rules_after" | grep -qx '10410:	from all lookup main suppress_prefixlength 0'; then
    ok "install preserves the protected foreign rule"
else
    bad "install disturbed the protected rule"
fi

# proto 194 must be verified on the target, not assumed.
reset_state
fresh_rundir
if FAKE_STRIP_PROTO=1 run_install unicast "$future"; then
    bad "install accepted a target that dropped proto 194"
else
    ok "install fails when the target does not retain proto 194"
fi

# deadline and closed-window refusals
reset_state
fresh_rundir
if run_install terminal "$(( $(date -u +%s) - 10 ))"; then
    bad "install mutated after the device deadline"
else
    ok "install refuses mutation after the device deadline"
fi

# ---- monotonic admission: a wall-clock step cannot reopen the window -------
# Target uptime 1000; the monotonic deadline 900 is already expired while the
# UTC deadline is far in the future. This is the backward-wall-clock case.
reset_state
fresh_rundir
printf '1000.00 2000.00\n' >"$TMP/uptime"
if run_install terminal "$future" 900; then
    bad "install mutated after the monotonic deadline despite a future UTC deadline"
else
    ok "install refuses after the monotonic deadline (backward wall-clock step)"
fi
if grep -q "^$TERM:" "$TMP/rules"; then
    bad "the backdated-clock refusal still mutated the RPDB"
else
    ok "the monotonic refusal left the RPDB unchanged"
fi

# The forward-wall-clock case (UTC expired, monotonic still open) is also
# refused: the UTC check is a fail-closed secondary bound, not a second window.
reset_state
fresh_rundir
printf '1000.00 2000.00\n' >"$TMP/uptime"
if run_install terminal "$(( $(date -u +%s) - 10 ))" 2000; then
    bad "install mutated with an expired UTC deadline and an open monotonic deadline"
else
    ok "install retains the UTC fail-closed bound (forward wall-clock step)"
fi

# A monotonic deadline that cannot be read is a refusal, never a UTC fallback.
reset_state
fresh_rundir
if SADR_UPTIME_FILE="$TMP/no-such-uptime" run_install terminal "$future" 2000; then
    bad "install mutated with an unreadable monotonic clock"
else
    ok "install refuses when the monotonic clock is unreadable"
fi

# The normal path still admits while both deadlines are open.
reset_state
fresh_rundir
printf '1000.00 2000.00\n' >"$TMP/uptime"
if run_install terminal "$future" 2000 && grep -q "^$TERM:" "$TMP/rules"; then
    ok "install admits while the monotonic and UTC deadlines are open"
else
    bad "install refused a valid monotonic admission"
fi

reset_state
fresh_rundir
: >"$RUNDIR/closed"
if run_install terminal "$future"; then
    bad "install mutated after the cleanup boundary"
else
    ok "install refuses mutation after the cleanup boundary"
fi

# ---- cleanup ---------------------------------------------------------------
reset_state
fresh_rundir
run_install terminal "$future"
run_install guard "$future"
run_install unicast "$future"
run_install lookup "$future"
if run_cleanup; then ok "cleanup removes a fully installed set"; else bad "cleanup failed on a full set"; fi
if [ -s "$TMP/rules" ] && [ -z "$(awk -F'\t' -v a="$LOOKUP:" -v b="$TERM:" '$1 == a || $1 == b' "$TMP/rules")" ]; then
    ok "cleanup deleted both owned rules and left the foreign rule"
else
    bad "cleanup rules state: $(cat "$TMP/rules")"
fi
if [ ! -s "$TMP/routes" ]; then
    ok "cleanup deleted the owned routes"
else
    bad "cleanup routes state: $(cat "$TMP/routes")"
fi

# idempotent
if run_cleanup; then ok "cleanup is idempotent when everything is absent"; else bad "cleanup failed when absent"; fi

# foreign rule at the owned priority is refused and preserved
reset_state
fresh_rundir
printf '%s:\tfrom 2001:db8:9::dead unreachable\n' "$TERM" >>"$TMP/rules"
if run_cleanup; then
    bad "cleanup reported success while a foreign rule was refused"
else
    ok "cleanup reports failure when it refuses a foreign rule"
fi
if grep -q "from 2001:db8:9::dead unreachable" "$TMP/rules"; then
    ok "cleanup preserves the foreign rule at the owned priority"
else
    bad "cleanup deleted the foreign rule"
fi

# foreign route at the owned prefix is refused and preserved
reset_state
fresh_rundir
printf '%s via 2001:db8:1::77 dev other metric 1024 pref medium\n' "$DEST" >>"$TMP/routes"
if run_cleanup; then
    bad "cleanup reported success while a foreign route was refused"
else
    ok "cleanup reports failure when it refuses a foreign route"
fi
if grep -q "$DEST" "$TMP/routes"; then
    ok "cleanup preserves the foreign route at the owned prefix"
else
    bad "cleanup deleted the foreign route"
fi

# a foreign unreachable default (wrong metric) is refused and preserved
reset_state
fresh_rundir
printf 'unreachable default metric 1024\n' >>"$TMP/routes"
if run_cleanup; then
    bad "cleanup reported success while a foreign table guard was refused"
else
    ok "cleanup reports failure when it refuses a foreign table guard"
fi
if grep -qx 'unreachable default metric 1024' "$TMP/routes"; then
    ok "cleanup preserves the foreign unreachable default"
else
    bad "cleanup deleted the foreign unreachable default"
fi

# unreadable tables are a failure, not "absent"
reset_state
fresh_rundir
FAKE_RULE_SHOW_MODE=fail
export FAKE_RULE_SHOW_MODE
if run_cleanup; then
    bad "cleanup treated an unreadable rule table as absent"
else
    ok "cleanup treats an unreadable rule table as a failure"
fi
unset FAKE_RULE_SHOW_MODE

# no blanket flush: unrelated rules and routes in the same table survive
reset_state
fresh_rundir
printf '%s:\tfrom all lookup main\n' 32766 >>"$TMP/rules"
printf '2001:db8:7::1/128 dev vxlan9 metric 1024 proto 194 pref medium\n' >>"$TMP/routes"
run_install terminal "$future"
run_install guard "$future"
run_install unicast "$future"
run_install lookup "$future"
run_cleanup || true
if grep -qx '32766:	from all lookup main' "$TMP/rules" &&
    grep -qx '2001:db8:7::1/128 dev vxlan9 metric 1024 proto 194 pref medium' "$TMP/routes"; then
    ok "cleanup never flushes unrelated rules or routes"
else
    bad "cleanup flushed unrelated state: rules=$(cat "$TMP/rules") routes=$(cat "$TMP/routes")"
fi

# ---- interruption safety ----------------------------------------------------
# Interrupt after each individual mutation (by restoring a snapshot taken at
# that point), then run cleanup: everything owned must still be gone.
for stop_after in 1 2 3 4; do
    reset_state
    fresh_rundir
    n=0
    for step in terminal guard unicast lookup; do
        run_install "$step" "$future"
        n=$((n + 1))
        [ "$n" -ge "$stop_after" ] && break
    done
    if run_cleanup; then
        if awk -F'\t' -v a="$LOOKUP:" -v b="$TERM:" '$1 == a || $1 == b' "$TMP/rules" | grep -q .; then
            bad "cleanup after interruption at step $stop_after left an owned rule"
        elif grep -q "^$DEST \|^unreachable default" "$TMP/routes"; then
            bad "cleanup after interruption at step $stop_after left an owned route"
        else
            ok "cleanup completes after an interruption at mutation $stop_after"
        fi
    else
        bad "cleanup failed after an interruption at mutation $stop_after"
    fi
done

# ---- the terminal guard is never removed while the provider lookup remains ---
# This is the headline safety property of the staged sequence: if the lookup
# cannot be deleted (foreign rule at the owned priority), the terminal rule must
# survive, or a lookup selecting the provider table would be left unprotected.
reset_state
fresh_rundir
run_install terminal "$future"
run_install guard "$future"
run_install unicast "$future"
printf '%s:\tfrom 2001:db8:9::dead unreachable\n' "$LOOKUP" >>"$TMP/rules"
lookup_was_foreign=1
if run_cleanup; then
    bad "cleanup reported success while the lookup rule could not be deleted"
else
    ok "cleanup reports failure when the lookup rule cannot be deleted"
fi
if awk -F'\t' -v t="$TERM:" '$1 == t' "$TMP/rules" | grep -q .; then
    ok "cleanup retains the terminal guard while the provider lookup remains"
else
    bad "cleanup removed the terminal guard while the provider lookup remained"
fi
if grep -q "from 2001:db8:9::dead unreachable" "$TMP/rules"; then
    ok "cleanup preserves the foreign lookup rule that blocked the deletion"
else
    bad "cleanup deleted the foreign lookup rule"
fi
: "$lookup_was_foreign"

# ---- single-object withdrawal leaves the install window open -----------------
# Stages C and D withdraw one route each and stage E must still be able to
# install. If --step closed the window, every authorized run would fail at E.
reset_state
fresh_rundir
run_install terminal "$future"
run_install guard "$future"
run_install unicast "$future"
run_install lookup "$future"
step_ok=1
FAKE_RULES="$TMP/rules" FAKE_ROUTES="$TMP/routes" SADR_IP_BIN="$TMP/fake-ip" \
    bash "$ROOT/qualification/adapters/r2-cleanup.sh" --step unicast \
    "$SEL" "$LOOKUP" "$TERM" "$TABLE" "$DEST" "$VIA" "$DEV" "$TMP/log" "$RUNDIR" || step_ok=0
if [ "$step_ok" -eq 1 ] && [ ! -e "$RUNDIR/closed" ]; then
    ok "--step withdrawal removes one object without closing the install window"
else
    bad "--step withdrawal closed the install window (stage E would fail)"
fi
if grep -q "^$DEST " "$TMP/routes"; then
    bad "--step unicast left the owned unicast route installed"
else
    ok "--step unicast removed exactly the owned unicast route"
fi
if awk -F'\t' -v a="$LOOKUP:" -v b="$TERM:" '$1 == a || $1 == b' "$TMP/rules" | grep -q . &&
    grep -qx 'unreachable default metric 4096 proto 194' "$TMP/routes"; then
    ok "--step unicast retained the lookup rule, the terminal rule and the table guard"
else
    bad "--step unicast disturbed the other owned objects"
fi
if run_install unicast "$future"; then
    ok "the install window remains open after a --step withdrawal (stage E can restore)"
else
    bad "install refused after a --step withdrawal; stage E cannot restore"
fi

# ---- positive absence verification (RI-1) -----------------------------------
reset_state
if run_verify; then ok "verification accepts a clean owned state"; else bad "verification rejected a clean owned state"; fi

reset_state
printf '21030:\tfrom %s lookup %s\n' "$SEL" "$TABLE" >>"$TMP/rules"
rc=0; run_verify || rc=$?
if [ "$rc" -eq 1 ]; then ok "verification reports a present owned lookup"; else bad "verification rc=$rc for a present owned lookup"; fi

reset_state
printf '21031:\tfrom %s unreachable\n' "$SEL" >>"$TMP/rules"
rc=0; run_verify || rc=$?
if [ "$rc" -eq 1 ]; then ok "verification reports a present owned terminal rule"; else bad "verification rc=$rc for a present terminal rule"; fi

reset_state
printf '%s via %s dev %s proto 194 metric 1024 pref medium\n' "${DEST%/128}" "$VIA" "$DEV" >>"$TMP/routes"
rc=0; run_verify || rc=$?
if [ "$rc" -eq 1 ]; then ok "verification reports a present owned unicast route"; else bad "verification rc=$rc for a present unicast route"; fi

reset_state
printf 'unreachable default dev lo proto 194 metric 4096 error -148 pref medium\n' >>"$TMP/routes"
rc=0; run_verify || rc=$?
if [ "$rc" -eq 1 ]; then ok "verification reports a present owned table guard"; else bad "verification rc=$rc for a present table guard"; fi

reset_state
printf '21030:\tfrom %s unreachable\n' "$SEL" >>"$TMP/rules"
rc=0; run_verify || rc=$?
if [ "$rc" -eq 3 ]; then ok "verification refuses a foreign rule at the owned priority"; else bad "verification rc=$rc for a foreign rule"; fi

reset_state
printf '%s via fd42::9 dev %s proto 194 metric 1024 pref medium\n' "${DEST%/128}" "$DEV" >>"$TMP/routes"
rc=0; run_verify || rc=$?
if [ "$rc" -eq 3 ]; then ok "verification refuses a foreign route at the owned prefix"; else bad "verification rc=$rc for a foreign route"; fi

reset_state
rc=0; FAKE_RULE_SHOW_MODE=fail run_verify || rc=$?
if [ "$rc" -eq 5 ]; then ok "verification treats an unreadable rule table as untrusted"; else bad "verification rc=$rc for an unreadable rule table"; fi

reset_state
rc=0; FAKE_RULE_SHOW_MODE=garbage run_verify || rc=$?
if [ "$rc" -eq 5 ]; then ok "verification treats malformed rule output as untrusted"; else bad "verification rc=$rc for malformed rule output"; fi

reset_state
rc=0; FAKE_ROUTE_SHOW_MODE=fail run_verify || rc=$?
if [ "$rc" -eq 5 ]; then ok "verification treats an unreadable route table as untrusted"; else bad "verification rc=$rc for an unreadable route table"; fi

reset_state
rc=0; FAKE_ROUTE_SHOW_MODE=missing run_verify || rc=$?
if [ "$rc" -eq 0 ]; then ok "verification treats a missing FIB table as empty"; else bad "verification rc=$rc for a missing FIB table"; fi

reset_state
rc=0; FAKE_ROUTE_SHOW_MODE=garbage run_verify || rc=$?
if [ "$rc" -eq 5 ]; then ok "verification treats malformed route output as untrusted"; else bad "verification rc=$rc for malformed route output"; fi

# ---- behavioral model of the rsudo privilege scope ---------------------------
# Models `ssh host "sudo -n <cmd>"`: sudo elevates only the first command; the
# rest of an && chain runs unprivileged. The Phase VI-F deploy did exactly
# this: the install succeeded, then the chained sha256sum ran as ubnt against
# the root-only runtime directory. The fixed form runs the whole chain in one
# privileged sh -c.
privdir="$TMP/privdir"
privbin="$TMP/privbin"
rm -rf "$privdir" "$privbin"
mkdir -p "$privdir" "$privbin"
chmod 700 "$privdir"
cat >"$privbin/install" <<'EOF'
#!/bin/bash
[ "${PRIV:-0}" = 1 ] || { echo "install: permission denied" >&2; exit 1; }
src=${@: -2:1}; dst=${@: -1}
cp "$src" "$dst"
EOF
cat >"$privbin/sha256sum" <<'EOF'
#!/bin/bash
[ "${PRIV:-0}" = 1 ] || { echo "sha256sum: cannot open: Permission denied" >&2; exit 1; }
exec /usr/bin/sha256sum "$@"
EOF
chmod +x "$privbin/install" "$privbin/sha256sum"
remote_like() { # emulate the remote shell of: ssh host "$1"
    PATH="$privbin:$PATH" REMOTE_CMD="$1" bash -c '
        sudo() { if [ "${1:-}" = "-n" ]; then shift; fi; PRIV=1 "$@"; }
        eval "$REMOTE_CMD"
    '
}
staging_old="$TMP/staging-old.sh"
printf '#!/bin/sh\ntrue\n' >"$staging_old"
if remote_like "sudo -n install -m 0755 -o root -g root '$staging_old' '$privdir/installed-old.sh' && rm -f '$staging_old' && sha256sum '$privdir/installed-old.sh'" >/dev/null 2>&1; then
    bad "the old compound install/hash chain unexpectedly succeeded"
else
    ok "the old compound install/hash chain fails without a privileged shell"
fi
staging_new="$TMP/staging-new.sh"
printf '#!/bin/sh\ntrue\n' >"$staging_new"
if remote_like "sudo -n sh -c 'install -m 0755 -o root -g root \"$staging_new\" \"$privdir/installed-new.sh\" && rm -f \"$staging_new\" && sha256sum \"$privdir/installed-new.sh\"'" >/dev/null 2>&1; then
    ok "the single privileged shell installs and hashes the file"
else
    bad "the single privileged shell did not install/hash the file"
fi

# ---- cleanup accepts the target's actual route rendering ---------------------
# The target renders the table guard with `dev lo` and `error -148`, and the
# host route bare. The cleanup must still delete both exact objects and leave
# the protected rule untouched.
reset_state
fresh_rundir
printf '%s via %s dev %s proto 194 metric 1024 pref medium\n' "${DEST%/128}" "$VIA" "$DEV" >>"$TMP/routes"
printf 'unreachable default dev lo proto 194 metric 4096 error -148 pref medium\n' >>"$TMP/routes"
if run_cleanup; then
    if [ ! -s "$TMP/routes" ] && awk -F'\t' -v t="10410:" '$1 == t' "$TMP/rules" | grep -q .; then
        ok "cleanup removes the target-rendered guard and bare host route, keeping the protected rule"
    else
        bad "cleanup left target-rendered objects or removed the protected rule"
    fi
else
    bad "cleanup refused the target-rendered guard/host route"
fi

# ---- recovery state is initialized and centralized --------------------------
# The multiple RULE_ABSENT branches are replaced by one state machine; the
# Phase VI-G false pass cannot recur through an uninitialized variable.
if grep -Fq 'RULE_ABSENT=0' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'RECOVERY_STATE=idle' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'recovery_run || rrc=' "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "the recovery state is initialized and the teardown uses the state machine"
else
    bad "the recovery state is not initialized/centralized"
fi

# ---- stage B activates the lookup before the source-specific route-get -------
stage_b_body=$(awk '/^stage_b\(\)/{f=1} f{print} f && /^}/{exit}' "$ROOT/qualification/adapters/r2-canary.sh")
lookup_line=$(printf '%s\n' "$stage_b_body" | grep -n 'install_step lookup' | head -1 | cut -d: -f1 || true)
route_line=$(printf '%s\n' "$stage_b_body" | grep -n 'ROUTEGET_NOW.* via ' | head -1 | cut -d: -f1 || true)
if [ -n "$lookup_line" ] && [ -n "$route_line" ] && [ "$lookup_line" -lt "$route_line" ]; then
    ok "the stage B lookup is active before the source-specific route-get"
else
    bad "stage B checks the source-specific route-get before activating the lookup"
fi
terminal_line=$(printf '%s\n' "$stage_b_body" | grep -n 'terminal rule not retained after the lookup activation' | head -1 | cut -d: -f1 || true)
if [ -n "$lookup_line" ] && [ -n "$terminal_line" ] && [ "$lookup_line" -lt "$terminal_line" ]; then
    ok "the terminal rule is re-asserted after the lookup activation"
else
    bad "the terminal rule is not re-asserted after the lookup activation"
fi

# ---- transfer must install and hash in one privileged shell ------------------
# rsudo() prefixes only the first command with sudo. A bare install && rm &&
# sha256sum chain therefore ran the hash read as the unprivileged user and
# failed on the root-only 0700 runtime directory (the Phase VI-F deploy
# failure). The whole chain must be one `sh -c` under the single sudo.
# This structural tripwire also pins the exact adapter text; the behavioral
# model above exercises the privilege scope itself.
if grep -Fq "rsudo_err \"sh -c 'install" "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "transfer installs and hashes inside one privileged shell"
else
    bad "transfer hash read is not inside the privileged shell (rsudo sudo scope)"
fi

# ---- split schedule: cutoff, watchdog, absence deadline, final boundary ------
# The 240 s authorization must fit: normal sequence + margin <= mutation cutoff,
# watchdog start + recovery budget <= absence deadline, and absence + teardown
# reserve <= 240 s. The watchdog offset is anchored on WATCHDOG_UPTIME, not on
# the absence deadline. UTC is retained for audit.
# shellcheck disable=SC2016 # these are literal shell patterns being matched
if grep -Fq 'BOUNDARY_UPTIME=$(device_mono)' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'DEADLINE_UPTIME=$((BOUNDARY_UPTIME + DEADLINE))' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'CUTOFF_EPOCH=$((BOUNDARY_EPOCH + MUTATION_CUTOFF))' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'WATCHDOG_UPTIME=$((BOUNDARY_UPTIME + WATCHDOG_START))' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'left=$((WATCHDOG_UPTIME - now_mono - 2))' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq '[ $((WATCHDOG_START + RECOVERY_BUDGET)) -le "$ABSENCE_DEADLINE" ]' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq '[ $((ABSENCE_DEADLINE + TEARDOWN_RESERVE)) -le "$MAXDUR" ]' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq "'\$CUTOFF_EPOCH' '\$RUNDIR' '\$CUTOFF_UPTIME'" "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'final_boundary_check' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'monotonic clock moved backwards' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'utc-after-monotonic-reset' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq '[ "$late_by" -gt 0 ] || late_by=1' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq -- '--on-active=$left' "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "the split R2 schedule is anchored on the monotonic watchdog start"
else
    bad "the split R2 schedule or watchdog anchoring is missing"
fi

# ---- one disarm transition and an explicit RECOVERY_FAILED --------------------
if [ "$(grep -c 'systemctl stop sadr-r2-cleanup.timer' "$ROOT/qualification/adapters/r2-canary.sh")" -eq 1 ] &&
    [ "$(grep -c 'safe_runtime_dir_remove' "$ROOT/qualification/adapters/r2-canary.sh")" -eq 2 ] &&
    grep -Fq 'RECOVERY_FAILED' "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "recovery has a single disarm transition and an explicit RECOVERY_FAILED"
else
    bad "recovery disarm is not consolidated or RECOVERY_FAILED is missing"
fi

# ---- the recovery verdict requires both verifiers ----------------------------
# A single passing verifier used to be enough: a failed or unavailable
# independent check then disarmed the watchdog and removed the runtime directory
# (the I-4 shape). Both must pass.
# shellcheck disable=SC2016 # literal shell pattern being matched
if grep -Fq 'if [ "$vrc" -ne 0 ] || [ "$irc" -ne 0 ]; then' "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "the recovery verdict requires both the device-local and independent verifiers"
else
    bad "recovery accepts a single passing verifier"
fi
# shellcheck disable=SC2016 # literal shell pattern being matched
if grep -Fq 'bash "$verifier" "--$mode" "$SELECTOR" "$LOOKUP_PREF" "$TERMINAL_PREF" "$TABLE" "$DEST"' \
    "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "the independent verifier is called with the adapter's own envelope"
else
    bad "the independent verifier is not given the adapter's envelope"
fi

# ---- the independent verifier checks the envelope it is given -----------------
# A hard-coded envelope silently verifies the wrong objects once the controller
# /64 differs from the recorded one, and returns a false PASS.
mkdir -p "$TMP/sshbin"
cat >"$TMP/sshbin/ssh" <<'EOF'
#!/bin/bash
: >"$CAPTURE_ARGS"
: >"$CAPTURE_STDIN"
for a in "$@"; do printf '%s
' "$a" >>"$CAPTURE_ARGS"; done
cat >"$CAPTURE_STDIN"
exit 0
EOF
chmod +x "$TMP/sshbin/ssh"
CAPTURE_ARGS="$TMP/vargs" CAPTURE_STDIN="$TMP/vstdin" \
    PATH="$TMP/sshbin:$PATH" SADR_QUAL_ROUTER=ubnt@test SADR_QUAL_SSH_KEY=k \
    SADR_QUAL_KNOWN_HOSTS=kh \
    bash "$ROOT/qualification/adapters/r2-verify-clean.sh" --owned \
    fd42:beef::7 21044 21045 10177 fd42:beef::a2 >/dev/null 2>&1 || true
if grep -q "SELECTOR='fd42:beef::7'" "$TMP/vargs" &&
    grep -q "LOOKUP_PREF='21044'" "$TMP/vargs" &&
    grep -q "TERMINAL_PREF='21045'" "$TMP/vargs" &&
    grep -q "TABLE='10177'" "$TMP/vargs" &&
    grep -q "DEST='fd42:beef::a2'" "$TMP/vargs" &&
    grep -Fq 'DEST_NET=' "$TMP/vstdin"; then
    ok "the independent verifier uses the envelope it is given"
else
    bad "the independent verifier ignores the envelope it is given"
fi
rc=0
PATH="$TMP/sshbin:$PATH" SADR_QUAL_ROUTER=ubnt@test SADR_QUAL_SSH_KEY=k \
    SADR_QUAL_KNOWN_HOSTS=kh \
    bash "$ROOT/qualification/adapters/r2-verify-clean.sh" --owned \
    'x;rm -rf /' 21030 21031 10001 fd42:900::a2 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
    ok "the independent verifier rejects an invalid envelope parameter"
else
    bad "the independent verifier accepted an invalid envelope parameter (rc=$rc)"
fi

# ---- a route-get transport failure is not a terminal verdict ----------------
# `ip route get` exits 2 for an unreachable route. Any other status (255 from a
# dead SSH) must be treated as an unreadable state; its text must never be
# parsed as "unreachable", or RI-1 would be violated in the verification path.
# shellcheck disable=SC2016 # literal shell patterns being matched
if grep -Fq 'terminal-guarded lookup read failed (rc=$grc)' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'terminal rejection read failed (rc=$rrc)' "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "a route-get transport failure is not read as a terminal verdict"
else
    bad "a route-get transport failure can be read as a terminal verdict"
fi

# ---- the runtime-directory guard requires exact identity --------------------
# A prefix match accepted "sadr-r2-1-2/../evil" and friends; the reviewed guard
# requires the exact directory shape directly under the approved root.
guard_ok=1
for bad in "/run/sadr-r2-1-2/../evil" "/run/other/sadr-r2-1-2" "/run/sadr-r2-1-2x" \
    "/run/sadr-r2-1" "/tmp/sadr-r2-1-2"; do
    rc=0
    SADR_RUN_ROOT=/run bash "$ROOT/qualification/adapters/r2-cleanup.sh" --runtime-dir "$bad" \
        >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { guard_ok=0; echo "  accepted or mis-rejected: $bad (rc=$rc)" >&2; }
done
if [ "$guard_ok" -eq 1 ]; then
    ok "the runtime-directory guard requires exact identity under the approved root"
else
    bad "the runtime-directory guard accepts an inexact path"
fi

# ---- a capture read failure is not a zero-packet observation ----------------
# shellcheck disable=SC2016 # literal shell patterns being matched
if grep -Fq 'pcap_read()' "$ROOT/qualification/adapters/r2-canary.sh" &&
    grep -Fq 'CAPTURE_ERROR' "$ROOT/qualification/adapters/r2-canary.sh" &&
    ! grep -Fq 'tcpdump -nn -r "$OUT/$1.pcap" 2>/dev/null | grep -c "$2" || true' \
        "$ROOT/qualification/adapters/r2-canary.sh"; then
    ok "a failed capture read is a qualification failure, not a zero count"
else
    bad "capture reads can still be converted into a zero count"
fi

echo "r2 tests: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
