# PLAN=1 dry-run helpers. Shared by run.sh, run-suite.sh and compare.sh.
# PLAN=1 never writes to the cluster, never calls kubectl exec, and never writes into RESULTS_DIR.

plan_fmt_dur() {   # plan_fmt_dur <seconds> -> human-readable duration (e.g. 45s, 1m 30s, 2h 05m)
  local s=${1:-0} h m rem
  if [ "$s" -lt 60 ] 2>/dev/null; then
    printf '%ss' "$s"
  elif [ "$s" -lt 3600 ] 2>/dev/null; then
    m=$((s / 60)); rem=$((s % 60))
    if [ "$rem" -eq 0 ]; then printf '%dm' "$m"; else printf '%dm %ds' "$m" "$rem"; fi
  else
    h=$((s / 3600)); m=$(((s % 3600) / 60)); rem=$((s % 60))
    if [ "$rem" -eq 0 ]; then printf '%dh %02dm' "$h" "$m"; else printf '%dh %02dm %02ds' "$h" "$m" "$rem"; fi
  fi
}

plan_fmt_est() {   # plan_fmt_est <min_s> <max_s> <untimed_csv> [extra_note]
  local lo=${1:-0} hi=${2:-0} ut=${3:-} extra=${4:-} out
  if [ "$lo" = 0 ] && [ "$hi" = 0 ] && [ -n "$ut" ]; then
    out="untimed ($ut)"
  else
    if [ "$lo" = "$hi" ]; then
      out=$(plan_fmt_dur "$lo")
      if [ "$lo" -ge 60 ] 2>/dev/null; then out="$out (${lo}s)"; fi
    else
      out="$(plan_fmt_dur "$lo") to $(plan_fmt_dur "$hi") (${lo}s..${hi}s)"
    fi
    if [ -n "$ut" ]; then
      out="$out + untimed ($ut)"
    fi
  fi
  out="$out + deploy/overhead"
  if [ -n "$extra" ]; then
    out="$out ($extra)"
  fi
  printf '%s' "$out"
}

# Deduplicate comma-separated labels while preserving order.
plan_merge_csv() {
  awk -v a="${1:-}" -v b="${2:-}" '
    function add(s,   n, i, p) {
      n = split(s, p, ",")
      for (i = 1; i <= n; i++) if (p[i] != "" && !seen[p[i]]++) out = (out == "" ? p[i] : out "," p[i])
    }
    BEGIN { add(a); add(b); print out }'
}

# Sum a PLAN_TIME_FILE (6 tab-separated fields per line:
#   prep_min prep_max meas_min meas_max prep_untimed meas_untimed)
plan_sum_file() {   # plan_sum_file <file> -> 6 pipe-separated fields (avoids IFS tab collapsing)
  if [ ! -s "$1" ]; then
    printf '0|0|0|0||\n'
    return 0
  fi
  awk -F'\t' '
    function add(seen, arr, s,   n, i, p, k) {
      n = split(s, p, ",")
      for (i = 1; i <= n; i++) {
        k = p[i]
        if (k != "" && !seen[k]++) arr[++arr[0]] = k
      }
    }
    function join(arr,   i, r) { for (i = 1; i <= arr[0]; i++) r = (i == 1 ? arr[i] : r "," arr[i]); return r }
    {
      pmin += $1 + 0; pmax += $2 + 0; mmin += $3 + 0; mmax += $4 + 0
      add(sp, ap, $5); add(sm, am, $6)
    }
    END { printf "%.0f|%.0f|%.0f|%.0f|%s|%s\n", pmin, pmax, mmin, mmax, join(ap), join(am) }' "$1"
}

plan_emit_time() {   # plan_emit_time <prep_min> <prep_max> <meas_min> <meas_max> <prep_ut> <meas_ut>
  if [ -n "${PLAN_TIME_FILE:-}" ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$PLAN_TIME_FILE"
  fi
  return 0
}

plan_reset() {
  PLAN_STEP=0
  PLAN_PREP_MIN=0
  PLAN_PREP_MAX=0
  PLAN_MEAS_MIN=0
  PLAN_MEAS_MAX=0
  PLAN_UNTIMED_PREP=""
  PLAN_UNTIMED_MEAS=""
  PLAN_LINES=()
  PLAN_PREP_NOTES=()
  PLAN_PVC_NOTE=""
  PLAN_PVC_RECREATE=0
  PLAN_AIO_NOTE=""
  PLAN_QUIET_LOG=0
}

plan_add_untimed() {   # plan_add_untimed <prep|meas> <label>
  if [ "$1" = meas ]; then
    PLAN_UNTIMED_MEAS=$(plan_merge_csv "$PLAN_UNTIMED_MEAS" "$2")
  else
    PLAN_UNTIMED_PREP=$(plan_merge_csv "$PLAN_UNTIMED_PREP" "$2")
  fi
}

plan_add_prep_note() {
  PLAN_PREP_NOTES+=("$1")
}

plan_note() {
  PLAN_LINES+=("      $1")
}

# plan_record_step <name> <kind> <dmin> <dmax> <dlabel> <text> <prep|meas>
plan_record_step() {
  local name=$1 kind=$2 dmin=$3 dmax=$4 dlabel=$5 text=$6 bucket=$7
  PLAN_STEP=$((PLAN_STEP + 1))
  if [ "$bucket" = meas ]; then
    PLAN_MEAS_MIN=$((PLAN_MEAS_MIN + dmin))
    PLAN_MEAS_MAX=$((PLAN_MEAS_MAX + dmax))
  else
    PLAN_PREP_MIN=$((PLAN_PREP_MIN + dmin))
    PLAN_PREP_MAX=$((PLAN_PREP_MAX + dmax))
  fi
  if [ -n "$text" ]; then
    PLAN_LINES+=("$(printf '  %2d. [%s] (%s, %s) %s' "$PLAN_STEP" "$name" "$kind" "$dlabel" "$text")")
  else
    PLAN_LINES+=("$(printf '  %2d. [%s] (%s, %s)' "$PLAN_STEP" "$name" "$kind" "$dlabel")")
  fi
}

# plan_record_pair <na> <sa> <nb> <sb> <kind> <dmin> <dmax> <dlabel> <prep|meas>
plan_record_pair() {
  local na=$1 sa=$2 nb=$3 sb=$4 kind=$5 dmin=$6 dmax=$7 dlabel=$8 bucket=$9
  PLAN_STEP=$((PLAN_STEP + 1))
  if [ "$bucket" = meas ]; then
    PLAN_MEAS_MIN=$((PLAN_MEAS_MIN + dmin))
    PLAN_MEAS_MAX=$((PLAN_MEAS_MAX + dmax))
  else
    PLAN_PREP_MIN=$((PLAN_PREP_MIN + dmin))
    PLAN_PREP_MAX=$((PLAN_PREP_MAX + dmax))
  fi
  PLAN_LINES+=("$(printf '  %2d. [%s + %s] (%s, parallel, %s)' "$PLAN_STEP" "$na" "$nb" "$kind" "$dlabel")")
  PLAN_LINES+=("$(printf '      - %s: %s' "$na" "$sa")")
  PLAN_LINES+=("$(printf '      - %s: %s' "$nb" "$sb")")
}

# plan_record_multi <kind> <dmin> <dmax> <dlabel> <prep|meas> <name> <shown cmd> [<name> <shown cmd> ...]
plan_record_multi() {
  local kind=$1 dmin=$2 dmax=$3 dlabel=$4 bucket=$5 label=""; shift 5
  local a=("$@") i
  for ((i = 0; i < ${#a[@]}; i += 2)); do label="$label${label:+ + }${a[$i]}"; done
  PLAN_STEP=$((PLAN_STEP + 1))
  if [ "$bucket" = meas ]; then
    PLAN_MEAS_MIN=$((PLAN_MEAS_MIN + dmin)); PLAN_MEAS_MAX=$((PLAN_MEAS_MAX + dmax))
  else
    PLAN_PREP_MIN=$((PLAN_PREP_MIN + dmin)); PLAN_PREP_MAX=$((PLAN_PREP_MAX + dmax))
  fi
  PLAN_LINES+=("$(printf '  %2d. [%s] (%s, parallel, %s)' "$PLAN_STEP" "$label" "$kind" "$dlabel")")
  for ((i = 0; i < ${#a[@]}; i += 2)); do PLAN_LINES+=("$(printf '      - %s: %s' "${a[$i]}" "${a[$((i + 1))]}")"); done
}

# Extract --timelimit <N> and whether --infloop is present from an argument list or string.
# Prints: "<tl_or_empty> <0|1>"
plan_parse_timing() {
  local s=" $* " tl="" loop=0
  if [[ $s =~ --timelimit[[:space:]]+([0-9]+) ]]; then
    tl=${BASH_REMATCH[1]}
  fi
  if [[ $s == *" --infloop "* ]]; then
    loop=1
  fi
  printf '%s|%s\n' "$tl" "$loop"
}

plan_marker_is_simulated() {   # plan_marker_is_simulated <kind>
  if [ -n "${PLAN_SEEN_PREP:-}" ] && [ -f "$PLAN_SEEN_PREP" ]; then
    if awk -F'|' -v r="$REL" -v k="$1" '$1 == r && $2 == k { found = 1 } END { exit !found }' "$PLAN_SEEN_PREP"; then
      return 0
    fi
  fi
  return 1
}

plan_run_single() {
  plan_reset
  _PLAN_TMP=$(mktemp -d)
  trap 'rm -rf "${_PLAN_TMP:-}"' EXIT
  VALUES="$_PLAN_TMP/values.yaml"

  # Read-only PVC check (never deletes or modifies PVCs).
  pvc_reconcile
  render_values
  local val_lines
  val_lines=$(wc -l < "$VALUES" | tr -d ' ')

  # AIO check without kubectl exec.
  if [ "$FAMILY" != s3 ]; then
    case "$AIO" in
      native) PLAN_AIO_NOTE="native" ;;
      emulate)
        AIO_EMULATE=1
        if [ -n "${THREADS:-}" ] && [ -n "${IODEPTH:-}" ]; then
          aio_emulate THREADS IODEPTH
          PLAN_AIO_NOTE="emulate (THREADS=$THREADS IODEPTH=1)"
        else
          PLAN_AIO_NOTE="emulate"
        fi ;;
      auto)
        if [ "${IODEPTH:-1}" -le 1 ] 2>/dev/null && [ "$TEST" != 15 ] && [ "$PRECOND" != steady ]; then
          PLAN_AIO_NOTE="auto (not used at IODEPTH=${IODEPTH:-1})"
        else
          PLAN_AIO_NOTE="auto (not probed in PLAN=1; assumes native)"
        fi ;;
      *) die "AIO must be auto | emulate | native" ;;
    esac
  fi

  if [ "$TEST" != deploy ]; then
    RUN_FAILED=""
    PLAN_QUIET_LOG=1
    run_test
    PLAN_QUIET_LOG=0
  fi

  local hdr="PLAN: $PROTO $TEST-$TNAME"
  if [ -n "${PROFILE:-}" ]; then hdr="$hdr (profile: $PROFILE)"; fi
  if [ -n "${REPEAT_IDX:-}" ]; then hdr="$hdr [repeat $REPEAT_IDX]"; fi
  echo "=== $hdr ==="
  echo "Deployment:"
  printf '  namespace:       %s\n' "$NAMESPACE"
  printf '  release:         %s (layout: %s, instances/pod: %s)\n' "$REL" "$LAYOUT" "$INSTANCES"
  printf '  pods:            %s (spread: %s, tolerate_all: %s%s)\n' "$PODS" "$SPREAD" "$TOLERATE_ALL" "${NODE_SELECTOR:+, node_selector: $NODE_SELECTOR}"
  printf '  cpu / memory:    %s (limit: %s) / %s\n' "${CPU:-<unset>}" "$CPU_LIMIT" "${MEMORY:-<unset>}"
  if [ -n "$IMAGE_REPO$IMAGE_TAG" ]; then
    printf '  image:           %s:%s\n' "${IMAGE_REPO:-<chart default>}" "${IMAGE_TAG:-<chart default>}"
  fi
  if [ "$FAMILY" = s3 ]; then
    printf '  StorageClass:    none (S3)\n'
    printf '  PVC size:        none (S3)\n'
    printf '  S3 endpoint:     %s%s\n' "$S3_ENDPOINT" "${S3_REGION:+ (region: $S3_REGION)}"
    if [ -n "${S3_SECRET_NAME:-}" ]; then
      printf '  S3 secret:       %s (existing)\n' "$S3_SECRET_NAME"
    else
      printf '  S3 secret:       %s-s3-creds (would be created from S3_ACCESS_KEY/S3_SECRET_KEY)\n' "$REL"
    fi
    local show_bkt=${AI_BUCKET:-${BUCKETS_PATH:-$BUCKET_PREFIX-[1-$BUCKETS]}}
    if [ "$TEST" = pgd ]; then show_bkt="$BUCKET_PREFIX-matrix"; fi
    printf '  buckets:         %s (prefix: %s, count: %s)\n' "$show_bkt" "$BUCKET_PREFIX" "$BUCKETS"
  elif [ "$PROTO" = nfs ]; then
    if [ -n "${NFS_SERVER:-}" ]; then
      printf '  StorageClass:    static NFS PV (%s:%s)\n' "$NFS_SERVER" "$NFS_PATH"
      printf '  mount options:   %s\n' "$(nfs_opts)"
    else
      printf '  StorageClass:    %s (RWX NFS)\n' "$NFS_STORAGE_CLASS"
    fi
    printf '  PVC size:        %s (nominal)\n' "$PVC_SIZE"
  else
    printf '  StorageClass:    %s (access: %s)\n' "$STORAGE_CLASS" "$ACCESS_MODE"
    printf '  PVC size:        %s%s\n' "$PVC_SIZE" "${PLAN_PVC_NOTE:+ ($PLAN_PVC_NOTE)}"
  fi
  if [ -n "$PLAN_AIO_NOTE" ]; then
    printf '  AIO:             %s\n' "$PLAN_AIO_NOTE"
  fi
  printf '  keep:            %s\n' "$KEEP"
  printf '  rendered values: ok (%s lines)\n' "$val_lines"

  echo "Dataset:"
  if [ "$TEST" = deploy ]; then
    printf '  size:            %s\n' "$([ "${DATASET_BYTES:-0}" -gt 0 ] && hr "$DATASET_BYTES" || echo n/a)"
    printf '  prepare:         n/a (deploy only)\n'
  else
    if [ "${DATASET_BYTES:-0}" -gt 0 ]; then
      printf '  size:            %s' "$(hr "$DATASET_BYTES")"
      if [ "$FAMILY" = file ] && [ -n "${FILES:-}" ] && [ "$TEST" != 14 ] && [ "$TEST" != 15 ]; then
        printf ' (%s file(s) of %s per %s)' "$FILES" "$FILE_SIZE" "$([ "$LAYOUT" = multi ] && echo daemon || echo 'shared target')"
      elif [ "$FAMILY" = block ]; then
        printf ' (%s per %s)' "${DEV_SIZE:-full}" "$([ "$LAYOUT" = multi ] && echo daemon || echo 'shared target')"
      elif [ "$FAMILY" = s3 ]; then
        if [ "$TEST" = pgd ]; then
          printf ' (%s %s objects)' "$PGD_OBJECTS" "$OBJ_CLASS"
        elif [[ $TEST =~ ^0[5-7]$ ]]; then
          printf ' (%s objects of %s)' "$MIX_OBJECTS" "$BS_MIX"
        elif [ "$TEST" = 10 ]; then
          printf ' (1000 x %s per active daemon x %s)' "$BS" "$LAT_EFF_PODS"
        elif [ "$TEST" != 14 ] && [ "$TEST" != 15 ]; then
          printf ' (%s x %s per thread x %s threads)' "$OBJECTS" "$OBJ_SIZE" "$((PODS * THREADS))"
        fi
      fi
      printf '\n'
    else
      printf '  size:            n/a\n'
    fi
    if [ -n "${STORAGE_CACHE:-}" ]; then
      printf '  storage cache:   %s (factor: %sx, check: %s)\n' "$STORAGE_CACHE" "$CACHE_FACTOR" "$CACHE_CHECK"
    fi
    printf '  mode:            PREPARE=%s  PRECOND=%s  WRITE_MODE=%s%s\n' "$PREPARE" "$PRECOND" "$WRITE_MODE" "${BLOCKVARPCT:+  BLOCKVARPCT=$BLOCKVARPCT}"
    if [ "${#PLAN_PREP_NOTES[@]}" -eq 0 ]; then
      printf '  prepare:         no (test does not prepare a dataset)\n'
    elif [ "${#PLAN_PREP_NOTES[@]}" -eq 1 ]; then
      printf '  prepare:         %s\n' "${PLAN_PREP_NOTES[0]}"
    else
      printf '  prepare:\n'
      local pn
      for pn in "${PLAN_PREP_NOTES[@]}"; do
        printf '    - %s\n' "$pn"
      done
    fi
  fi

  echo "Commands:"
  if [ "${#PLAN_LINES[@]}" -eq 0 ]; then
    if [ "$TEST" = deploy ]; then
      echo "  (none - deploys daemons + controller only)"
    else
      echo "  (none)"
    fi
  else
    local ln
    for ln in "${PLAN_LINES[@]}"; do
      printf '%s\n' "$ln"
    done
  fi
  if [ "$KEEP" != 1 ] && [ "${PLAN_CHILD:-0}" != 1 ]; then
    printf '  [cleanup]        KEEP=0: would remove release %s and its volumes\n' "$REL"
  fi

  local tmin=$((PLAN_PREP_MIN + PLAN_MEAS_MIN))
  local tmax=$((PLAN_PREP_MAX + PLAN_MEAS_MAX))
  local tut
  tut=$(plan_merge_csv "$PLAN_UNTIMED_PREP" "$PLAN_UNTIMED_MEAS")
  if [ "${PLAN_CHILD:-0}" != 1 ]; then
    printf 'Estimated total time: %s\n' "$(plan_fmt_est "$tmin" "$tmax" "$tut")"
  else
    printf 'Estimated step time:  %s\n' "$(plan_fmt_est "$tmin" "$tmax" "$tut")"
  fi
  plan_emit_time "$PLAN_PREP_MIN" "$PLAN_PREP_MAX" "$PLAN_MEAS_MIN" "$PLAN_MEAS_MAX" "$PLAN_UNTIMED_PREP" "$PLAN_UNTIMED_MEAS"

  rm -rf "$_PLAN_TMP"
  _PLAN_TMP=""
  trap - EXIT
  return 0
}
