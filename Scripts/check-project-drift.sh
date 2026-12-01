#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trace_root="$(cd "${script_dir}/.." && pwd)"

cd "${trace_root}"
expected_version="$(python3 - "${trace_root}/.mise.toml" <<'PY_VERSION'
import re
import sys
from pathlib import Path
versions = re.findall(r'(?m)^xcodegen\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"\s*$', Path(sys.argv[1]).read_text())
if len(versions) != 1:
    raise SystemExit("Expected one pinned XcodeGen version in .mise.toml")
print(versions[0])
PY_VERSION
)"
actual_version="$(xcodegen --version)"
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
