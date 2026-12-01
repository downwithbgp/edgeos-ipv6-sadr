#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# shellcheck disable=SC2015 # test assertions intentionally use A && ok || bad
# Off-device tests for the R3 device-local install/cleanup scripts.
#
# A stateful fake `ip` emulates the RPDB and both route tables so the exact
# two-table deletion, foreign-state refusal, no-flush, terminal-last and
# interruption-safety properties can be exercised without a router.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP="${TMPDIR:-/tmp}/sadr-r3-test.$$"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP" "$TMP/runroot"

SEL=fd42:901::a1
IPREF=21029
PPREF=21030
TPREF=21031
ITABLE=10000
PTABLE=10001
IDEST=fd42:900::a2/128
COVER=fd42:900::/64
PVIA=fd42:900::a4
DEV=vxlan900
RUNROOT="$TMP/runroot"
RUNDIR="$RUNROOT/sadr-r3-100-200"

# Stateful fake `ip`: RPDB rules in $FAKE_RULES, per-table routes in
# $FAKE_ROUTES_DIR/<table>. Every mutation is a real file edit; the scripts see
# ordinary command exit statuses.
cat >"$TMP/fake-ip" <<'EOF'
#!/bin/bash
set -u
rules=${FAKE_RULES:?}
rdir=${FAKE_ROUTES_DIR:?}
mkdir -p "$rdir"
table_file() { printf '%s/%s' "$rdir" "$1"; }
show_table() {
    local t=$1 f
    f=$(table_file "$t")
    case "${FAKE_ROUTE_SHOW_MODE:-ok}" in
        fail) exit 2 ;;
        garbage) echo 'this is not a route'; exit 0 ;;
        missing) case "$t" in
            10000|10001) echo 'Error: ipv6: FIB table does not exist.'; echo 'Dump terminated'; exit 2 ;;
        esac ;;
    esac
    [ -f "$f" ] || { echo 'Error: ipv6: FIB table does not exist.'; echo 'Dump terminated'; exit 2; }
    cat "$f"
}
append_route() { # table line
    local f; f=$(table_file "$1"); shift
    if [ "${FAKE_STRIP_PROTO:-0}" = 1 ]; then
        printf '%s\n' "$*" | sed 's/ proto 194//' >>"$f"
    else
        printf '%s\n' "$*" >>"$f"
    fi
}
del_route_exact() { # table exact-line
    local t=$1 line=$2 f
    f=$(table_file "$t")
    [ -f "$f" ] || return 0
    awk -v x="$line" '$0 != x' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}

case "$*" in
  "-6 rule show")
    [ "${FAKE_RULE_SHOW_MODE:-ok}" = ok ] || { [ "${FAKE_RULE_SHOW_MODE:-}" = garbage ] && echo 'not a rule' && exit 0; exit 2; }
    cat "$rules" 2>/dev/null || true
    ;;
  "-6 rule add from "*" unreachable pref "*)
    [ "${FAKE_ADD_MODE:-ok}" = ok ] || exit 2
    pref=${*: -1}; sel=$5
    printf '%s:\tfrom %s unreachable\n' "$pref" "$sel" >>"$rules"
    ;;
  "-6 rule add from "*" lookup "*" pref "*)
    [ "${FAKE_ADD_MODE:-ok}" = ok ] || exit 2
    pref=${*: -1}; sel=$5; tbl=$7
    printf '%s:\tfrom %s lookup %s\n' "$pref" "$sel" "$tbl" >>"$rules"
    ;;
  "-6 rule del from "*" unreachable pref "*)
    [ "${FAKE_DEL_FAIL:-}" = terminal ] && exit 2
    pref=${*: -1}
    awk -F'\t' -v p="$pref:" '$1 != p' "$rules" >"$rules.tmp" && mv "$rules.tmp" "$rules"
    ;;
  "-6 rule del from "*" lookup "*" pref "*)
    [ "${FAKE_DEL_FAIL:-}" = internal-lookup ] && case "$*" in *"lookup 10000"*) exit 2 ;; esac
    pref=${*: -1}
    awk -F'\t' -v p="$pref:" '$1 != p' "$rules" >"$rules.tmp" && mv "$rules.tmp" "$rules"
    ;;
  "-6 route show table all")
    for f in "$rdir"/*; do [ -f "$f" ] && cat "$f"; done
    ;;
  "-6 route show table "*)
    show_table "${*: -1}"
    ;;
  "-6 route add unreachable default metric 4096 proto 194 table "*)
    [ "${FAKE_ADD_MODE:-ok}" = ok ] || exit 2
    append_route "${*: -1}" 'unreachable default metric 4096 proto 194'
    ;;
  "-6 route add unreachable "*" metric 4096 proto 194 table "*)
    [ "${FAKE_ADD_MODE:-ok}" = ok ] || exit 2
    append_route "${*: -1}" "unreachable $5 metric 4096 proto 194"
    ;;
  "-6 route add "*" via "*" dev "*" metric 1024 proto 194 table "*)
    [ "${FAKE_ADD_MODE:-ok}" = ok ] || exit 2
    append_route "${*: -1}" "$4 via $6 dev $8 metric 1024 proto 194"
    ;;
  "-6 route add "*" dev "*" metric 1024 proto 194 table "*)
    [ "${FAKE_ADD_MODE:-ok}" = ok ] || exit 2
    append_route "${*: -1}" "$4 dev $6 metric 1024 proto 194"
    ;;
  "-6 route del unreachable default "*)
    [ "${FAKE_DEL_FAIL:-}" = provider-default ] && exit 2
    t=${*: -1}; del_route_exact "$t" 'unreachable default metric 4096 proto 194'
    ;;
  "-6 route del unreachable "*" table "*)
    t=${*: -1}; del_route_exact "$t" "unreachable $5 metric 4096 proto 194"
    ;;
  "-6 route del "*" table "*)
    [ "${FAKE_DEL_FAIL:-}" = internal-unicast ] && case "$*" in *"fd42:900::a2/128"*"table 10000"*) exit 2 ;; esac
    t=${*: -1}; pfx=$4
    f=$(table_file "$t")
    [ -f "$f" ] || exit 0
    awk -v p="$pfx" '{ q=$1; if (q != p) print }' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
    ;;
  *)
    exit 9
    ;;
esac
EOF
chmod +x "$TMP/fake-ip"

pass=0
fail=0
ok() { echo "PASS: r3: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: r3: $*" >&2; fail=$((fail + 1)); }

reset_state() {
    : >"$TMP/rules"
    rm -rf "$TMP/routes"; mkdir -p "$TMP/routes"
    : >"$TMP/routes/10000"
    : >"$TMP/routes/10001"
    printf 'blackhole 2001:db8:13::/64\nblackhole 2001:db8:14::/64\n' >"$TMP/routes/41913"
    {
        printf '10410:\tfrom all lookup main suppress_prefixlength 0\n'
        printf '10411:\tfrom all lookup main\n'
        printf '10412:\tfrom all lookup main\n'
        printf '10413:\tfrom all lookup main\n'
        printf '10414:\tfrom all lookup main\n'
        printf '32766:\tfrom all lookup main\n'
    } >>"$TMP/rules"
    rm -rf "$RUNDIR"; mkdir -p "$RUNDIR"
}

env_common() {
    FAKE_RULES="$TMP/rules" FAKE_ROUTES_DIR="$TMP/routes" \
        SADR_IP_BIN="$TMP/fake-ip" SADR_RUN_ROOT="$RUNROOT" \
        SADR_UPTIME_FILE="${SADR_UPTIME_FILE:-$TMP/uptime}" "$@"
}

run_install() { # step deadline [uptime]
    env_common bash "$ROOT/qualification/adapters/r3-install.sh" "$1" "$SEL" \
        "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$DEV" "$DEV" \
        "$2" "$RUNDIR" "${3:-0}"
}
run_cleanup() {
    env_common bash "$ROOT/qualification/adapters/r3-cleanup.sh" "$SEL" \
        "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$DEV" "$DEV" \
        "$TMP/cleanup.log" "$RUNDIR"
}
run_step() { # step
    env_common bash "$ROOT/qualification/adapters/r3-cleanup.sh" --step "$1" "$SEL" \
        "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$DEV" "$DEV" \
        "$TMP/cleanup.log" "$RUNDIR"
}
run_verify() {
    env_common bash "$ROOT/qualification/adapters/r3-cleanup.sh" --verify "$SEL" \
        "$IPREF" "$PPREF" "$TPREF" "$ITABLE" "$PTABLE" "$IDEST" "$COVER" "$PVIA" "$DEV" "$DEV" \
        "$TMP/cleanup.log" "$RUNDIR"
}
install_all() {
    local step
    for step in terminal provider-default provider-unicast provider-lookup \
        provider-internal-guard internal-guard internal-unicast internal-lookup; do
        run_install "$step" "$future" || return 1
    done
}
rules_contain() { grep -Fqx "$1" "$TMP/rules"; }
route_contains() { grep -Fqx "$1" "$TMP/routes/$2"; }

future=$(( $(date -u +%s) + 300 ))
printf '1000.00 2000.00\n' >"$TMP/uptime"

# ---- installation -----------------------------------------------------------
reset_state
if install_all; then
    ok "all eight R3 install steps succeed"
else
    bad "install sequence failed"
fi
if rules_contain "$(printf '21029:\tfrom %s lookup 10000' "$SEL")" &&
    rules_contain "$(printf '21030:\tfrom %s lookup 10001' "$SEL")" &&
    rules_contain "$(printf '21031:\tfrom %s unreachable' "$SEL")"; then
    ok "install adds the exact internal, provider and terminal rules"
else
    bad "rules after install: $(cat "$TMP/rules")"
fi
if route_contains "$IDEST dev vxlan900 metric 1024 proto 194" 10000 &&
    route_contains "unreachable $IDEST metric 4096 proto 194" 10000 &&
    route_contains "$COVER via $PVIA dev vxlan900 metric 1024 proto 194" 10001 &&
    route_contains "unreachable $IDEST metric 4096 proto 194" 10001 &&
    route_contains "unreachable default metric 4096 proto 194" 10001; then
    ok "install adds both table routes and both internal-prefix guards with proto 194"
else
    bad "routes after install: 10000=$(cat "$TMP/routes/10000") 10001=$(cat "$TMP/routes/10001")"
fi
if grep -q '^10410:	from all lookup main suppress_prefixlength 0$' "$TMP/rules"; then
    ok "install preserves the protected foreign rule"
else
    bad "install disturbed the protected rule"
fi

# proto 194 must be verified, not assumed.
reset_state
if FAKE_STRIP_PROTO=1 run_install internal-unicast "$future"; then
    bad "installer accepted a route without proto 194"
else
    rc=$?
    [ "$rc" -eq 7 ] && ok "installer rejects a target that drops proto 194 (rc=7)" ||
        bad "proto-strip install returned rc=$rc (want 7)"
fi

# Foreign rule at the owned priority is refused and preserved.
reset_state
printf '21029:\tfrom fd42:9f::9 unreachable\n' >>"$TMP/rules"
if run_install internal-lookup "$future"; then
    bad "installer accepted a foreign rule at 21029"
else
    rc=$?
    [ "$rc" -eq 3 ] && ok "installer refuses a foreign rule at 21029 (rc=3)" ||
        bad "foreign-rule install returned rc=$rc (want 3)"
fi
grep -q 'fd42:9f::9' "$TMP/rules" && ok "foreign rule at 21029 is preserved" || bad "foreign rule was deleted"

# Foreign route at the internal destination is refused and preserved.
reset_state
printf '%s via fd42:900::ff dev vxlan900 metric 1024 proto 194\n' "$IDEST" >>"$TMP/routes/10000"
if run_install internal-unicast "$future"; then
    bad "installer accepted a foreign route at the internal destination"
else
    rc=$?
    [ "$rc" -eq 3 ] && ok "installer refuses a foreign route at I (rc=3)" ||
        bad "foreign-route install returned rc=$rc (want 3)"
fi
grep -q 'fd42:900::ff' "$TMP/routes/10000" && ok "foreign internal route is preserved" || bad "foreign internal route was deleted"

# Deadline and closed-window enforcement.
reset_state
past=$(( $(date -u +%s) - 5 ))
if run_install terminal "$past"; then bad "installer accepted an expired UTC deadline"; else
    rc=$?; [ "$rc" -eq 5 ] && ok "installer refuses an expired UTC deadline (rc=5)" ||
        bad "expired-deadline install returned rc=$rc (want 5)"
fi
[ -s "$TMP/rules" ] && ! grep -q '^21031:' "$TMP/rules" && ok "expired install added no object" || bad "expired install mutated state"
reset_state
: >"$RUNDIR/closed"
if run_install terminal "$future"; then bad "installer accepted a closed window"; else
    rc=$?; [ "$rc" -eq 4 ] && ok "installer refuses a closed mutation window (rc=4)" ||
        bad "closed-window install returned rc=$rc (want 4)"
fi
[ -s "$TMP/rules" ] && ! grep -q '^21031:' "$TMP/rules" && ok "closed-window install added no object" || bad "closed-window install mutated state"

# ---- monotonic admission: a wall-clock step cannot reopen the window -------
# Target uptime 1000; the monotonic deadline 900 is already expired while the
# UTC deadline is far in the future. This is the backward-wall-clock case.
reset_state
printf '1000.00 2000.00\n' >"$TMP/uptime"
if run_install terminal "$future" 900; then
    bad "installer mutated after the monotonic deadline despite a future UTC deadline"
else
    rc=$?
    [ "$rc" -eq 5 ] && ok "installer refuses after the monotonic deadline (backward wall-clock step)" ||
        bad "monotonic-refusal install returned rc=$rc (want 5)"
fi
! grep -q '^21031:' "$TMP/rules" && ok "the monotonic refusal left the RPDB unchanged" ||
    bad "the monotonic refusal still mutated the RPDB"

# The forward-wall-clock case (UTC expired, monotonic still open) is also
# refused: the UTC check is a fail-closed secondary bound, not a second window.
reset_state
printf '1000.00 2000.00\n' >"$TMP/uptime"
if run_install terminal "$past" 2000; then
    bad "installer mutated with an expired UTC deadline and an open monotonic deadline"
else
    rc=$?
    [ "$rc" -eq 5 ] && ok "installer retains the UTC fail-closed bound (forward wall-clock step)" ||
        bad "forward-clock install returned rc=$rc (want 5)"
fi

# A monotonic deadline that cannot be read is a refusal, never a UTC fallback.
reset_state
if SADR_UPTIME_FILE="$TMP/no-such-uptime" run_install terminal "$future" 2000; then
    bad "installer mutated with an unreadable monotonic clock"
else
    rc=$?
    [ "$rc" -eq 5 ] && ok "installer refuses when the monotonic clock is unreadable" ||
        bad "unreadable-clock install returned rc=$rc (want 5)"
fi

# The normal path still admits while both deadlines are open.
reset_state
printf '1000.00 2000.00\n' >"$TMP/uptime"
if run_install terminal "$future" 2000 && grep -q '^21031:' "$TMP/rules"; then
    ok "installer admits while the monotonic and UTC deadlines are open"
else
    bad "installer refused a valid monotonic admission"
fi

# ---- staged withdrawal ------------------------------------------------------
reset_state
install_all || bad "install_all for withdrawal failed"
if run_step internal-unicast; then
    if grep -q "^$IDEST dev" "$TMP/routes/10000"; then bad "internal unicast survived --step"; else
        ok "--step internal-unicast removes only the internal unicast route"
    fi
    route_contains "unreachable $IDEST metric 4096 proto 194" 10000 &&
        ok "--step internal-unicast retains the table-10000 guard" || bad "internal guard was lost"
    rules_contain "$(printf '21029:\tfrom %s lookup 10000' "$SEL")" &&
        ok "--step internal-unicast retains the internal lookup" || bad "internal lookup was lost"
else
    bad "internal-unicast withdrawal failed"
fi

# ---- full cleanup -----------------------------------------------------------
reset_state
install_all || bad "install_all for cleanup failed"
if run_cleanup; then
    ok "full cleanup exits 0"
else
    bad "full cleanup failed rc=$?"
fi
if [ -s "$TMP/rules" ] && \
    ! grep -qE '^(21029|21030|21031):' "$TMP/rules" && \
    grep -q '^10410:' "$TMP/rules"; then
    ok "full cleanup removes all three owned rules and preserves protected rules"
else
    bad "rules after cleanup: $(cat "$TMP/rules")"
fi
if [ ! -s "$TMP/routes/10000" ] && [ ! -s "$TMP/routes/10001" ]; then
    ok "full cleanup removes every owned route from both tables"
else
    bad "routes after cleanup: 10000=$(cat "$TMP/routes/10000") 10001=$(cat "$TMP/routes/10001")"
fi
if run_verify; then ok "post-cleanup verification passes"; else bad "post-cleanup verification failed rc=$?"; fi
if run_cleanup; then ok "full cleanup is idempotent"; else bad "second cleanup failed rc=$?"; fi

# Terminal-last: if the internal lookup cannot be deleted, the terminal stays.
reset_state
install_all || bad "install_all for terminal-last failed"
rc=0
FAKE_DEL_FAIL=internal-lookup run_cleanup || rc=$?
[ "$rc" -ne 0 ] && ok "cleanup reports failure when the internal lookup cannot be deleted" ||
    bad "cleanup returned 0 despite a failed lookup delete"
grep -q '^21031:' "$TMP/rules" && ok "cleanup retains the terminal rule while a lookup remains" ||
    bad "cleanup removed the terminal rule while a lookup remained"
grep -q '^21029:' "$TMP/rules" && ok "the undeletable internal lookup is retained" ||
    bad "the internal lookup vanished unexpectedly"

# A failed route deletion also retains the terminal protection: the lookups can
# be gone while an owned internal route remains.
reset_state
install_all || bad "install_all for failed-route-terminal test failed"
rc=0
FAKE_DEL_FAIL=internal-unicast run_cleanup || rc=$?
[ "$rc" -ne 0 ] && ok "cleanup reports failure when the internal unicast cannot be deleted" ||
    bad "cleanup returned 0 despite a failed internal-unicast delete"
grep -q '^21031:' "$TMP/rules" && ok "cleanup retains the terminal rule while an owned route remains" ||
    bad "cleanup removed the terminal rule while an owned route remained"
route_contains "$IDEST dev vxlan900 metric 1024 proto 194" 10000 &&
    ok "the undeletable internal unicast is retained" || bad "the internal unicast vanished unexpectedly"

# ---- verification failure modes --------------------------------------------
reset_state
install_all || bad "install_all for verification failed"
run_verify && bad "verification passed with owned state present" || {
    rc=$?; [ "$rc" -eq 1 ] && ok "verification reports present owned state (rc=1)" ||
        bad "verification returned rc=$rc with owned state (want 1)"
}
reset_state
printf '%s via fd42:900::ff dev vxlan900 metric 1024 proto 194\n' "$IDEST" >>"$TMP/routes/10000"
run_verify && bad "verification passed with a foreign route" || {
    rc=$?; [ "$rc" -eq 3 ] && ok "verification reports a foreign route (rc=3)" ||
        bad "verification returned rc=$rc with a foreign route (want 3)"
}
reset_state
FAKE_ROUTE_SHOW_MODE=fail run_verify && bad "verification passed with an unreadable table" || {
    rc=$?; [ "$rc" -eq 5 ] && ok "verification treats an unreadable table as untrusted (rc=5)" ||
        bad "verification returned rc=$rc with an unreadable table (want 5)"
}
reset_state
FAKE_ROUTE_SHOW_MODE=missing run_verify && ok "verification treats an unallocated table as empty" ||
    bad "verification failed on an unallocated table rc=$?"

echo "r3 tests: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
