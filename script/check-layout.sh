#!/usr/bin/env bash
# DarwinExtension runs inside DarwinHook by DELEGATECALL, so both must have the same storage layout:
# the same variables, in the same slots and offsets, with the same types (struct members included).
set -euo pipefail
cd "$(dirname "$0")/.."
norm() {
  forge inspect "$1" storageLayout --json | "${PYTHON:-python3}" -c '
import json, re, sys
d = json.load(sys.stdin)
strip = lambda t: re.sub(r"\)\d+", ")", t)  # struct type ids carry AST ids: t_struct(Sleeve)1234_storage
types = {strip(k): {"label": v["label"], "bytes": v["numberOfBytes"],
                    "members": [(m["label"], m["slot"], m["offset"], strip(m["type"])) for m in v.get("members", [])]}
         for k, v in d["types"].items()}
print(json.dumps({"storage": [(s["label"], s["slot"], s["offset"], strip(s["type"])) for s in d["storage"]],
                  "types": types}, sort_keys=True, indent=1))'
}
hook=$(norm DarwinHook)
ext=$(norm DarwinExtension)
if [ "$hook" != "$ext" ]; then
  echo "::error::DarwinHook and DarwinExtension storage layouts differ"
  diff <(echo "$hook") <(echo "$ext") || true
  exit 1
fi
echo "DarwinHook and DarwinExtension storage layouts match"
