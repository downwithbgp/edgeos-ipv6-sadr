#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Off-device tests for the R1 device-local cleanup script and the adapter plan.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP="${TMPDIR:-/tmp}/sadr-cleanup-test.$$"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP"

cat >"$TMP/fake-ip" <<'EOF'
#!/bin/bash
# Minimal `ip -6 rule show|del` emulator over $FAKE_STATE.
state=${FAKE_STATE:?}
case "$*" in
  "-6 rule show")
    if [ "${FAKE_SHOW_MODE:-ok}" = "fail" ]; then exit 2; fi
    cat "$state" 2>/dev/null
    ;;
  "-6 rule add from "*" unreachable pref "*)
    sel=$5; pref=$8
    if [ "${FAKE_ADD_MODE:-ok}" = "fail" ]; then exit 2; fi
    printf '%s:\tfrom %s unreachable\n' "$pref" "$sel" >>"$state"
    ;;
  "-6 rule del from "*" unreachable pref "*)
    pref=$8
    case "${FAKE_DEL_MODE:-ok}" in
      fail) exit 2 ;;
      race) awk -F'\t' -v p="$pref:" '$1 != p' "$state" >"$state.tmp" && mv "$state.tmp" "$state"; exit 2 ;;
      noop) exit 0 ;;
    esac
    before=$(wc -l <"$state")
    awk -F'\t' -v p="$pref:" '$1 != p' "$state" >"$state.tmp" && mv "$state.tmp" "$state"
    after=$(wc -l <"$state")
    [ "$before" -ne "$after" ] || exit 2
    ;;
  *) exit 9 ;;
esac
EOF
chmod +x "$TMP/fake-ip"

pass=0
fail=0
check() { # desc expected-rc expected-state state-lines [del-mode]
    local desc=$1 rc=$2 want=$3 lines=$4 mode=${5:-ok} got state
    printf '%b' "$lines" >"$TMP/state"
    : >"$TMP/log"
    set +e
    SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" FAKE_DEL_MODE="$mode" \
        bash "$ROOT/qualification/adapters/r1-cleanup.sh" fd42:901::a1 21031 "$TMP/log"
    got=$?
    set -e
    state=$(cat "$TMP/state")
    if [ "$got" -ne "$rc" ] || [ "$state" != "$want" ]; then
        echo "FAIL: $desc (rc=$got want=$rc state='$state')" >&2
        cat "$TMP/log" >&2 || true
        fail=$((fail + 1))
    else
        echo "PASS: cleanup: $desc"
        pass=$((pass + 1))
    fi
}

check "absent is success" 0 "" ""
check "exact rule is deleted" 0 "" "21031:\tfrom fd42:901::a1 unreachable\n"
check "foreign selector is refused" 3 "21031:	from fd42:999::a1 unreachable" "21031:\tfrom fd42:999::a1 unreachable\n"
check "foreign table rule is refused" 3 "21031:	from fd42:901::a1 lookup 41913" "21031:\tfrom fd42:901::a1 lookup 41913\n"
check "duplicate priority is refused" 3 "21031:	from fd42:901::a1 unreachable
21031:	from fd42:901::a1 unreachable" "21031:\tfrom fd42:901::a1 unreachable\n21031:\tfrom fd42:901::a1 unreachable\n"
check "delete failure is reported" 4 "21031:	from fd42:901::a1 unreachable" "21031:\tfrom fd42:901::a1 unreachable\n" fail
check "concurrent delete is success" 0 "" "21031:\tfrom fd42:901::a1 unreachable\n" race
check "unverified delete is reported" 5 "21031:	from fd42:901::a1 unreachable" "21031:\tfrom fd42:901::a1 unreachable\n" noop

# An unreadable rule table must not look like an absent rule.
printf '21031:\tfrom fd42:901::a1 unreachable\n' >"$TMP/state"
: >"$TMP/log"
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" FAKE_SHOW_MODE=fail \
    bash "$ROOT/qualification/adapters/r1-cleanup.sh" fd42:901::a1 21031 "$TMP/log"
rc=$?
set -e
if [ "$rc" -eq 5 ] && grep -q 'rule show failed' "$TMP/log"; then
    echo "PASS: cleanup: unreadable rule table is a failure, not absent"
    pass=$((pass + 1))
else
    echo "FAIL: cleanup treated an unreadable rule table as absent (rc=$rc)" >&2
    fail=$((fail + 1))
fi

# The adapter plan must render without contacting anything.
if bash "$ROOT/qualification/adapters/r1-canary.sh" --plan --out "$TMP/plan" >"$TMP/plan.txt" 2>&1; then
    if grep -q "fd42:901::a1" "$TMP/plan.txt" && grep -q "21031" "$TMP/plan.txt"; then
        echo "PASS: adapter plan renders the selector and priority"
        pass=$((pass + 1))
    else
        echo "FAIL: adapter plan is missing the selector or priority" >&2
        fail=$((fail + 1))
    fi
else
    echo "FAIL: adapter plan exited non-zero" >&2
    fail=$((fail + 1))
fi

# The explicit controller override must be plumbed through the plan without contact.
if SADR_QUAL_CTRL_IF=vxlan900c SADR_QUAL_GW6=fd42:900::1 \
    bash "$ROOT/qualification/adapters/r1-canary.sh" --plan --out "$TMP/plan-override" \
    >"$TMP/plan-override.txt" 2>&1 &&
    grep -q "vxlan900c via fd42:900::1" "$TMP/plan-override.txt"; then
    echo "PASS: adapter plan renders the explicit controller override"
    pass=$((pass + 1))
else
    echo "FAIL: adapter plan is missing the explicit controller override" >&2
    fail=$((fail + 1))
fi

# The adapter must refuse a mismatched adapter or cleanup hash before contact.
adapter="$ROOT/qualification/adapters/r1-canary.sh"
cleanup="$ROOT/qualification/adapters/r1-cleanup.sh"
adapter_sha=$(sha256sum "$adapter" | awk '{print $1}')
cleanup_sha=$(sha256sum "$cleanup" | awk '{print $1}')
run_adapter_reject() { # adapter-sha cleanup-path cleanup-sha
    SADR_QUAL_ROUTER=admin@router.invalid SADR_QUAL_TEST_ID=R1-guard-only \
    SADR_QUAL_APPROVED_SCOPE='one exact terminal rule: from fd42:901::a1/128 unreachable pref 21031' \
    SADR_QUAL_NOT_AFTER=2099-01-01T00:00:00Z SADR_QUAL_MAX_DURATION=120 \
    SADR_QUAL_DEVICE_FINGERPRINT="$(printf x | sha256sum | awk '{print $1}')" \
    SADR_QUAL_ADAPTER_SHA256="$1" SADR_QUAL_CLEANUP_PATH="$2" \
    SADR_QUAL_CLEANUP_SHA256="$3" \
    SADR_QUAL_INSTALL_PATH="$ROOT/qualification/adapters/r1-install.sh" \
    SADR_QUAL_INSTALL_SHA256="$(sha256sum "$ROOT/qualification/adapters/r1-install.sh" | awk '{print $1}')" \
        bash "$adapter" --execute --out "$TMP/reject" 2>&1 || true
}
out=$(run_adapter_reject "$(printf y | sha256sum | awk '{print $1}')" "$cleanup" "$cleanup_sha")
case "$out" in
    *"adapter hash mismatch"*) echo "PASS: adapter refuses a mismatched adapter hash"; pass=$((pass + 1)) ;;
    *) echo "FAIL: adapter did not report the adapter hash mismatch: $out" >&2; fail=$((fail + 1)) ;;
esac
out=$(run_adapter_reject "$adapter_sha" "$cleanup" "$(printf z | sha256sum | awk '{print $1}')")
case "$out" in
    *"cleanup hash mismatch"*) echo "PASS: adapter refuses a mismatched cleanup hash"; pass=$((pass + 1)) ;;
    *) echo "FAIL: adapter did not report the cleanup hash mismatch: $out" >&2; fail=$((fail + 1)) ;;
esac

# The committed candidate must stay in step with the executable files.
candidate="$ROOT/docs/r1-authorization-candidate.json"
cand_adapter=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["adapter_sha256"])' "$candidate")
cand_cleanup=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["cleanup_sha256"])' "$candidate")
install="$ROOT/qualification/adapters/r1-install.sh"
install_sha=$(sha256sum "$install" | awk '{print $1}')
cand_install=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["install_sha256"])' "$candidate")
manifest="$ROOT/docs/r1-execution-manifest.json"
cand_manifest=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["execution_manifest_sha256"])' "$candidate")
manifest_sha=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["manifest_sha256"])' "$manifest")
if [ "$cand_adapter" = "$adapter_sha" ] && [ "$cand_cleanup" = "$cleanup_sha" ] && \
    [ "$cand_install" = "$install_sha" ] && [ "$cand_manifest" = "$manifest_sha" ]; then
    echo "PASS: authorization candidate is bound to the executable files and manifest"; pass=$((pass + 1))
else
    echo "FAIL: authorization candidate hashes or manifest binding drifted" >&2
    fail=$((fail + 1))
fi

# Device-local install/cleanup coordination: deadline, closed window, repeat.
now=$(date -u +%s)
RUNDIR="$TMP/rundir"
mkdir -p "$RUNDIR"
: >"$RUNDIR/cleanup.log"
: >"$TMP/state"
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" \
    bash "$ROOT/qualification/adapters/r1-install.sh" fd42:901::a1 21031 $((now + 60)) "$RUNDIR"
rc=$?
set -e
if [ "$rc" -eq 0 ] && grep -q '^21031:' "$TMP/state"; then
    echo "PASS: install adds the exact rule before the deadline"; pass=$((pass + 1))
else
    echo "FAIL: install did not add the rule (rc=$rc)" >&2; fail=$((fail + 1))
fi
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" \
    bash "$ROOT/qualification/adapters/r1-cleanup.sh" fd42:901::a1 21031 "$RUNDIR/cleanup.log" "$RUNDIR"
rc=$?
set -e
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/state" ] && [ -e "$RUNDIR/closed" ]; then
    echo "PASS: cleanup deletes the rule and closes the window"; pass=$((pass + 1))
else
    echo "FAIL: cleanup did not close/delete (rc=$rc)" >&2; fail=$((fail + 1))
fi
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" \
    bash "$ROOT/qualification/adapters/r1-install.sh" fd42:901::a1 21031 $((now + 60)) "$RUNDIR"
rc=$?
set -e
if [ "$rc" -eq 4 ] && [ ! -s "$TMP/state" ]; then
    echo "PASS: install refuses after the window closed"; pass=$((pass + 1))
else
    echo "FAIL: install was not refused after close (rc=$rc)" >&2; fail=$((fail + 1))
fi
RUNDIR2="$TMP/rundir2"
mkdir -p "$RUNDIR2"; : >"$RUNDIR2/cleanup.log"; : >"$TMP/state"
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" \
    bash "$ROOT/qualification/adapters/r1-install.sh" fd42:901::a1 21031 $((now - 10)) "$RUNDIR2"
rc=$?
set -e
if [ "$rc" -eq 5 ] && [ ! -s "$TMP/state" ]; then
    echo "PASS: install refuses after the device deadline"; pass=$((pass + 1))
else
    echo "FAIL: install was not refused after the deadline (rc=$rc)" >&2; fail=$((fail + 1))
fi
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" \
    bash "$ROOT/qualification/adapters/r1-cleanup.sh" fd42:901::a1 21031 "$RUNDIR2/cleanup.log" "$RUNDIR2"
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
    echo "PASS: repeated cleanup is idempotent"; pass=$((pass + 1))
else
    echo "FAIL: repeated cleanup failed (rc=$rc)" >&2; fail=$((fail + 1))
fi
RUNDIR3="$TMP/rundir3"
mkdir -p "$RUNDIR3"; : >"$RUNDIR3/cleanup.log"; : >"$TMP/state"
set +e
SADR_IP_BIN="$TMP/fake-ip" FAKE_STATE="$TMP/state" FAKE_ADD_MODE=fail \
    bash "$ROOT/qualification/adapters/r1-install.sh" fd42:901::a1 21031 $((now + 60)) "$RUNDIR3"
rc=$?
set -e
if [ "$rc" -eq 6 ] && [ ! -s "$TMP/state" ]; then
    echo "PASS: install partial failure is reported"; pass=$((pass + 1))
else
    echo "FAIL: install partial failure was not reported (rc=$rc)" >&2; fail=$((fail + 1))
fi

# ---- runtime-directory cleanup: identity, ownership, mode, symlinks, bounded deletion ----
RUN_ROOT="$TMP/run"
mkdir -p "$RUN_ROOT"
: >"$TMP/outside-file"
mkdir -m 0700 "$TMP/outside-dir"
safe_rd() { SADR_RUN_ROOT="$RUN_ROOT" SADR_RUNDIR_OWNER_UID="$(id -u)" \
    sh "$ROOT/qualification/adapters/r1-cleanup.sh" --runtime-dir "$1"; }

RD_OK="$RUN_ROOT/sadr-r1-1700000000-1111"
mkdir -m 0700 "$RD_OK"; : >"$RD_OK/r1-install.sh"; : >"$RD_OK/cleanup.log"
ln -s "$TMP/outside-file" "$RD_OK/link-file"
ln -s "$TMP/outside-dir" "$RD_OK/link-dir"
if safe_rd "$RD_OK" 2>"$TMP/rd-ok.log" && [ ! -e "$RD_OK" ] &&
    [ -f "$TMP/outside-file" ] && [ -d "$TMP/outside-dir" ]; then
    echo "PASS: runtime-dir removes the owned 0700 directory without following symlinks"
    pass=$((pass + 1))
else
    echo "FAIL: runtime-dir valid removal or symlink containment" >&2; fail=$((fail + 1))
fi
if safe_rd "$RD_OK" 2>"$TMP/rd-absent.log"; then
    echo "PASS: runtime-dir absent is idempotent"; pass=$((pass + 1))
else
    echo "FAIL: runtime-dir absent handling" >&2; fail=$((fail + 1))
fi
RD_MODE="$RUN_ROOT/sadr-r1-1700000001-1111"
mkdir -m 0755 "$RD_MODE"
if ! safe_rd "$RD_MODE" 2>"$TMP/rd-mode.log" && [ -d "$RD_MODE" ]; then
    echo "PASS: runtime-dir refuses a non-0700 directory"; pass=$((pass + 1))
else
    echo "FAIL: runtime-dir mode check" >&2; fail=$((fail + 1))
fi
rmdir "$RD_MODE"
if [ "$(id -u)" -ne 0 ]; then
    RD_OWN="$RUN_ROOT/sadr-r1-1700000002-1111"
    mkdir -m 0700 "$RD_OWN"
    if ! SADR_RUN_ROOT="$RUN_ROOT" SADR_RUNDIR_OWNER_UID=0 \
        sh "$ROOT/qualification/adapters/r1-cleanup.sh" --runtime-dir "$RD_OWN" \
        2>"$TMP/rd-owner.log" && [ -d "$RD_OWN" ]; then
        echo "PASS: runtime-dir refuses a foreign owner"; pass=$((pass + 1))
    else
        echo "FAIL: runtime-dir owner check" >&2; fail=$((fail + 1))
    fi
    rmdir "$RD_OWN"
fi
RD_LINK="$RUN_ROOT/sadr-r1-1700000003-1111"
ln -s "$TMP/outside-dir" "$RD_LINK"
if ! safe_rd "$RD_LINK" 2>"$TMP/rd-link.log" && [ -L "$RD_LINK" ] && [ -d "$TMP/outside-dir" ]; then
    echo "PASS: runtime-dir refuses a symlinked directory"; pass=$((pass + 1))
else
    echo "FAIL: runtime-dir symlink check" >&2; fail=$((fail + 1))
fi
rm -f "$RD_LINK"
if ! safe_rd "$TMP/foreign" 2>"$TMP/rd-foreign.log"; then
    echo "PASS: runtime-dir refuses an unexpected path"; pass=$((pass + 1))
else
    echo "FAIL: runtime-dir foreign path check" >&2; fail=$((fail + 1))
fi
RD_SUB="$RUN_ROOT/sadr-r1-1700000004-1111"
mkdir -m 0700 "$RD_SUB"; mkdir "$RD_SUB/subdir"; : >"$RD_SUB/file"
if ! safe_rd "$RD_SUB" 2>"$TMP/rd-sub.log" && [ -d "$RD_SUB/subdir" ]; then
    echo "PASS: runtime-dir refuses recursive deletion of subdirectories"; pass=$((pass + 1))
else
    echo "FAIL: runtime-dir bounded deletion check" >&2; fail=$((fail + 1))
fi
rm -f "$RD_SUB/file"; rmdir "$RD_SUB/subdir" "$RD_SUB"

# Sequencing guard: rule removal -> A2 -> device teardown in the adapter.
order=$(awk '/stage_enter rule_removal/{r=NR} /stage_enter a2 /{a=NR} /stage_enter device_teardown/{d=NR} END{print r+0, a+0, d+0}' \
    "$ROOT/qualification/adapters/r1-canary.sh")
read -r seq_r seq_a seq_d <<<"$order"
if [ "$seq_r" -gt 0 ] && [ "$seq_a" -gt 0 ] && [ "$seq_d" -gt 0 ] &&
    [ "$seq_r" -lt "$seq_a" ] && [ "$seq_a" -lt "$seq_d" ]; then
    echo "PASS: adapter sequence is rule removal, A2, then device teardown"; pass=$((pass + 1))
else
    echo "FAIL: adapter sequence is not rule removal -> A2 -> teardown ($order)" >&2; fail=$((fail + 1))
fi

# ---- shared probe counters and closed-console robustness ----
# shellcheck source=/dev/null
. "$ROOT/qualification/lib/probes.sh"
printf 'SRC fd42:901::a1\nSRC fd42:900::a3\nSRC fd42:901::a1\n' >"$TMP/probes.log"
if [ "$(sadr_count_src "$TMP/probes.log" fd42:901::a1)" -eq 2 ] &&
    [ "$(sadr_phase_delta "$TMP/probes.log" fd42:901::a1 1)" -eq 1 ] &&
    [ "$(sadr_count_src "$TMP/missing-probes.log" fd42:901::a1)" -eq 0 ]; then
    echo "PASS: probe counters handle cumulative, per-phase and missing logs"
    pass=$((pass + 1))
else
    echo "FAIL: probe counter handling" >&2; fail=$((fail + 1))
fi
if bash "$ROOT/qualification/adapters/r1-canary.sh" --plan --out "$TMP/plan-closed" 1>&- 2>/dev/null; then
    echo "PASS: adapter plan survives a closed console (SIGPIPE-safe)"
    pass=$((pass + 1))
else
    echo "FAIL: adapter plan failed with a closed console" >&2; fail=$((fail + 1))
fi

# ---- reporting must outlive the console ----
# These reach on_exit/write_result (the --plan path returns before it). The
# adapter fails its harness validation without contacting anything, so the
# assertions are about the durable result, not about the failure.
report_result() { # out-dir
    python3 - "$1/adapter-result.json" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.load(fh)
except Exception:
    raise SystemExit(1)
ok = (d.get("status") == "fail"
      and set(d.get("experiment", {})) == {"status"}
      and set(d.get("orchestration", {})) == {"status", "exit_status", "signal", "interrupted"}
      and "device" in d.get("cleanup", {}) and "local" in d.get("cleanup", {}))
raise SystemExit(0 if ok else 1)
PY
}

closed_out=$TMP/closed-console
if bash "$ROOT/qualification/adapters/r1-canary.sh" --preflight --out "$closed_out" 1>&- 2>/dev/null; then
    :
fi
if report_result "$closed_out"; then
    echo "PASS: a closed console cannot suppress the durable result"; pass=$((pass + 1))
else
    echo "FAIL: closed console lost the result or its verdicts" >&2; fail=$((fail + 1))
fi

piped_out=$TMP/broken-pipe
if bash "$ROOT/qualification/adapters/r1-canary.sh" --preflight --out "$piped_out" 2>/dev/null | true; then
    :
fi
if report_result "$piped_out"; then
    echo "PASS: a broken stdout pipe cannot suppress the durable result"; pass=$((pass + 1))
else
    echo "FAIL: broken pipe lost the result or its verdicts" >&2; fail=$((fail + 1))
fi

# Interrupted reporting: SIGTERM mid-run must still leave a complete result.
mkdir -p "$TMP/fakebin"
cat >"$TMP/fakebin/ip" <<'EOF'
#!/bin/bash
case "$*" in
  "-4 route show default") printf 'default via 192.0.2.1 dev eth0 proto dhcp\n' ;;
  "-6 route show default") printf 'default via fe80::1 dev eth0 proto ra\n' ;;
  "-6 -o addr show dev eth0 scope global") printf '2: eth0    inet6 2001:db8:1::5/64 scope global\n' ;;
  *) exit 9 ;;
esac
EOF
cat >"$TMP/fakebin/ssh" <<'EOF'
#!/bin/bash
exec sleep 30
EOF
chmod +x "$TMP/fakebin/ip" "$TMP/fakebin/ssh"
interrupted_out=$TMP/interrupted
timeout -s TERM 2 env \
    PATH="$TMP/fakebin:$PATH" \
    SADR_QUAL_ROUTER=admin@router.invalid \
    SADR_QUAL_DEVICE_FINGERPRINT="$(printf 'a%.0s' $(seq 1 64))" \
    SADR_QUAL_KNOWN_HOSTS="$TMP/known_hosts" \
    bash "$ROOT/qualification/adapters/r1-canary.sh" --preflight --out "$interrupted_out" \
    >/dev/null 2>&1 || true
interrupted_kind=$(python3 - "$interrupted_out/adapter-result.json" <<'PY' 2>/dev/null || echo missing
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.load(fh)
except Exception:
    print("missing")
    raise SystemExit(0)
o = d.get("orchestration", {})
if o.get("interrupted") is True and o.get("signal") == "15" and d.get("status") == "fail":
    print("ok")
else:
    print("bad")
PY
)
if [ "$interrupted_kind" = "ok" ]; then
    echo "PASS: an interrupted run still reports experiment, orchestration and cleanup separately"
    pass=$((pass + 1))
else
    echo "FAIL: interrupted reporting ($interrupted_kind)" >&2; fail=$((fail + 1))
fi

echo "cleanup tests: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
