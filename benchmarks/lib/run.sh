#!/usr/bin/env bash
# elbencho benchmark runner.
#   usage: run.sh <protocol> <test-id> [KEY=VALUE ...]
#   protocol: nfs | xfs | raw-block | s3
#   test-id:  01..19, pgd, deploy (see benchmarks/README.md or run with --help)
# All tunables can be given as KEY=VALUE arguments or as environment variables.
set -euo pipefail

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPO_DIR=$(cd "$BENCH_DIR/.." && pwd)

log()  { if [ "${PLAN_QUIET_LOG:-0}" = 1 ]; then return 0; fi; printf '\033[1;34m[bench]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[bench] WARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[bench] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Source engine modules in deterministic order (pure function/constant definitions).
for _mod in help profile plan params summary report sweeps deploy exec metrics dataset provenance rest; do
  # shellcheck disable=SC1090
  source "$BENCH_DIR/lib/$_mod.sh"
done
unset _mod

# Handle -h / --help / --help-adv before validating args, protocol, or cluster tools.
_HELP_MODE=$(help_flag_in "$@")
if [ -n "$_HELP_MODE" ]; then
  _hp=(); for _ha in "$@"; do
    case "$_ha" in -*|*=*) continue ;; *) _hp+=("$_ha") ;; esac
  done
  help_run "$_HELP_MODE" "${_hp[0]:-}" "${_hp[1]:-}"
  exit 0
fi

[ $# -ge 2 ] || die "usage: run.sh <nfs|xfs|raw-block|s3> <test-id> [KEY=VALUE ...] (use --help for options)"
PROTO=$1; TEST=$2; shift 2
for kv in "$@"; do
  [[ $kv == *=* ]] || die "arguments must be KEY=VALUE, got '$kv'"
  export "${kv?}"
done
[ -f "$BENCH_DIR/$PROTO/profile.env" ] || die "unknown protocol '$PROTO'"

load_profile run
: "${PLAN:=0}"
if [ -n "${MATRIX_PLAN:-}" ]; then
  case "$MATRIX_PLAN" in 0|1) ;; *) die "MATRIX_PLAN must be 0 or 1, got '$MATRIX_PLAN'" ;; esac
  if [ "$MATRIX_PLAN" = 1 ]; then PLAN=1; PLAN_VIA_MATRIX=1; fi
fi
case "$PLAN" in 0|1) ;; *) die "PLAN must be 0 or 1, got '$PLAN'" ;; esac
USER_THREADS=${THREADS:-}; USER_BS=${BS:-}; USER_IODEPTH=${IODEPTH:-}; USER_DURATION=${DURATION:-}
if [ "$PLAN" != 1 ]; then
  command -v kubectl >/dev/null || die "kubectl not found"
  command -v helm >/dev/null || die "helm not found"
fi

init_global_defaults
init_protocol_and_test
if [ "$TEST" = 18 ]; then
  run_matrix
  exit 0
fi
validate_params

# Multi-run dispatchers (repeats, sweeps 12/17, latency curve 19).
if [ "$REPEATS" -gt 1 ] && [ -z "${REPEAT_IDX:-}" ] && ! [[ $TEST =~ ^(0[1-9]|1[0-27]|16)$ ]]; then
  warn "REPEATS=$REPEATS applies to tests 01-11, 16 and the sweeps 12/17 (test 19: one run per load) - test $TEST runs once"
fi
if [ "$REPEATS" -gt 1 ] && [ -z "${REPEAT_IDX:-}" ] && [[ $TEST =~ ^(0[1-9]|1[0-16])$ ]]; then
  run_repeats
  exit 0
fi
if [ "$TEST" = 12 ] || [ "$TEST" = 17 ]; then
  run_sweep
  exit 0
fi
if [ "$TEST" = 19 ]; then
  run_latency_curve
  exit 0
fi

# Single-run setup.
case "$PROTO" in raw-block) PSHORT=blk ;; *) PSHORT=$PROTO ;; esac
REL="$RELEASE_PREFIX-$PSHORT"
[ "$FAMILY" != s3 ] && [ "$LAYOUT" = single ] && REL="$REL-single"
FULL="$REL-elbencho"                     # chart fullname
CTL="deploy/$FULL-ctl"
if [ "$PLAN" = 1 ]; then
  RUN_ID="RUN_ID"
else
  RUN_ID="$(date +%Y%m%d-%H%M%S)"
fi
RUN_DIR="$RESULTS_DIR/$PROTO/$TEST-$TNAME/$RUN_ID"
REMOTE_DIR="/tmp/eb/$RUN_ID"
if [ "$PLAN" != 1 ]; then
  mkdir -p "$RUN_DIR"
  : > "$RUN_DIR/console.log"
fi
K="kubectl -n $NAMESPACE"
# Git Bash (Windows) rewrites arguments that look like POSIX paths ("/data" -> "C:/Program Files/Git/data") before it
# starts kubectl.exe, which breaks "kubectl exec ... /data". $K never gets a local path, so conversion is off for it
# (helm keeps it: it does get local paths). No effect on Linux / macOS / WSL.
[ -n "${MSYSTEM:-}" ] && K="env MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL=* $K"
INSTANCES=1; { [ "$FAMILY" = s3 ] || [ "$PROTO" = nfs ]; } && INSTANCES=2
# tests that load both service instances of a pod at the same time (S3 mixes, async checkpoints)
BOTH_ACTIVE=0
[ "$FAMILY" = s3 ] && [[ $TEST == 05 || $TEST == 06 || $TEST == 07 ]] && BOTH_ACTIVE=1
[ "$TEST" = 14 ] && [ "${CKPT_MODE:-sync}" = async ] && BOTH_ACTIVE=1
ONE_NODE=0   # all daemons share one RWO volume -> one node
[ "$FAMILY" != s3 ] && [ "$LAYOUT" = single ] && [ "${ACCESS_MODE:-ReadWriteOnce}" = ReadWriteOnce ] && [ "$PROTO" != nfs ] && ONE_NODE=1
VALUES="$RUN_DIR/values.yaml"

resolve_auto
init_lat_hosts
size_dataset
case "$SPREAD" in preferred|required|even|none) ;; *) die "SPREAD must be preferred | required | even | none" ;; esac
write_params_env
init_exec_flags

# Protocol tests (sourced after write_params_env so per-family defaults keep the exact params.env set).
# shellcheck disable=SC1090
source "$BENCH_DIR/lib/tests-$FAMILY.sh"
# shellcheck disable=SC1090
case "$TEST" in 14|15) source "$BENCH_DIR/lib/tests-ai.sh" ;; esac   # overrides run_test

cache_check
if [ "$PLAN" != 1 ]; then
  echo "DATASET_BYTES=$DATASET_BYTES" >> "$RUN_DIR/params.env"
fi

if [ "$PLAN" = 1 ]; then
  plan_run_single
  exit 0
fi

# A run that fails (die / Ctrl+C) skips finish: its object lists (*tree*.txt, up to 100s of MiB) are removed from the
# controller pod all the same; the other files stay there for a look.
on_fail_exit() {
  local rc=$?
  [ "$rc" = 0 ] && return 0
  ctl "rm -f $REMOTE_DIR/*tree*.txt" </dev/null >/dev/null 2>&1 || true
  printf '\033[1;33m[bench] WARNING:\033[0m run failed: its files stay in the controller pod, %s:%s\n' "$CTL" "$REMOTE_DIR" >&2
  return 0
}
deploy
trap on_fail_exit EXIT
if [ "$TEST" = deploy ]; then
  print_deploy_instructions
  exit 0
fi
aio_preflight
write_env_json
RUN_FAILED=""   # set by a test that keeps going after a failed phase, so that finish() still saves the others
run_test
finish
[ -z "$RUN_FAILED" ] || die "phase '$RUN_FAILED' failed (see above); the results of the other phases are saved"
