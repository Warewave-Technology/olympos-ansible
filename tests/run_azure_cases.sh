#!/usr/bin/env bash
# Runs the azure role against the fake az (tests/fake_az/az) for every case in tests/azure_cases.json.
#   tests/run_azure_cases.sh                 all cases
#   tests/run_azure_cases.sh fresh non-azure only these cases
#   tests/run_azure_cases.sh --keep fresh    keep the state, az log and output of every run
# It never talks to Azure: the fake az must come first on PATH, the real az is refused, and
# AZURE_CONFIG_DIR points at an empty temporary directory so even a real az would have no login.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
export PATH="$here/fake_az:$PATH"

resolved="$(command -v az || true)"
if [ "$resolved" != "$here/fake_az/az" ] || ! grep -q 'FAKE_AZ_MARKER' "$resolved"; then
  echo "refusing to run: az resolves to '${resolved}', which is not the fake az ($here/fake_az/az with FAKE_AZ_MARKER)" >&2
  exit 2
fi

AZURE_CONFIG_DIR="$(mktemp -d)"
export AZURE_CONFIG_DIR
trap 'rm -rf "$AZURE_CONFIG_DIR"' EXIT

python3 -I "$here/azure_cases.py" "$@"
