#!/usr/bin/env bash
# Runs the tests, twice: once with the drive-logic suites on a plain drive, and once with them on
# an encrypted one (ATDRIVE_TEST_MODE, see TestMode in FakePDS.swift). Extra arguments go to
# swift test, e.g.
#   scripts/test.sh --filter DriveTreeTests
# To run one mode only: ATDRIVE_TEST_MODE=plain scripts/test.sh (or =encrypted).
# Real service checks run separately via scripts/test-live.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
unset ATDRIVE_TEST_SUITE
. scripts/lib/build-path.sh
if [ -n "${ATDRIVE_TEST_MODE:-}" ]; then
    swift test "$@"
    exit
fi
echo "== Tests on a plain drive =="
ATDRIVE_TEST_MODE=plain swift test "$@"
echo "== Tests on an encrypted drive =="
ATDRIVE_TEST_MODE=encrypted swift test "$@"
