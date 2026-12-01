#!/bin/sh
# Shared harness for the behavioural test scripts. Source it, do not run it:
#
#   . "$(dirname "$0")/lib.sh"
#
# Provides:
#   SCRIPT        path to the fetcher under test
#   rc            failure flag; init 0, use fail() to set it, exit "$rc" at the end
#   fail MSG      record a failed assertion without aborting the run
#   require_mock  exit unless MOCK_URL names a running tests/mock_server.py
#   run_fetch     invoke the fetcher once, print its combined output and return
#                 its exit status:
#                 run_fetch <data dir> <api suffix> <tuner suffix> [ENV=value ...]
#                 The suffixes are appended to MOCK_URL ("" for the plain
#                 routes); extra arguments are environment assignments for the
#                 fetcher, e.g. PATH=... or MAX_FILESIZE=...
# Keeping one copy of this matters: the per-script copies had already drifted
# (a tuner suffix here, a hardcoded DEVICE_URL there), so a harness fix did not
# reach every suite while CI stayed green.

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/fetch-guide.sh"
rc=0

# shellcheck disable=SC2034 # rc is read by the sourcing script
fail() { echo "FAIL: $*"; rc=1; }

require_mock() {
  : "${MOCK_URL:?set MOCK_URL to the mock server base URL}"
}

run_fetch() { # run_fetch <data dir> <api suffix> <tuner suffix> [env assignments...]
  d=$1; api=$MOCK_URL$2; dev=$MOCK_URL$3; shift 3
  env RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$dev" API_BASE="$api" DATA_DIR="$d" \
    "$@" sh "$SCRIPT" 2>&1
}
