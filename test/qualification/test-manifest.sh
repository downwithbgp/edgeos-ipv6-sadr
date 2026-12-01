#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Verify the generated execution manifest and the candidate's binding to it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP="${TMPDIR:-/tmp}/sadr-manifest-test.$$"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP"
MANIFEST="$ROOT/docs/r1-execution-manifest.json"
CAND="$ROOT/docs/r1-authorization-candidate.json"
R3MANIFEST="$ROOT/docs/r3-execution-manifest.json"
R3CAND="$ROOT/docs/r3-authorization-candidate.json"
RESOURCE="$ROOT/docs/phase-vii-b/resource-manifest.json"

python3 "$ROOT/qualification/execution_manifest.py" --verify --root "$ROOT" --manifest "$MANIFEST" >/dev/null
echo "PASS: committed execution manifest verifies"

python3 "$ROOT/qualification/execution_manifest.py" --write --root "$ROOT" --out "$TMP/manifest.json" >/dev/null
python3 "$ROOT/qualification/execution_manifest.py" --verify --root "$ROOT" --manifest "$TMP/manifest.json" >/dev/null
echo "PASS: generated execution manifest verifies"

python3 - "$TMP/manifest.json" <<'PY'
import json, sys
path = sys.argv[1]
doc = json.load(open(path, encoding="utf-8"))
doc["files"]["qualification/profile.sh"] = "0" * 64
json.dump(doc, open(path, "w", encoding="utf-8"))
PY
if python3 "$ROOT/qualification/execution_manifest.py" --verify --root "$ROOT" --manifest "$TMP/manifest.json" >/dev/null 2>&1; then
    echo "FAIL: a tampered manifest was accepted" >&2
    exit 1
fi
echo "PASS: a tampered manifest is rejected"

python3 - "$CAND" "$MANIFEST" <<'PY'
import json, sys
cand = json.load(open(sys.argv[1], encoding="utf-8"))
manifest = json.load(open(sys.argv[2], encoding="utf-8"))
assert cand["execution_manifest_sha256"] == manifest["manifest_sha256"], "manifest binding"
files = manifest["files"]
assert cand["adapter_sha256"] == files["qualification/adapters/r1-canary.sh"], "adapter binding"
assert cand["cleanup_sha256"] == files["qualification/adapters/r1-cleanup.sh"], "cleanup binding"
assert cand["install_sha256"] == files["qualification/adapters/r1-install.sh"], "install binding"
print("PASS: authorization candidate is bound to the execution manifest")
PY

# ---- R3 has its own executable manifest and candidate -----------------------
python3 "$ROOT/qualification/execution_manifest.py" --verify --profile r3 \
    --root "$ROOT" --manifest "$R3MANIFEST" >/dev/null
echo "PASS: committed R3 execution manifest verifies"

python3 "$ROOT/qualification/execution_manifest.py" --write --profile r3 \
    --root "$ROOT" --out "$TMP/r3-manifest.json" >/dev/null
python3 "$ROOT/qualification/execution_manifest.py" --verify --profile r3 \
    --root "$ROOT" --manifest "$TMP/r3-manifest.json" >/dev/null
echo "PASS: generated R3 execution manifest verifies"

if python3 "$ROOT/qualification/execution_manifest.py" --verify --profile r1 \
    --root "$ROOT" --manifest "$R3MANIFEST" >/dev/null 2>&1; then
    echo "FAIL: the R3 manifest was accepted as an R1 manifest" >&2
    exit 1
fi
echo "PASS: the R3 manifest is rejected under the R1 file set"

python3 - "$R3CAND" "$R3MANIFEST" "$RESOURCE" <<'PY'
import json, sys
cand = json.load(open(sys.argv[1], encoding="utf-8"))
manifest = json.load(open(sys.argv[2], encoding="utf-8"))
resource = json.load(open(sys.argv[3], encoding="utf-8"))
assert cand["execution_manifest"] == "docs/r3-execution-manifest.json"
assert cand["execution_manifest_sha256"] == manifest["manifest_sha256"], "R3 manifest binding"
files = manifest["files"]
for key, rel in (
    ("adapter_sha256", "qualification/adapters/r3-canary.sh"),
    ("cleanup_sha256", "qualification/adapters/r3-cleanup.sh"),
    ("install_sha256", "qualification/adapters/r3-install.sh"),
    ("recover_sha256", "qualification/adapters/r3-recover.sh"),
    ("verifier_sha256", "qualification/adapters/r3-verify-clean.sh"),
):
    assert cand[key] == files[rel], key
assert cand["route_rule_tuples"]["rules"] == resource["rules"], "rule tuples"
assert cand["route_rule_tuples"]["routes"] == resource["routes"], "route tuples"
assert cand["route_rule_tuples"]["cleanup_order"] == resource["cleanup_order"], "cleanup order"
assert cand["route_rule_tuples"]["cleanup_order"][-1].endswith("pref 21031"), "terminal-last"
assert cand["approved_egress_interface"] == resource["target_egress_interface"], "egress interface"
print("PASS: the R3 candidate binds the manifest and the exact route/rule tuples")
PY

python3 - "$ROOT/docs/phase-vii-b/design.md" "$RESOURCE" <<'PY'
import json, re, sys
text = open(sys.argv[1], encoding="utf-8").read()
block = re.search(r"## 9\. Manual recovery.*?```sh\n(.*?)```", text, re.S)
assert block, "the manual recovery block is missing"
cmds = [line[len("sudo -n "):] for line in block.group(1).splitlines()
        if line.startswith("sudo -n ")]
resource = json.load(open(sys.argv[2], encoding="utf-8"))
assert cmds == resource["cleanup_order"], (cmds, resource["cleanup_order"])
print("PASS: the manual fallback equals the resource-manifest cleanup order")
PY
