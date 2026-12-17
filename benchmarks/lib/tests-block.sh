# Test definitions for raw block devices (volumeMode: Block, no filesystem). Sourced by run.sh.
#
# The device is /dev/elbencho in every daemon. Without DEV_SIZE the whole device is used.
#   layout multi : every daemon has its own device -> --nosvcshare (each daemon covers its full device)
#   layout single: all daemons (same node) share ONE device; the device range is split between them.
# WARNING: these tests overwrite the whole device.

: "${PREP_THREADS:=8}"

DEV=/dev/elbencho

dataset_bytes() {   # the tested range of every device
  local one; one=$(to_bytes "${DEV_SIZE:-$PVC_SIZE}")
  if [ "$LAYOUT" = multi ]; then echo $(( PODS * one )); else echo "$one"; fi
}
dataset_hint() { echo "Raise DATASET_SIZE."; }
SHARE=""; [ "$LAYOUT" = multi ] && SHARE="--nosvcshare"
SIZE=(); [ -n "$DEV_SIZE" ] && SIZE=(-s "$DEV_SIZE")   # DEV_SIZE is set by size_dataset (run.sh) from DATASET_SIZE
TIMED=(--timelimit "$DURATION" --infloop)

block_pvc_uids() {
  local tmo=()
  if [ "${PLAN:-0}" = 1 ]; then
    command -v kubectl >/dev/null 2>&1 || return 0
    tmo=(--request-timeout=10s)
  fi
  if [ "$LAYOUT" = single ]; then
    local uid
    uid=$($K get "pvc/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.metadata.uid}' 2>/dev/null | tr -d '\r' || true)
    if [ -n "$uid" ]; then echo "single=$uid"; fi
    return 0
  fi
  local vname
  vname=$($K get "statefulset/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.volumeClaimTemplates[0].metadata.name}' 2>/dev/null | tr -d '\r' || true)
  : "${vname:=elbencho-storage}"
  { $K get pvc -l "app.kubernetes.io/instance=$REL" ${tmo[@]+"${tmo[@]}"} --no-headers -o 'custom-columns=N:.metadata.name,U:.metadata.uid' 2>/dev/null | tr -d '\r' \
    | awk -v pfx="$vname-$FULL-" -v n="$PODS" '
        index($1, pfx) == 1 {
          idx = substr($1, length(pfx) + 1)
          if (idx ~ /^[0-9]+$/ && idx + 0 < n && $2 != "" && $2 != "<none>") print idx + 0, idx "=" $2
        }' | sort -n | awk '{ printf "%s%s", (NR > 1 ? "," : ""), $2 } END { if (NR) printf "\n" }'; } || true
}

verify_dataset_block() {
  local saved cur mismatch want idx i p pids=() err="$RUN_DIR/.ds-verify-err"
  saved=$(ds_get dataset-pvc-uids | tr -d '\r')
  cur=$(block_pvc_uids)
  if [ -z "$cur" ]; then
    DS_VERIFY_ERR="could not read current PVC UIDs"
    return 1
  fi
  # A marker written before the UID check existed has no UIDs: adopt the current ones (after the size check
  # below) instead of re-preparing whole devices once after an upgrade.
  DS_ADOPT_UIDS=""
  if [ -z "$saved" ]; then DS_ADOPT_UIDS=$cur; saved=$cur; fi
  mismatch=$(awk -v saved="$saved" -v cur="$cur" -v layout="$LAYOUT" -v pods="$PODS" '
    BEGIN {
      ns = split(saved, sa, ",")
      for (i = 1; i <= ns; i++) { split(sa[i], kv, "="); if (kv[1] != "") s[kv[1]] = kv[2] }
      nc = split(cur, ca, ",")
      for (i = 1; i <= nc; i++) { split(ca[i], kv, "="); if (kv[1] != "") c[kv[1]] = kv[2] }
      if (layout == "single") {
        if (c["single"] == "") { print "shared PVC UID missing"; exit }
        if (s["single"] != c["single"]) { print "shared PVC UID changed (" s["single"] " -> " c["single"] ")"; exit }
        exit
      }
      for (i = 0; i < pods + 0; i++) {
        k = i ""
        if (!(k in c) || c[k] == "") { print "pod " i " PVC UID missing"; exit }
        if (!(k in s) || s[k] == "") { print "pod " i " PVC UID not recorded in marker"; exit }
        if (s[k] != c[k]) { print "pod " i " PVC UID changed (" s[k] " -> " c[k] ")"; exit }
      }
    }')
  if [ -n "$mismatch" ]; then
    DS_VERIFY_ERR="$mismatch"
    return 1
  fi
  want=$(to_bytes "${DEV_SIZE:-${PVC_SIZE:-0}}" 2>/dev/null || echo 0)
  [[ $want =~ ^[0-9]+$ ]] || want=0
  : > "$err"
  if [ "$LAYOUT" = single ]; then
    idx=0
  else
    idx=$(sample_pod_indices "$PODS" 32)
  fi
  for i in $idx; do
    {
      local out
      out=$($K exec --request-timeout=15s "$FULL-$i" -c elbencho -- bash -c \
        'if command -v blockdev >/dev/null 2>&1; then blockdev --getsize64 /dev/elbencho 2>/dev/null || echo ERR; else echo NOBLOCKDEV; fi' \
        </dev/null 2>/dev/null | tr -d '\r') || out=EXECERR
      if [ "$out" = NOBLOCKDEV ]; then
        :
      elif ! [[ $out =~ ^[0-9]+$ ]]; then
        echo "$FULL-$i: blockdev --getsize64 $DEV failed ($out)" >> "$err"
      elif [ "$out" -lt "$want" ]; then
        echo "$FULL-$i: $DEV is $out bytes, smaller than expected $want bytes" >> "$err"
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
  # Fill/precondition the device: reads from never-written (thin) blocks are unrealistically fast.
  if [ "$PRECOND" = none ]; then
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "no (PRECOND=none)"; fi
    log "PRECOND=none: skipping device preconditioning"
    return 0
  fi
  local sig="dev=${DEV_SIZE:-full}" base_valid=0 do_prep=0 uids cur_pc desc
  cur_pc=$(ds_get dataset-precond | tr -d '\r')
  desc="${DEV_SIZE:-whole} device per $([ "$LAYOUT" = multi ] && echo daemon || echo 'shared target')"
  if [ "$PREPARE" = always ]; then
    do_prep=1
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "yes (PREPARE=always; $desc, PRECOND=$PRECOND)"; fi
  elif [ "$PREPARE" = never ]; then
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "no (PREPARE=never)"; fi
    log "PREPARE=never: skipping device preconditioning ($sig)"
    return 0
  elif need_prepare_pods dataset "$sig"; then
    do_prep=1
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "yes (marker missing/changed for $sig, pods=$PODS; $desc, PRECOND=$PRECOND)"; fi
  elif [ "${PLAN:-0}" = 1 ]; then
    local uid_err=""
    if ! plan_marker_is_simulated dataset; then
      local psaved pcur
      psaved=$(ds_get dataset-pvc-uids | tr -d '\r')
      pcur=$(block_pvc_uids)
      if [ -n "$psaved" ] && [ -n "$pcur" ]; then
        uid_err=$(awk -v saved="$psaved" -v cur="$pcur" -v layout="$LAYOUT" -v pods="$PODS" '
          BEGIN {
            ns = split(saved, sa, ","); for (i = 1; i <= ns; i++) { split(sa[i], kv, "="); if (kv[1] != "") s[kv[1]] = kv[2] }
            nc = split(cur, ca, ","); for (i = 1; i <= nc; i++) { split(ca[i], kv, "="); if (kv[1] != "") c[kv[1]] = kv[2] }
            if (layout == "single") { if (s["single"] != c["single"]) print "shared PVC UID changed"; exit }
            for (i = 0; i < pods + 0; i++) { k = i ""; if (s[k] != c[k]) { print "pod " i " PVC UID changed"; exit } }
          }')
      fi
    fi
    if [ -n "$uid_err" ]; then
      do_prep=1
      plan_add_prep_note "yes ($uid_err; $desc, PRECOND=$PRECOND)"
    else
      base_valid=1
      if precond_marker_ok; then
        if plan_marker_is_simulated dataset; then
          plan_add_prep_note "no (prepared earlier in this plan: $sig)"
        else
          plan_add_prep_note "no (marker matches $sig, precond=${cur_pc:-fill}; device size not exec-verified in PLAN=1)"
        fi
      else
        plan_add_prep_note "yes (base marker matches $sig, precond=${cur_pc:-fill}, requested PRECOND=$PRECOND)"
        do_prep=1
      fi
    fi
  elif ! verify_dataset_block; then
    warn "device validation failed ($DS_VERIFY_ERR) - preparing again"
    do_prep=1
  else
    base_valid=1
    if [ -n "${DS_ADOPT_UIDS:-}" ]; then
      log "dataset marker has no PVC UIDs yet (older run) - recording the current ones"
      ds_set_extra dataset-pvc-uids "$DS_ADOPT_UIDS"
    fi
    if precond_marker_ok; then
      log "device already preconditioned and verified ($sig, precond=${cur_pc:-fill}) - skipping (PREPARE=always to force)"
    else
      log "device prepared ($sig, precond=${cur_pc:-fill}) but PRECOND=$PRECOND requested - running preconditioning"
      do_prep=1
    fi
  fi
  if [ "$do_prep" = 1 ]; then
    if [ "$PRECOND" = fill ]; then
      log "preconditioning: sequential write of the $desc"
      eb prepare 0 ELBENCHO_HOSTS -w -t "$PREP_THREADS" -b 1m --direct ${SIZE[@]+"${SIZE[@]}"} $SHARE "$DEV"
      PRECOND_STATE="fill"
    else
      run_precond "$base_valid" "$desc" -- ${SIZE[@]+"${SIZE[@]}"} $SHARE "$DEV"
    fi
    ds_set dataset "$sig,pods=$([ "$LAYOUT" = multi ] && echo "$PODS" || echo 0)"
    ds_set_extra dataset-precond "$PRECOND_STATE"
    if [ "${PLAN:-0}" != 1 ]; then
      uids=$(block_pvc_uids)
      if [ -n "$uids" ]; then
        ds_set_extra dataset-pvc-uids "$uids"
      else
        warn "could not read PVC UIDs to record in the dataset marker"
      fi
    fi
  fi
}

[ "$WRITE_MODE" = overwrite ] || die "raw-block: WRITE_MODE=fresh does not apply (a device has no allocation the test could start from) - the write tests always overwrite the preconditioned device"

run_test() {
  local io=(-t "$THREADS" --iodepth "$IODEPTH" --direct ${SIZE[@]+"${SIZE[@]}"} $SHARE)
  case "$TEST" in
    01|09) prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -w --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$DEV" ;;
    02|08) prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -r --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$DEV" ;;
    03)    prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -w -b "$BS" "${io[@]}" "${TIMED[@]}" "$DEV" ;;
    04)    prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -r -b "$BS" "${io[@]}" "${TIMED[@]}" "$DEV" ;;
    05|06|07)
           prepare; eb "$TNAME" 1 ELBENCHO_HOSTS -w --rwmixpct "$READ_PCT" --rand -b "$BS_MIX" "${io[@]}" "${TIMED[@]}" "$DEV" ;;
    10)    prepare
           lat_log
           eb lat-randread  1 "$LAT_HOSTS" -r --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$DEV"
           eb lat-randwrite 1 "$LAT_HOSTS" -w --rand -b "$BS" "${io[@]}" "${TIMED[@]}" "$DEV" ;;
    11)    die "test 11 (metadata) needs a filesystem - not applicable to raw block devices" ;;
  esac
}
