#!/usr/bin/env bash
# Cassette capture helper: fetch hex.pm API responses for a package (+version)
# and update the SHA index in _meta.json. Idempotent — re-runs overwrite the
# cassette body but only update SHA when content changes.
#
# Usage:  bash capture.sh <pkg> [version]
#
# Writes to:
#   test-assets/hex-api-cassettes/<pkg>.packages.json
#   test-assets/hex-api-cassettes/<pkg>.releases.<version>.json   (if version given)
#   test-assets/hex-api-cassettes/_meta.json                       (SHA index)

set -eu

pkg="${1:-}"
ver="${2:-}"

if [ -z "${pkg}" ]; then
  echo "usage: capture.sh <pkg> [version]" >&2
  exit 2
fi

# Both values become file names and URL path segments.
if ! [[ "${pkg}" =~ ^[a-z][a-z0-9_]*$ ]]; then
  echo "capture: not a Hex package name: ${pkg}" >&2
  exit 2
fi
if [ -n "${ver}" ] && ! [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]]; then
  echo "capture: not a version: ${ver}" >&2
  exit 2
fi

# Resolve cassettes dir relative to this script
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/test-assets/hex-api-cassettes"
mkdir -p "${OUT_DIR}"

META="${OUT_DIR}/_meta.json"

# Only replace a cassette with a single response for the requested package or release.
fetch() {
  local url="$1" dest="$2" raw="$2.raw" tmp="$2.tmp"
  if curl -fsSL --retry 3 --retry-delay 10 "${url}" -o "${raw}" \
    && jq -se --arg field "$3" --arg expected "$4" \
      'select(length == 1) | .[0] | select(.[$field] == $expected)' "${raw}" > "${tmp}" \
    && mv "${tmp}" "${dest}"; then
    rm -f "${raw}"
    return 0
  fi
  rm -f "${raw}" "${tmp}"
  return 1
}

pkg_cassette="${pkg}.packages.json"
pkg_url="https://hex.pm/api/packages/${pkg}"

if ! fetch "${pkg_url}" "${OUT_DIR}/${pkg_cassette}" name "${pkg}"; then
  echo "capture: failed to fetch ${pkg_url}" >&2
  exit 1
fi

status=0
if [ -n "${ver}" ]; then
  rel_cassette="${pkg}.releases.${ver}.json"
  rel_url="https://hex.pm/api/packages/${pkg}/releases/${ver}"
  if ! fetch "${rel_url}" "${OUT_DIR}/${rel_cassette}" version "${ver}"; then
    echo "capture: failed to fetch ${rel_url}" >&2
    status=1
  fi
fi

# Update _meta.json with fresh SHAs
python3 - "${OUT_DIR}" "${META}" <<'PY'
import json
import hashlib
import sys
from datetime import datetime, timezone
from pathlib import Path

out_dir = Path(sys.argv[1])
meta_path = Path(sys.argv[2])
meta = json.loads(meta_path.read_text()) if meta_path.exists() else {}
original = json.dumps(meta, sort_keys=True)
meta.setdefault("files", {})

now = datetime.now(timezone.utc).isoformat()
meta["capture_source"] = "https://hex.pm/api"

for cassette in out_dir.glob("*.json"):
    if cassette.name == "_meta.json":
        continue
    body = cassette.read_bytes()
    sha = hashlib.sha256(body).hexdigest()
    name = cassette.name
    # Derive endpoint from filename: <pkg>.packages.json or <pkg>.releases.<ver>.json
    if name.endswith(".packages.json"):
        pkg = name[: -len(".packages.json")]
        endpoint = f"/api/packages/{pkg}"
    elif ".releases." in name:
        pkg, _, rest = name.partition(".releases.")
        ver = rest[: -len(".json")]
        endpoint = f"/api/packages/{pkg}/releases/{ver}"
    else:
        endpoint = name
    entry = meta["files"].setdefault(name, {})
    if entry.get("sha256") != sha:
        entry["sha256"] = sha
        entry["captured_at"] = now
    entry["endpoint"] = endpoint

if json.dumps(meta, sort_keys=True) != original:
    meta["captured_at"] = now
    meta_path.write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n")
PY

echo "capture: ${pkg} ${ver:-(no version)} → ${OUT_DIR}"
exit "${status}"
