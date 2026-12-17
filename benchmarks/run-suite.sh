#!/usr/bin/env bash
# Runs several tests of one protocol in a row (the deployment and datasets are reused between tests).
#   usage: ./run-suite.sh <nfs|xfs|raw-block|s3> [TESTS="01 02 03"] [KEY=VALUE ...]
# Default TESTS: 01..11 (+16 on s3; sweeps 12/17, AI tests 14/15, the S3 matrix 18 and the latency curve 19 run on their own).
# CONTINUE=1: go on with the next test after a failed one.
set -uo pipefail
D=$(cd "$(dirname "$0")" && pwd)
P=${1:?usage: run-suite.sh <protocol> [TESTS=\"01 02\"] [KEY=VALUE ...]}; shift
[ -f "$D/$P/profile.env" ] || { echo "unknown protocol '$P'" >&2; exit 1; }
TESTS=${TESTS:-}
PROFILE=${PROFILE:-}
args=()
for kv in "$@"; do
  case $kv in
    TESTS=*) TESTS=${kv#TESTS=} ;;
    CONTINUE=*) CONTINUE=${kv#CONTINUE=} ;;
    PROFILE=*) PROFILE=${kv#PROFILE=}; args+=("$kv") ;;
    *) args+=("$kv") ;;
  esac
done
BENCH_DIR=$D
# shellcheck source=benchmarks/lib/profile.sh
source "$D/lib/profile.sh"
if [ -n "$PROFILE" ]; then
  load_profile suite "$PROFILE" || exit 1
fi
[ -n "$TESTS" ] || TESTS=$(cd "$D/$P" && ls [01][0-9]-*.sh | grep -vE "^1[2-57-9]-" | cut -c1-2 | tr "\n" " ")
failed=""
prev_wrote=0; prev_name=""
for t in $TESTS; do
  echo; echo "================= $P test $t ================="
  if ! env PREV_PHASE_WROTE="$prev_wrote" PREV_PHASE_NAME="$prev_name" "$D/lib/run.sh" "$P" "$t" ${args[@]+"${args[@]}"}; then
    failed="$failed $t"
    if [ "${CONTINUE:-0}" != 1 ]; then break; fi
  else
    case "$t" in
      01|03|05|06|07|09|10) prev_wrote=1; prev_name="test-$t" ;;
      02|04|08|16) prev_wrote=0; prev_name="test-$t" ;;
    esac
  fi
done
echo; echo "summary of all runs: $D/results/summary.csv"
[ -z "$failed" ] || { echo "FAILED tests:$failed"; exit 1; }
