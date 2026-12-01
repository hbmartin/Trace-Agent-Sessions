#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trace_root="$(cd "${script_dir}/.." && pwd)"

cd "${trace_root}"
expected_version="$(python3 - "${trace_root}/.mise.toml" <<'PY_VERSION'
import sys
from pathlib import Path
try:
    import tomllib
except ImportError:
    raise SystemExit("Project drift verification requires Python 3.11 or newer (tomllib); put a supported python3 on PATH")
try:
    tools = tomllib.loads(Path(sys.argv[1]).read_text()).get('tools', {})
    version = tools.get('xcodegen')
    if isinstance(version, dict):
        version = version.get('version')
    if not isinstance(version, str) or not version:
        raise ValueError("Expected a pinned [tools].xcodegen string or version table")
except (OSError, ValueError, AttributeError) as error:
    raise SystemExit("Could not read XcodeGen pin: " + str(error))
print(version)
PY_VERSION
)"
if ! actual_version="$(xcodegen --version 2>&1)"; then
  echo "error: XcodeGen ${expected_version} is required but could not run: ${actual_version}. Run mise install, then mise exec -- Scripts/check-project-drift.sh" >&2
  exit 2
fi
if [[ "${actual_version}" != "Version: ${expected_version}" ]]; then
  echo "error: XcodeGen ${expected_version} is required; found '${actual_version}'. Run mise install, then mise exec -- Scripts/check-project-drift.sh" >&2
  exit 2
fi
echo "Checking generated project with XcodeGen ${expected_version}."
before_manifest="$(mktemp)"
after_manifest="$(mktemp)"
trap 'rm -f "${before_manifest}" "${after_manifest}"' EXIT

find Trace.xcodeproj -type f -print0 | sort -z | xargs -0 shasum > "${before_manifest}"
xcodegen generate --quiet
find Trace.xcodeproj -type f -print0 | sort -z | xargs -0 shasum > "${after_manifest}"

if ! diff -u "${before_manifest}" "${after_manifest}"; then
  echo "error: Trace.xcodeproj is out of date; run xcodegen generate" >&2
  exit 1
fi
