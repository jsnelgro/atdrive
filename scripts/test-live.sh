#!/usr/bin/env bash
# Run the live checks once, serially since they may share an account.
# See README.md for the credentials each test needs.
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/lib/build-path.sh
ATDRIVE_TEST_SUITE=live swift test --no-parallel "$@"
