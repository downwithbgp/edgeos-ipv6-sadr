#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Deterministic R3 candidate finalization: generate the R3 execution manifest,
# derive every executable hash from it, write the unsigned authorization
# candidate, and verify the result. Run after all executable changes and
# regression tests; the candidate must never be activated from this record.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CAND="$ROOT/docs/r3-authorization-candidate.json"
MANIFEST="$ROOT/docs/r3-execution-manifest.json"
RESOURCE="$ROOT/docs/phase-vii-b/resource-manifest.json"
python3 "$ROOT/qualification/execution_manifest.py" --write --profile r3 \
    --root "$ROOT" --out "$MANIFEST"
MANIFEST_SHA=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["manifest_sha256"])' "$MANIFEST")
python3 - "$CAND" "$MANIFEST" "$MANIFEST_SHA" "$RESOURCE" <<'PY'
import json, pathlib, sys
cand, manifest, manifest_sha, resource = sys.argv[1:5]
mp = pathlib.Path(manifest)
m = json.loads(mp.read_text(encoding="utf-8"))
files = m["files"]
p = pathlib.Path(cand)
d = json.loads(p.read_text(encoding="utf-8"))
r = json.loads(pathlib.Path(resource).read_text(encoding="utf-8"))
bindings = {
    "adapter_sha256": "qualification/adapters/r3-canary.sh",
    "cleanup_sha256": "qualification/adapters/r3-cleanup.sh",
    "install_sha256": "qualification/adapters/r3-install.sh",
    "recover_sha256": "qualification/adapters/r3-recover.sh",
    "verifier_sha256": "qualification/adapters/r3-verify-clean.sh",
}
d["execution_manifest"] = "docs/r3-execution-manifest.json"
d["execution_manifest_sha256"] = manifest_sha
for key, rel in bindings.items():
    d[key] = files[rel]
d["resource_manifest"] = "docs/phase-vii-b/resource-manifest.json"
d["route_rule_tuples"] = {
    "rules": r["rules"],
    "routes": r["routes"],
    "install_commands": r["install_commands"],
    "withdraw_commands": r["withdraw_commands"],
    "cleanup_order": r["cleanup_order"],
}
p.write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
# Persisted-value assertions: read the file back, not the in-memory dict.
d = json.loads(p.read_text(encoding="utf-8"))
assert d["execution_manifest_sha256"] == manifest_sha, "manifest hash did not persist"
for key, rel in bindings.items():
    assert d[key] == files[rel], f"{key} did not persist"
assert d["route_rule_tuples"]["cleanup_order"][-1].endswith("pref 21031"), \
    "the terminal rule must be removed last"
print("candidate finalized and validated: " + str(p))
for key in bindings:
    print(f"{key}={d[key]}")
print("manifest=" + manifest_sha)
PY
python3 "$ROOT/qualification/execution_manifest.py" --verify --profile r3 \
    --root "$ROOT" --manifest "$MANIFEST" >/dev/null
echo "R3 execution manifest verified"
