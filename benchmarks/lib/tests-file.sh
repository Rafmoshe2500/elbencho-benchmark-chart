# Test definitions for filesystem targets (NFS, XFS). Sourced by run.sh.
#
# Dataset: FILES files of FILE_SIZE at /data/f1../data/fN.
#   layout multi : every daemon has its own volume (XFS: own PVC, NFS: own sub dir) -> --nosvcshare,
#                  every daemon works on its full own dataset.
#   layout single: all daemons share ONE volume / directory; the dataset is split between them.

# FILES and FILE_SIZE are set by size_dataset (run.sh) from DATASET_SIZE
: "${PREP_THREADS:=8}"
: "${META_FILES:=10000}"    # test 11: files per thread (same meaning as on S3: objects per thread)
: "${META_DIRS:=}"          # test 11: directories per thread; default: one directory per 1000 files

if [ "$FILES" = 1 ]; then PATHS=/data/f1; else PATHS="/data/f[1-$FILES]"; fi

dataset_bytes() {   # what the measured phase works on (metadata test: not relevant)
  [ "$TEST" = 11 ] && { echo 0; return; }
  local one=$(( FILES * $(to_bytes "$FILE_SIZE") ))
  if [ "$LAYOUT" = multi ]; then echo $(( PODS * one )); else echo "$one"; fi
}
dataset_hint() { echo "Raise DATASET_SIZE."; }
SHARE=""; [ "$LAYOUT" = multi ] && SHARE="--nosvcshare"
TIMED=(--timelimit "$DURATION" --infloop)

verify_dataset_files() {
  local want idx i p pids=() err="$RUN_DIR/.ds-verify-err"
  want=$(to_bytes "$FILE_SIZE")
  : > "$err"
  if [ "$LAYOUT" = single ]; then
    idx=0
  else
    idx=$(sample_pod_indices "$PODS" 32)
  fi
  for i in $idx; do
    {
      local msg
      if ! msg=$(verify_files_pod "$FULL-$i" "/data/f1" "/data/f$FILES" "$want" "$want" exact); then
        printf '%s\n' "$msg" >> "$err"
      fi
    } &
    pids+=($!)
    if [ "${#pids[@]}" -ge 16 ]; then
      for p in "${pids[@]}"; do wait "$p" || true; done
      pids=()
      if [ -s "$err" ]; then break; fi
    fi
  done
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  if [ -s "$err" ]; then
    DS_VERIFY_ERR=$(head -1 "$err")
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  return 0
}

prepare() {
  # multi: every daemon has its own files, so the marker records how many daemons have them; fewer daemons
  # later find their files, more daemons need a new prepare. single: one shared set, the pod count is irrelevant.
  if [ "$PRECOND" = none ]; then
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "no (PRECOND=none)"; fi
    log "PRECOND=none: skipping dataset prepare (existing dataset files required)"
    return 0
  fi
  local sig="files=$FILES,size=$FILE_SIZE" base_valid=0 do_prep=0 cur_pc desc
  cur_pc=$(ds_get dataset-precond | tr -d '\r')
  desc="$FILES x $FILE_SIZE per $([ "$LAYOUT" = multi ] && echo daemon || echo 'shared volume')"
  if [ "$PREPARE" = always ]; then
    do_prep=1
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "yes (PREPARE=always; $desc, PRECOND=$PRECOND)"; fi
  elif [ "$PREPARE" = never ]; then
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "no (PREPARE=never)"; fi
    log "PREPARE=never: skipping dataset prepare ($sig)"
    return 0
  elif need_prepare_pods dataset "$sig"; then
    do_prep=1
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "yes (marker missing/changed for $sig, pods=$PODS; $desc, PRECOND=$PRECOND)"; fi
  elif [ "${PLAN:-0}" = 1 ]; then
    base_valid=1
    if precond_marker_ok; then
      if plan_marker_is_simulated dataset; then
        plan_add_prep_note "no (prepared earlier in this plan: $sig)"
      else
        plan_add_prep_note "no (marker matches $sig$([ "$PROTO" = xfs ] && echo ", precond=${cur_pc:-fill}"); files not exec-verified in PLAN=1)"
      fi
    else
      plan_add_prep_note "yes (base marker matches $sig, precond=${cur_pc:-fill}, requested PRECOND=$PRECOND)"
      do_prep=1
    fi
  elif ! verify_dataset_files; then
    warn "dataset validation failed ($DS_VERIFY_ERR) - preparing again"
    do_prep=1
  else
    base_valid=1
    if precond_marker_ok; then
      log "dataset already prepared and verified ($sig$([ "$PROTO" = xfs ] && echo ", precond=${cur_pc:-fill}")) - skipping (PREPARE=always to force)"
    else
      log "dataset prepared ($sig, precond=${cur_pc:-fill}) but PRECOND=$PRECOND requested - running preconditioning"
      do_prep=1
    fi
  fi
  if [ "$do_prep" = 1 ]; then
    if [ "$PRECOND" = fill ]; then
      log "preparing dataset: $desc"
      PROG_MIB=$(( FILES * $(to_bytes "$FILE_SIZE") / 1048576 * $([ "$LAYOUT" = multi ] && echo "$PODS" || echo 1) ))
      eb prepare 0 ELBENCHO_HOSTS -w --trunctosize -t "$PREP_THREADS" -s "$FILE_SIZE" -b 1m --direct $SHARE "$PATHS"
      PRECOND_STATE="fill"
    else
      run_precond "$base_valid" "$desc" -- -s "$FILE_SIZE" $SHARE "$PATHS"
    fi
    ds_set dataset "$sig,pods=$([ "$LAYOUT" = multi ] && echo "$PODS" || echo 0)"
    if [ "$PROTO" = xfs ]; then ds_set_extra dataset-precond "$PRECOND_STATE"; fi
  fi
}

case "$TEST" in 01|09) [ "$WRITE_MODE" = overwrite ] || die "$PROTO test $TEST: WRITE_MODE=fresh applies to test 03 only (random small writes into new files measure the allocation of sparse files, not a write rate) - run 03 with WRITE_MODE=fresh" ;; esac

run_test() {
  local io=(-t "$THREADS" --iodepth "$IODEPTH" -s "$FILE_SIZE" --direct $SHARE)
  case "$TEST" in
    01|09) prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -w --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    02|08) prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -r --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    03)    if [ "$WRITE_MODE" = fresh ]; then
             if [ "$PROTO" = xfs ] && [ "$PRECOND" != fill ]; then
               warn "PRECOND=$PRECOND does not apply to xfs test 03 with WRITE_MODE=fresh (files are removed before writing)"
             fi
             # new files: the filesystem allocates every block (and a thin volume its backing store) while writing.
             # The dataset files are removed first (not measured) and written ONCE, at most DURATION s; no loop,
             # because a second pass would be an overwrite. The read tests prepare the dataset again afterwards.
             log "WRITE_MODE=fresh: removing the dataset files, then writing them as new files (once, at most ${DURATION}s)"
             local i p n=$PODS pids=(); [ "$LAYOUT" = single ] && n=1   # single: one shared volume
             if [ "${PLAN:-0}" = 1 ]; then
               plan_add_prep_note "yes (WRITE_MODE=fresh: removes /data/f[0-9]* on $n daemon(s) before writing)"
               plan_note "fresh: would remove /data/f[0-9]* on $n daemon(s) before writing"
             else
               for i in $(seq 0 $((n - 1))); do $K exec "$FULL-$i" -c elbencho -- sh -c 'rm -f /data/f[0-9]*' & pids+=($!); done
               for p in "${pids[@]}"; do wait "$p" || die "WRITE_MODE=fresh: removing the old files failed - the write would overwrite them"; done
             fi
             ds_set dataset "fresh-$RUN_ID"
             eb "$TNAME" 1 ELBENCHO_HOSTS -w -b "$BS" "${io[@]}" --timelimit "$DURATION" "$PATHS"
           else
             prepare   # overwrite: the files exist, the test rewrites them (no allocation)
             eb "$TNAME" 1 ELBENCHO_HOSTS -w -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS"
           fi ;;
    04)    prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -r -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    05|06|07)
           prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -w --rwmixpct "$READ_PCT" --rand -b "$BS_MIX" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    10)    prepare
           lat_log
           eb lat-randread  1 "$LAT_HOSTS" -r --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS"
           eb lat-randwrite 1 "$LAT_HOSTS" -w --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    11)    # META_FILES per thread, spread over META_DIRS directories of every thread (elbencho -n dirs, -N files per dir)
           local d=${META_DIRS:-$(( (META_FILES + 999) / 1000 ))}; [ "$d" -ge 1 ] 2>/dev/null || d=1
           local per=$(( (META_FILES + d - 1) / d ))
           log "metadata: $d directory(s) x $per files per thread = $((d * per)) files per thread"
           local m=(-t "$THREADS" -n "$d" -N "$per" -s 0 /data)
           eb meta-create 1 ELBENCHO_HOSTS -d -w "${m[@]}"
           eb meta-stat   1 ELBENCHO_HOSTS --stat "${m[@]}"
           eb meta-delete 1 ELBENCHO_HOSTS -F -D "${m[@]}" ;;
  esac
}
