#!/usr/bin/env bash
set -euxo pipefail; shopt -s inherit_errexit

typeset testDir=''
# CDPATH='': with an exported CDPATH, a `cd` that searched it would also print the directory into testDir.
testDir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

: '=== BSOD Detector Test Suite ==='

if ! command -v bats &>/dev/null; then
  echo 'ERROR: bats-core not installed. Install with: dnf install bats' >&2
  exit 1
fi

if ! command -v jq &>/dev/null; then
  echo 'ERROR: jq not installed.' >&2
  exit 1
fi

PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v \
  "${testDir}/test_reliability.py" \
  "${testDir}/test_recovery.py" \
  "${testDir}/test_recursive_mapping.py" \
  "${testDir}/test_extractor_contract.py" \
  "${testDir}/test_guestfs_lifecycle.py"

# Keep the default suite explicit: list every active Bats file here.
bats \
  "${testDir}/test-bsod-runner.bats" \
  "${testDir}/test-bsod-watcher.bats" \
  "${testDir}/test-cross-references.bats" \
  "${testDir}/test-host-signals.bats" \
  "${testDir}/test-json-validation.bats" \
  "${testDir}/test-pytest-setup.bats" \
  "${testDir}/test-rhov-reliability.bats"
