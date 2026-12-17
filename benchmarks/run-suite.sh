#!/usr/bin/env bash
# Runs several tests of one protocol in a row (the deployment and datasets are reused between tests).
#   usage: ./run-suite.sh <nfs|xfs|raw-block|s3> [TESTS="01 02 03"] [KEY=VALUE ...]
# TESTS accepts numbers ("01 02"), wrapper names ("read-iops", "02-read-iops"), globs ("read-*", "*read*"),
# or aliases: all, sanity (01 02 03 04 10), iops, bw, throughput, latency (10), mixed.
# Default TESTS: profile's TESTS if set (e.g. PROFILE=quick -> sanity), else all (01..11, +16 on s3;
# sweeps 12/17, AI tests 14/15, the S3 matrix 18 and the latency curve 19 run on their own unless named).
# CONTINUE=1: go on with the next test after a failed one.
# REST=600 (default): pause this many seconds between two tests so the storage can finish the previous one
# (metadata, garbage collection, deletes); REST=0 = off. PROFILE=quick sets REST=0.
set -uo pipefail
D=$(cd "$(dirname "$0")" && pwd)
BENCH_DIR=$D
# shellcheck source=benchmarks/lib/help.sh
source "$D/lib/help.sh"
_HELP_MODE=$(help_flag_in "$@")
if [ -n "$_HELP_MODE" ]; then
  _hp=""
  for _ha in "$@"; do case "$_ha" in -*|*=*) continue ;; *) _hp=$_ha; break ;; esac; done
  help_suite "$_HELP_MODE" "$_hp"
  exit 0
fi
P=${1:?usage: run-suite.sh <protocol> [TESTS=\"01 02\"] [KEY=VALUE ...]}; shift
if [ ! -f "$D/$P/profile.env" ]; then
  echo "unknown protocol '$P' (valid: nfs xfs raw-block s3)" >&2
  exit 1
fi
TESTS=${TESTS:-}
PROFILE=${PROFILE:-}
PLAN=${PLAN:-0}
REST=${REST:-}
args=()
for kv in "$@"; do
  case $kv in
    TESTS=*) TESTS=${kv#TESTS=} ;;
    CONTINUE=*) CONTINUE=${kv#CONTINUE=} ;;
    PROFILE=*) PROFILE=${kv#PROFILE=}; args+=("$kv") ;;
    REST=*) REST=${kv#REST=}; args+=("$kv") ;;   # also reaches the children (S3 test 18 rests between its tests)
    PLAN=*) PLAN=${kv#PLAN=} ;;
    *) args+=("$kv") ;;
  esac
done
case "$PLAN" in 0|1) ;; *) echo "ERROR: PLAN must be 0 or 1, got '$PLAN'" >&2; exit 1 ;; esac
BENCH_DIR=$D
# shellcheck source=benchmarks/lib/profile.sh
source "$D/lib/profile.sh"
if [ -n "$PROFILE" ]; then
  load_profile suite "$PROFILE" || exit 1
fi
# REST: pause between two tests of the suite so the storage can finish the previous one (metadata, GC, deletes)
: "${REST:=600}"
# shellcheck source=benchmarks/lib/rest.sh
source "$D/lib/rest.sh"
rest_check "$REST"

# Collect available NN-name.sh wrappers for this protocol in deterministic order.
AVAIL_NUMS=()
AVAIL_NAMES=()
AVAIL_BASES=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  b=${f%.sh}
  AVAIL_BASES+=("$b")
  AVAIL_NUMS+=("${b%%-*}")
  AVAIL_NAMES+=("${b#*-}")
done < <(cd "$D/$P" && LC_ALL=C ls -1 [0-9][0-9]-*.sh 2>/dev/null || true)

VALID_ALIASES="all sanity iops bw throughput latency mixed"
RESOLVED_NUMS=()
RESOLVED_LABELS=()
SEEN_TESTS="|"
add_test() {
  local idx=$1 num=${AVAIL_NUMS[$1]} base=${AVAIL_BASES[$1]}
  case "$SEEN_TESTS" in
    *"|$num|"*) return 0 ;;
  esac
  SEEN_TESTS="${SEEN_TESTS}${num}|"
  RESOLVED_NUMS+=("$num")
  RESOLVED_LABELS+=("$base")
  return 0
}
die_unknown_test() {
  local tok=$1
  {
    printf 'ERROR: unknown or unmatched test selector '\''%s'\'' for protocol '\''%s'\''\n' "$tok" "$P"
    printf 'Valid aliases: %s\n' "$VALID_ALIASES"
    printf 'Valid tests for %s (match by number, name, or glob e.g. read-*):\n' "$P"
    local b
    for b in "${AVAIL_BASES[@]}"; do
      printf '  %s\n' "$b"
    done
  } >&2
  exit 1
}

SPEC=${TESTS:-}
if [ -z "${SPEC//[[:space:]]/}" ]; then
  SPEC=all
fi

noglob_was=0
case $- in *f*) noglob_was=1 ;; esac
set -f
for tok in $SPEC; do
  t=${tok%.sh}
  matched=0
  case "$t" in
    all)
      for i in "${!AVAIL_NUMS[@]}"; do
        case "${AVAIL_NUMS[$i]}" in
          12|14|15|17|18|19) continue ;;
          *) add_test "$i"; matched=1 ;;
        esac
      done ;;
    sanity)
      for want in 01 02 03 04 10; do
        for i in "${!AVAIL_NUMS[@]}"; do
          if [ "${AVAIL_NUMS[$i]}" = "$want" ]; then add_test "$i"; matched=1; break; fi
        done
      done ;;
    iops)
      for i in "${!AVAIL_NUMS[@]}"; do
        case "${AVAIL_NAMES[$i]}" in
          *iops*) add_test "$i"; matched=1 ;;
        esac
      done ;;
    bw|throughput)
      for i in "${!AVAIL_NUMS[@]}"; do
        case "${AVAIL_NAMES[$i]}" in
          *throughput*) add_test "$i"; matched=1 ;;
        esac
      done ;;
    latency)
      for i in "${!AVAIL_NUMS[@]}"; do
        if [ "${AVAIL_NUMS[$i]}" = 10 ]; then add_test "$i"; matched=1; fi
      done ;;
    mixed|mix)
      for i in "${!AVAIL_NUMS[@]}"; do
        case "${AVAIL_NAMES[$i]}" in
          mix*) add_test "$i"; matched=1 ;;
        esac
      done ;;
    *'*'*|*'?'*|*'['*)
      for i in "${!AVAIL_NUMS[@]}"; do
        # Unquoted $t performs glob pattern matching inside case (unaffected by set -f).
        # shellcheck disable=SC2254
        case "${AVAIL_NUMS[$i]}" in $t) add_test "$i"; matched=1; continue ;; esac
        # shellcheck disable=SC2254
        case "${AVAIL_NAMES[$i]}" in $t) add_test "$i"; matched=1; continue ;; esac
        # shellcheck disable=SC2254
        case "${AVAIL_BASES[$i]}" in $t) add_test "$i"; matched=1; continue ;; esac
      done ;;
    *)
      for i in "${!AVAIL_NUMS[@]}"; do
        if [ "${AVAIL_NUMS[$i]}" = "$t" ] || [ "${AVAIL_NAMES[$i]}" = "$t" ] || [ "${AVAIL_BASES[$i]}" = "$t" ]; then
          add_test "$i"; matched=1
        fi
      done ;;
  esac
  if [ "$matched" = 0 ]; then
    if [ "$noglob_was" = 0 ]; then set +f; fi
    die_unknown_test "$tok"
  fi
done
if [ "$noglob_was" = 0 ]; then set +f; fi

echo "resolved tests ($P, ${#RESOLVED_NUMS[@]}): ${RESOLVED_LABELS[*]}"

if [ "$PLAN" = 1 ]; then
  # shellcheck source=benchmarks/lib/plan.sh
  source "$D/lib/plan.sh"
  _PLAN_SUITE_TF=$(mktemp)
  _PLAN_SUITE_PREP=$(mktemp)
  trap 'rm -f "${_PLAN_SUITE_TF:-}" "${_PLAN_SUITE_PREP:-}"' EXIT
  export PLAN_SEEN_PREP="$_PLAN_SUITE_PREP"
  echo "=== SUITE PLAN: $P (${#RESOLVED_NUMS[@]} test(s)${PROFILE:+, profile: $PROFILE}) ==="
  failed=""
  prev_wrote=0; prev_name=""
  for t in "${RESOLVED_NUMS[@]}"; do
    echo
    if ! env PLAN=1 PLAN_CHILD=1 PLAN_TIME_FILE="$_PLAN_SUITE_TF" PREV_PHASE_WROTE="$prev_wrote" PREV_PHASE_NAME="$prev_name" \
         "$D/lib/run.sh" "$P" "$t" ${args[@]+"${args[@]}"}; then
      failed="$failed $t"
      if [ "${CONTINUE:-0}" != 1 ]; then break; fi
    else
      case "$t" in
        01|03|05|06|07|09|10) prev_wrote=1; prev_name="test-$t" ;;
        02|04|08|16) prev_wrote=0; prev_name="test-$t" ;;
      esac
    fi
  done
  IFS='|' read -r pmin pmax mmin mmax put mut <<< "$(plan_sum_file "$_PLAN_SUITE_TF")"
  tut=$(plan_merge_csv "$put" "$mut")
  nrest=$(( ${#RESOLVED_NUMS[@]} - 1 )); rest_s=$((nrest * REST))
  echo
  if [ "$REST" -gt 0 ] && [ "$nrest" -gt 0 ]; then
    echo "Rest between tests: ${REST}s x $nrest = $(awk -v s="$rest_s" 'BEGIN { printf "%.1f h", s / 3600 }') (REST=0 = off)"
  fi
  echo "Estimated suite total time: $(plan_fmt_est $((pmin + mmin + rest_s)) $((pmax + mmax + rest_s)) "$tut")"
  echo "PLAN=1: plan only, nothing was run."
  if [ -n "$failed" ]; then
    echo "FAILED plan for tests:$failed" >&2
    exit 1
  fi
  exit 0
fi

failed=""
prev_wrote=0; prev_name=""
first=1
for t in "${RESOLVED_NUMS[@]}"; do
  if [ "$first" = 0 ]; then rest_pause "$REST" "$P test $t"; fi
  first=0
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
if [ -n "$failed" ]; then
  echo "FAILED tests:$failed"
  exit 1
fi
