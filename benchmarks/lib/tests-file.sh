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
  local sig="files=$FILES,size=$FILE_SIZE" do_prep=0
  if need_prepare_pods dataset "$sig"; then
    do_prep=1
  elif [ "$PREPARE" = never ]; then
    log "PREPARE=never: skipping dataset prepare ($sig)"
  elif ! verify_dataset_files; then
    warn "dataset validation failed ($DS_VERIFY_ERR) - preparing again"
    do_prep=1
  else
    log "dataset already prepared and verified ($sig) - skipping (PREPARE=always to force)"
  fi
  if [ "$do_prep" = 1 ]; then
    log "preparing dataset: $FILES x $FILE_SIZE per $([ "$LAYOUT" = multi ] && echo daemon || echo 'shared volume')"
    eb prepare 0 ELBENCHO_HOSTS -w --trunctosize -t "$PREP_THREADS" -s "$FILE_SIZE" -b 1m --direct $SHARE "$PATHS"
    ds_set dataset "$sig,pods=$([ "$LAYOUT" = multi ] && echo "$PODS" || echo 0)"
  fi
}

case "$TEST" in 01|09) [ "$WRITE_MODE" = overwrite ] || die "$PROTO test $TEST: WRITE_MODE=fresh applies to test 03 only (random small writes into new files measure the allocation of sparse files, not a write rate) - run 03 with WRITE_MODE=fresh" ;; esac

run_test() {
  local io=(-t "$THREADS" --iodepth "$IODEPTH" -s "$FILE_SIZE" --direct $SHARE)
  case "$TEST" in
    01|09) prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -w --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    02|08) prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -r --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$PATHS" ;;
    03)    if [ "$WRITE_MODE" = fresh ]; then
             # new files: the filesystem allocates every block (and a thin volume its backing store) while writing.
             # The dataset files are removed first (not measured) and written ONCE, at most DURATION s; no loop,
             # because a second pass would be an overwrite. The read tests prepare the dataset again afterwards.
             log "WRITE_MODE=fresh: removing the dataset files, then writing them as new files (once, at most ${DURATION}s)"
             local i p n=$PODS pids=(); [ "$LAYOUT" = single ] && n=1   # single: one shared volume
             for i in $(seq 0 $((n - 1))); do $K exec "$FULL-$i" -c elbencho -- sh -c 'rm -f /data/f[0-9]*' & pids+=($!); done
             for p in "${pids[@]}"; do wait "$p" || die "WRITE_MODE=fresh: removing the old files failed - the write would overwrite them"; done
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
