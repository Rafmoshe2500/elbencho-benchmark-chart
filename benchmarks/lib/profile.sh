# Named profile loader (benchmarks/profiles/{quick,standard,research}.env).
# Pure KEY=VALUE files are parsed (not sourced) so explicit CLI args and env vars always win.
# Precedence (highest to lowest):
#   1. CLI KEY=VALUE arguments
#   2. Environment variables
#   3. PROFILE (benchmarks/profiles/<name>.env)
#   4. Protocol defaults (benchmarks/<proto>/profile.env) and per-test defaults
#      (exception: tests 18 / pgd keep their own WARMUP / DURATION defaults - a profile does not set them)
#   5. Global defaults (benchmarks/lib/run.sh)
#
# Caller must set BENCH_DIR (the benchmarks/ directory). Uses log/die if defined.

_profile_die() {
  if declare -F die >/dev/null 2>&1; then
    die "$*"
  else
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
  fi
}

_profile_log() {
  if declare -F log >/dev/null 2>&1; then
    log "$*"
  else
    printf '[profile] %s\n' "$*" >&2
  fi
}

# load_profile <run|suite|validate> [name]
load_profile() {
  local scope=${1:-run} name=${2-${PROFILE:-}}
  if [ -z "$name" ]; then
    return 0
  fi
  case "$name" in
    quick|standard|research) ;;
    *) _profile_die "PROFILE must be quick, standard or research, got '$name'" ;;
  esac
  local pf="$BENCH_DIR/profiles/$name.env"
  if [ ! -f "$pf" ]; then
    _profile_die "profile file not found: $pf"
  fi
  if [ "$scope" = run ] && [ "${PROFILE_APPLIED:-}" = "$name" ]; then
    export PROFILE="$name"
    return 0
  fi

  local line k v
  local applied=() overridden=() skipped=()
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [[ $line =~ ^[[:space:]]*($|#) ]]; then
      continue
    fi
    if ! [[ $line =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      _profile_die "invalid line in $pf: '$line' (expected KEY=VALUE)"
    fi
    k=${BASH_REMATCH[1]}
    v=${BASH_REMATCH[2]}
    if [[ $v == \"*\" ]]; then
      v=${v#\"}; v=${v%\"}
    elif [[ $v == \'*\' ]]; then
      v=${v#\'}; v=${v%\'}
    fi

    if [ "$scope" = validate ]; then
      continue
    fi
    if [ "$scope" = suite ]; then
      if [ "$k" = TESTS ] || [ "$k" = REST ]; then
        if [ -z "${!k:-}" ]; then
          printf -v "$k" '%s' "$v"
          applied+=("$k=$v")
        else
          overridden+=("$k")
        fi
      fi
      continue
    fi
    # scope = run
    if [ "$k" = TESTS ]; then
      continue
    fi
    if [ -n "${!k:-}" ]; then
      overridden+=("$k")
    elif [ "$k" = PRECOND ] && [ "$v" != fill ] && [ "${PROTO:-}" != raw-block ]; then
      skipped+=("$k=$v (raw-block only)")
    elif [[ $k == WARMUP || $k == DURATION ]] && [[ ${TEST:-} == 18 || ${TEST:-} == pgd ]]; then
      # the S3 matrix has its own timing defaults (DURATION=600 per cell, WARMUP=0): a profile does not change them
      skipped+=("$k=$v (test ${TEST} keeps its own default)")
    else
      export "$k=$v"
      applied+=("$k=$v")
    fi
  done < "$pf"

  if [ "$scope" = run ]; then
    export PROFILE="$name" PROFILE_APPLIED="$name"
    local msg="profile '$name':"
    if [ "${#applied[@]}" -gt 0 ]; then
      msg="$msg set ${applied[*]}"
    else
      msg="$msg no values applied"
    fi
    if [ "${#overridden[@]}" -gt 0 ]; then
      msg="$msg (kept explicit: ${overridden[*]})"
    fi
    if [ "${#skipped[@]}" -gt 0 ]; then
      msg="$msg (skipped: ${skipped[*]})"
    fi
    _profile_log "$msg"
  elif [ "$scope" = suite ] && [ "${#applied[@]}" -gt 0 ]; then
    printf '[suite] profile '\''%s'\'': default %s\n' "$name" "${applied[*]}"
  fi
  return 0
}
