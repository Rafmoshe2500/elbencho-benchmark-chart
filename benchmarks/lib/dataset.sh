# Dataset sizing, markers, verification, preconditioning, cache check, and AIO preflight. Sourced by run.sh.

# ------------------------------------------------------------ dataset size ---
# DATASET_SIZE is the total of all daemons. The runner derives everything else:
#   nfs / xfs : FILES = size per daemon / FILE_SIZE (default 64g; smaller datasets get one smaller file)
#   raw block : DEV_SIZE = size per daemon (the tested range of every device)
#   s3        : objects per thread = DATASET_SIZE / (OBJ_SIZE x daemons x threads); mixes: DATASET_SIZE / avg size
# nfs/xfs/raw-block keep ONE dataset per deployment for all tests, so switching tests does not prepare again.
# Layout multi splits it over the daemons (DATASET_PODS = the largest pod count of a sweep), layout single is one
# shared set. xfs / raw-block volumes (PVC_SIZE) are sized to hold it, unless PVC_SIZE is given.
size_dataset() {
  local units=1 total pu cap gib=1073741824 mib=1048576
  if [ "$FAMILY" = s3 ]; then
    local pt=${THREADS:-1} ob
    [ "${PREP_MIN_THREADS:-0}" -gt "$pt" ] 2>/dev/null && pt=$PREP_MIN_THREADS
    case "$TEST" in
      01|02|08|09|05|06|07) : "${DATASET_SIZE:=16g}" ;;
      03|04|16)             : "${DATASET_SIZE:=4t}" ;;
      pgd) local lo hi; read -r lo hi <<< "$(pgd_range "$OBJ_CLASS")"
           PGD_OBJECTS=$(pgd_objects "$OBJ_CLASS" "$PODS" "$THREADS")
           log "dataset: $PGD_OBJECTS $OBJ_CLASS objects of $(hr "$lo") - $(hr "$hi") (random), ~$(hr $(( PGD_OBJECTS * (lo + hi) / 2 ))), $(( PGD_OBJECTS / (PODS * THREADS) )) per thread; mode $MATRIX_MODE$([ "$MATRIX_MODE" = time ] && echo " (${DURATION}s per run)")"
           return 0 ;;
      *) return 0 ;;
    esac
    total=$(to_bytes "$DATASET_SIZE")
    if [[ $TEST =~ ^0[5-7]$ ]]; then
      MIX_OBJECTS=$(( total / $(mix_avg "$BS_MIX") )); [ "$MIX_OBJECTS" -ge 100 ] || MIX_OBJECTS=100
      log "dataset: $(hr "$total") = $MIX_OBJECTS objects of $BS_MIX"
    else
      ob=$(to_bytes "$OBJ_SIZE"); OBJECTS=$(( total / ob / (PODS * pt) )); [ "$OBJECTS" -ge 1 ] || OBJECTS=1
      log "dataset: $(hr "$total") = $OBJECTS objects of $OBJ_SIZE per thread x $((PODS * pt)) threads$([ "$pt" != "$THREADS" ] && echo " (prepared for the largest step, THREADS=$pt)")"
    fi
    return 0
  fi
  : "${DATASET_SIZE:=4t}"
  [ "$LAYOUT" = multi ] && units=${DATASET_PODS:-$PODS}
  total=$(to_bytes "$DATASET_SIZE")
  pu=$(( total / units / mib * mib ))
  if [ "$FAMILY" = file ]; then
    if [ "$PROTO" = xfs ] && [ -n "${PVC_SIZE:-}" ]; then
      cap=$(( $(to_bytes "$PVC_SIZE") * 90 / 100 / mib * mib ))
      [ "$pu" -gt "$cap" ] && { warn "PVC_SIZE=$PVC_SIZE holds only $(hr "$cap") per daemon - the dataset is smaller than wanted ($(hr "$pu"))"; pu=$cap; }
    fi
    : "${FILE_SIZE:=64g}"
    if [ -z "${FILES:-}" ]; then FILES=$(( pu / $(to_bytes "$FILE_SIZE") )); [ "$FILES" -ge 1 ] || FILES=1; fi
    FILE_SIZE="$(( pu / FILES / mib ))m"          # the files together give exactly the dataset
    if [ "$PROTO" = xfs ] && [ -z "${PVC_SIZE:-}" ]; then   # + 5% and 10 GiB for the filesystem
      PVC_SIZE="$(( (FILES * $(to_bytes "$FILE_SIZE") * 105 / 100 + gib - 1) / gib + 10 ))Gi"
    fi
  else
    if [ -n "${PVC_SIZE:-}" ]; then
      cap=$(( $(to_bytes "$PVC_SIZE") / mib * mib ))
      [ "$pu" -gt "$cap" ] && { warn "PVC_SIZE=$PVC_SIZE is smaller than the wanted $(hr "$pu") per daemon - testing the whole device"; pu=$cap; }
    fi
    DEV_SIZE="$(( pu / mib ))m"
    [ -n "${PVC_SIZE:-}" ] || PVC_SIZE="$(( ($(to_bytes "$DEV_SIZE") + gib - 1) / gib ))Gi"
  fi
  local per; per=$([ "$FAMILY" = file ] && echo "$FILES file(s) of $FILE_SIZE" || echo "$DEV_SIZE")
  log "dataset: $(hr "$total") = $per per $([ "$LAYOUT" = multi ] && echo "daemon x $units" || echo "shared target")$([ "$PROTO" = nfs ] || echo ", volumes of $PVC_SIZE")"
}

# IOPS tests: how long the measured IO needs to go once through the dataset (IOPS_COVER_MIN wanted)
cover_check() {
  case "$TEST" in 01|02|05|06|08|09) ;; *) return 0 ;; esac
  [ "$WRITE_MODE" = fresh ] && [[ $TEST == 01 || $TEST == 09 ]] && return 0   # fresh: every object once
  [ "${DATASET_BYTES:-0}" -gt 0 ] || return 0
  local row; row=$(run_rows "$RUN_DIR" | head -1)
  [ -n "$row" ] || return 0
  awk -F'\t' -v d="$DATASET_BYTES" -v c="$IOPS_COVER_MIN" '{ b=$3*1048576; if (b<=0) exit
    min=d/b/60; need=b*60*c
    printf "DATASET  %.0f GiB are gone through once every %.1f min at %d MiB/s (wanted >= %s min)\n", d/1073741824, min, $3, c
    if (min < c) printf "WARNING: the same data is hit again after %.1f min. For %s min at this rate: DATASET_SIZE=%dg\n", min, c, need/1073741824+1 }'  <<< "$row"
}

# ------------------------------------------------------- dataset markers ----
ds_get() {
  if [ "${PLAN:-0}" = 1 ]; then
    if [ -n "${PLAN_SEEN_PREP:-}" ] && [ -f "$PLAN_SEEN_PREP" ]; then
      local sim
      sim=$(awk -F'|' -v r="$REL" -v k="$1" '$1 == r && $2 == k { v = $3; found = 1 } END { if (found) print v }' "$PLAN_SEEN_PREP")
      if [ -n "$sim" ]; then printf '%s\n' "$sim"; return 0; fi
    fi
    if [ "${PLAN_PVC_RECREATE:-0}" = 1 ]; then return 0; fi
    command -v kubectl >/dev/null 2>&1 || return 0
    local out
    out=$($K get "statefulset/$FULL" --request-timeout=10s -o go-template="{{index .metadata.annotations \"elbencho-bench/$1\"}}" 2>/dev/null || true)
    printf '%s\n' "$out" | sed 's/<no value>//'
    return 0
  fi
  $K get "statefulset/$FULL" -o go-template="{{index .metadata.annotations \"elbencho-bench/$1\"}}" 2>/dev/null | sed 's/<no value>//'
}
# The data content (BLOCKVARPCT: compressible / dedupable) is part of every dataset: a second marker per kind
# ("<kind>-content") records it, so that changing BLOCKVARPCT writes the dataset again.
ds_set() {
  if [ "${PLAN:-0}" = 1 ]; then
    if [ -n "${PLAN_SEEN_PREP:-}" ]; then
      printf '%s|%s|%s\n' "$REL" "$1" "$2" >> "$PLAN_SEEN_PREP"
      printf '%s|%s-content|bvp%s\n' "$REL" "$1" "${BLOCKVARPCT:-100}" >> "$PLAN_SEEN_PREP"
    fi
    return 0
  fi
  $K annotate --overwrite "statefulset/$FULL" "elbencho-bench/$1=$2" "elbencho-bench/$1-content=bvp${BLOCKVARPCT:-100}" >/dev/null
}
ds_set_extra() {
  if [ "${PLAN:-0}" = 1 ]; then
    if [ -n "${PLAN_SEEN_PREP:-}" ]; then
      printf '%s|%s|%s\n' "$REL" "$1" "$2" >> "$PLAN_SEEN_PREP"
    fi
    return 0
  fi
  $K annotate --overwrite "statefulset/$FULL" "elbencho-bench/$1=$2" >/dev/null
}
ds_content_ok() { [ "$(ds_get "$1-content")" = "bvp${BLOCKVARPCT:-100}" ] || { [ -z "$(ds_get "$1-content")" ] && [ "${BLOCKVARPCT:-100}" = 100 ]; }; }
# Evenly spaced pod indices 0..total-1 (at most max), always including 0 and total-1 when total > 1.
sample_pod_indices() {
  local total=$1 max=$2
  if [ "$total" -le "$max" ]; then
    seq 0 $((total - 1))
  elif [ "$max" -le 1 ]; then
    echo 0
  else
    awk -v n="$total" -v k="$max" 'BEGIN {
      for (j = 0; j < k; j++) {
        i = int(j * (n - 1) / (k - 1) + 0.5)
        if (!seen[i]++) print i
      }
    }'
  fi
}
DS_VERIFY_ERR=""
# Check first and last file sizes on one pod (prints the mismatch reason on failure).
verify_files_pod() {   # verify_files_pod <pod> <first> <last> <exp1_bytes> <exp2_bytes> [exact|roundup4k]
  local pod=$1 f1=$2 f2=$3 e1=$4 e2=$5 mode=${6:-exact} cmd out s1 s2
  if [ "$f1" = "$f2" ]; then
    cmd=$(printf 'timeout -s KILL 60 stat -c %%s -- %q 2>/dev/null' "$f1")
  else
    cmd=$(printf 'timeout -s KILL 60 stat -c %%s -- %q %q 2>/dev/null' "$f1" "$f2")
  fi
  if ! out=$($K exec --request-timeout=15s "$pod" -c elbencho -- bash -c "$cmd" </dev/null 2>/dev/null | tr -d '\r'); then
    echo "$pod: failed to stat $f1 / $f2 (missing or unreachable)"
    return 1
  fi
  if [ "$f1" = "$f2" ]; then
    s1=$out; s2=$out
  else
    s1=$(printf '%s\n' "$out" | sed -n '1p')
    s2=$(printf '%s\n' "$out" | sed -n '2p')
  fi
  if ! [[ $s1 =~ ^[0-9]+$ ]] || ! [[ $s2 =~ ^[0-9]+$ ]]; then
    echo "$pod: missing or unreadable file ($f1='$s1', $f2='$s2')"
    return 1
  fi
  if [ "$mode" = roundup4k ]; then
    e1=$(( (e1 + 4095) / 4096 * 4096 ))
    e2=$(( (e2 + 4095) / 4096 * 4096 ))
  fi
  if [ "$s1" -ne "$e1" ]; then
    echo "$pod: $f1 is $s1 bytes, expected $e1"
    return 1
  fi
  if [ "$f1" != "$f2" ] && [ "$s2" -ne "$e2" ]; then
    echo "$pod: $f2 is $s2 bytes, expected $e2"
    return 1
  fi
  return 0
}
need_prepare() { # kind signature
  case "$PREPARE" in always) return 0 ;; never) return 1 ;; esac
  ds_content_ok "$1" || return 0
  [ "$(ds_get "$1")" != "$2" ]
}
need_prepare_pods() { # kind signature-without-pods: the marker is "<signature>,pods=N" (N daemons have the data)
  case "$PREPARE" in always) return 0 ;; never) return 1 ;; esac
  ds_content_ok "$1" || return 0
  local cur; cur=$(ds_get "$1")
  [ "${cur%,pods=*}" = "$2" ] || return 0
  [ "$LAYOUT" = single ] && return 1
  [ "${cur##*,pods=}" -ge "$PODS" ] 2>/dev/null && return 1
  return 0
}

# ---------------------------------------------------------- preconditioning ---
precond_marker_ok() {   # returns 0 if recorded dataset-precond satisfies requested PRECOND
  local cur; cur=$(ds_get dataset-precond | tr -d '\r')
  case "$PRECOND" in
    none)   return 0 ;;
    fill)   case "$cur" in ""|fill|seq2x|steady|steady,*|steady-unreached|steady-unreached,*) return 0 ;; esac ;;
    seq2x)  case "$cur" in seq2x) return 0 ;; esac ;;
    steady) case "$cur" in "steady,bs=$PRECOND_BS") return 0 ;; esac ;;
  esac
  return 1
}

# SNIA SSS PTS steady-state check over the last 5 rounds (space-separated IOPS):
#   max data excursion (max - min of the 5 rounds) <= 20% of the window mean, AND the excursion of the
#   least-squares line across the window (|slope| x 4 rounds) <= 10% of the mean.
# Output: "mean5 range_pct slope_pct need5|no|steady"
snia_steady_check() {
  awk -v vals="$1" '
    BEGIN {
      n = split(vals, a, " ")
      if (n < 5) { print "- - - need5"; exit }
      sum = 0
      for (i = 1; i <= 5; i++) { y[i] = a[n - 5 + i] + 0; sum += y[i] }
      mean = sum / 5
      if (mean <= 0) { printf "%.1f - - no\n", mean; exit }
      lo = y[1]; hi = y[1]; sxy = 0; sxx = 0   # x = 1..5, xbar = 3
      for (i = 1; i <= 5; i++) {
        if (y[i] < lo) lo = y[i]; if (y[i] > hi) hi = y[i]
        dx = i - 3; sxy += dx * (y[i] - mean); sxx += dx * dx
      }
      span = (sxy / sxx) * 4; if (span < 0) span = -span
      md_pct = 100 * (hi - lo) / mean   # SNIA: max - min, not the distance from the mean
      sl_pct = 100 * span / mean
      st = (md_pct <= 20 && sl_pct <= 10) ? "steady" : "no"
      printf "%.1f %.1f %.1f %s\n", mean, md_pct, sl_pct, st
    }'
}

precond_csv_stats() {   # precond_csv_stats <remote-csv> -> "iops mibs elapsed_s"
  local csv=$1
  { ctl "cat $csv" </dev/null 2>/dev/null | tr -d '\r' | awk -F, '
    NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next }
    function g(k,  kk) { kk = k; if (fb && kk ~ /\[first\]$/) sub(/\[first\]$/, "[last]", kk); return (kk in h) ? $(h[kk]) : "" }
    /^[0-9]/ {
      fb = ($(h["time ms [first]"]) + 0 == 0)
      io = g("IOPS [first]"); if (io == "") io = 0
      mb = g("MiB/s [first]"); if (mb == "") mb = 0
      ms = $(h["time ms [last]"]); if (ms == "") ms = 0
      printf "%.0f %.1f %.1f\n", io + 0, mb + 0, ms / 1000
      exit
    }'; } || true
}

# run_precond <base_valid:0|1> <desc> -- <elbencho size/share/target args...>
# Writes $RUN_DIR/precond.txt and sets PRECOND_STATE for the dataset marker.
run_precond() {
  local base_valid=$1 desc=$2 pfile="$RUN_DIR/precond.txt" tr_args=()
  shift 2
  if [ "${1:-}" = "--" ]; then shift; fi
  if [ "$FAMILY" = file ]; then tr_args=(--trunctosize); fi
  PRECOND_STATE=""
  if [ "${PLAN:-0}" = 1 ]; then
    if [ "$PRECOND" = seq2x ]; then
      eb precond-seq1 0 ELBENCHO_HOSTS -w ${tr_args[@]+"${tr_args[@]}"} -t "$PREP_THREADS" -b 128k --direct "$@"
      eb precond-seq2 0 ELBENCHO_HOSTS -w ${tr_args[@]+"${tr_args[@]}"} -t "$PREP_THREADS" -b 128k --direct "$@"
      PRECOND_STATE="seq2x"
    elif [ "$PRECOND" = steady ]; then
      if [ "$base_valid" != 1 ]; then
        eb prepare 0 ELBENCHO_HOSTS -w ${tr_args[@]+"${tr_args[@]}"} -t "$PREP_THREADS" -b 1m --direct "$@"
      fi
      local pt=${USER_THREADS:-16} pq=${USER_IODEPTH:-16}
      if [ "${AIO_EMULATE:-0}" = 1 ]; then aio_emulate pt pq; fi
      eb precond-r1 0 ELBENCHO_HOSTS -w --rand -b "$PRECOND_BS" -t "$pt" --iodepth "$pq" --direct --timelimit "$PRECOND_ROUND_S" --infloop "$@"
      if [ "$PRECOND_MAX_ROUNDS" -gt 1 ]; then
        local min_r=5
        if [ "$PRECOND_MAX_ROUNDS" -lt 5 ]; then min_r=$PRECOND_MAX_ROUNDS; fi
        PLAN_PREP_MIN=$(( PLAN_PREP_MIN + (min_r - 1) * PRECOND_ROUND_S ))
        PLAN_PREP_MAX=$(( PLAN_PREP_MAX + (PRECOND_MAX_ROUNDS - 1) * PRECOND_ROUND_S ))
        plan_note "... plus $((min_r - 1))..$((PRECOND_MAX_ROUNDS - 1)) more random-write round(s) of ${PRECOND_ROUND_S}s each (total ${min_r}..${PRECOND_MAX_ROUNDS} rounds; stops early on SNIA SSS PTS steady state)"
      fi
      PRECOND_STATE="steady,bs=$PRECOND_BS"
    fi
    return 0
  fi
  if [ "$PRECOND" = seq2x ]; then
    {
      echo "PRECOND: seq2x ($PROTO $TEST-$TNAME, $desc, 2 x sequential 128k writes)"
      echo "started_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf '%-6s %10s %10s %10s\n' pass elapsed_s IOPS MiB/s
    } > "$pfile"
    local pass stats io mb el
    for pass in 1 2; do
      log "preconditioning (seq2x): pass $pass/2, sequential 128k write ($desc)"
      eb "precond-seq$pass" 0 ELBENCHO_HOSTS -w ${tr_args[@]+"${tr_args[@]}"} -t "$PREP_THREADS" -b 128k --direct "$@"
      stats=$(precond_csv_stats "$REMOTE_DIR/precond-seq$pass.csv")
      read -r io mb el <<< "${stats:-0 0.0 0.0}"
      if ! [[ ${io:-} =~ ^[0-9]+$ ]]; then io=0; fi
      printf '%-6d %10s %10s %10s\n' "$pass" "${el:-0.0}" "$io" "${mb:-0.0}" >> "$pfile"
      ctl "rm -f $REMOTE_DIR/precond-seq$pass.*" </dev/null || true
    done
    {
      echo "verdict: complete (2x sequential 128k writes)"
      echo "finished_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } >> "$pfile"
    PRECOND_STATE="seq2x"
    log "preconditioning (seq2x) complete (see $pfile)"
    return 0
  fi
  if [ "$PRECOND" = steady ]; then
    if [ "$base_valid" != 1 ]; then
      log "preconditioning (steady): initial sequential fill before random-write rounds ($desc)"
      eb prepare 0 ELBENCHO_HOSTS -w ${tr_args[@]+"${tr_args[@]}"} -t "$PREP_THREADS" -b 1m --direct "$@"
    fi
    local pt=${USER_THREADS:-16} pq=${USER_IODEPTH:-16}
    if [ "${AIO_EMULATE:-0}" = 1 ]; then aio_emulate pt pq; fi
    log "preconditioning (steady): up to $PRECOND_MAX_ROUNDS random-write rounds of ${PRECOND_ROUND_S}s (bs=$PRECOND_BS, threads=$pt, iodepth=$pq per pod)"
    {
      echo "PRECOND: steady ($PROTO $TEST-$TNAME, $desc, bs=$PRECOND_BS, round_s=$PRECOND_ROUND_S, max_rounds=$PRECOND_MAX_ROUNDS, threads=$pt, iodepth=$pq)"
      echo "criteria: SNIA SSS PTS over last 5 rounds: range% (max - min) <= 20% of mean, slope% (|regression span across 5 rounds| / mean) <= 10%"
      echo "started_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf '%-6s %10s %10s %10s %12s %9s %9s %s\n' round elapsed_s IOPS MiB/s mean5 "range%" "slope%" status
    } > "$pfile"
    local r history="" reached=0 stats io mb el chk mean5="-" md="-" sl="-" st="-"
    for r in $(seq 1 "$PRECOND_MAX_ROUNDS"); do
      eb "precond-r$r" 0 ELBENCHO_HOSTS -w --rand -b "$PRECOND_BS" -t "$pt" --iodepth "$pq" --direct --timelimit "$PRECOND_ROUND_S" --infloop "$@"
      stats=$(precond_csv_stats "$REMOTE_DIR/precond-r$r.csv")
      read -r io mb el <<< "${stats:-0 0.0 0.0}"
      if ! [[ ${io:-} =~ ^[0-9]+$ ]]; then
        warn "precond round $r: non-integer IOPS '${io:-}' in CSV - treating as 0"
        io=0
      fi
      ctl "rm -f $REMOTE_DIR/precond-r$r.*" </dev/null || true
      history="${history:+$history }$io"
      chk=$(snia_steady_check "$history")
      read -r mean5 md sl st <<< "$chk"
      printf '%-6d %10s %10d %10s %12s %9s %9s %s\n' "$r" "${el:-0.0}" "$io" "${mb:-0.0}" "$mean5" "$md" "$sl" "$st" >> "$pfile"
      log "precond round $r/$PRECOND_MAX_ROUNDS: ${io} IOPS, ${mb:-0.0} MiB/s (mean5=$mean5, range=${md}%, slope=${sl}%, status=$st)"
      if [ "$st" = steady ]; then
        reached=1
        break
      fi
    done
    if [ "$reached" = 1 ]; then
      {
        echo "verdict: steady state reached at round $r of $PRECOND_MAX_ROUNDS (mean5=$mean5 IOPS, range=${md}%, slope=${sl}%)"
        echo "finished_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      } >> "$pfile"
      log "PRECOND=steady: reached SNIA steady state at round $r/$PRECOND_MAX_ROUNDS (mean5=$mean5 IOPS, range=${md}%, slope=${sl}%)"
      PRECOND_STATE="steady,bs=$PRECOND_BS"
    else
      {
        echo "verdict: steady state NOT reached after $PRECOND_MAX_ROUNDS round(s) (last mean5=$mean5, range=${md}%, slope=${sl}%)"
        echo "finished_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      } >> "$pfile"
      warn "PRECOND=steady: steady state NOT reached after $PRECOND_MAX_ROUNDS round(s) (see $pfile)"
      PRECOND_STATE="steady-unreached,bs=$PRECOND_BS"
    fi
  fi
  return 0
}

# ------------------------------------------------- dataset vs storage cache ---
# dataset_bytes (defined by the tests-*.sh file): bytes the measured phase works on, 0 = not relevant
cache_check() {
  DATASET_BYTES=$(dataset_bytes 2>/dev/null || echo 0)
  [ "${DATASET_BYTES:-0}" -gt 0 ] || return 0
  if [ -z "$STORAGE_CACHE" ] || [ "$CACHE_CHECK" = off ]; then
    if [ -z "$STORAGE_CACHE" ] && [ "$CACHE_CHECK" != off ] && [[ $TEST =~ ^(02|04|05|06|07|08|14|16)$ ]]; then
      warn "dataset of this test: $(hr "$DATASET_BYTES"), storage cache unknown: this read result may come from the storage cache (RAM/NVRAM/SSD tier). Set STORAGE_CACHE=<size> (controllers' DRAM + cache tier) to check it, CACHE_CHECK=off to silence"
    else
      log "dataset of this test: $(hr "$DATASET_BYTES") (set STORAGE_CACHE=<size> to check it against the storage cache)"
    fi
    return 0
  fi
  local cache ratio; cache=$(to_bytes "$STORAGE_CACHE")
  ratio=$(awk -v d="$DATASET_BYTES" -v c="$cache" 'BEGIN{ printf "%.1f", d/c }')
  if awk -v r="$ratio" -v f="$CACHE_FACTOR" 'BEGIN{ exit !(r < f) }'; then
    local msg="dataset $(hr "$DATASET_BYTES") is only ${ratio}x the storage cache ($STORAGE_CACHE), wanted >= ${CACHE_FACTOR}x: results will largely come from cache. $(dataset_hint)"
    [ "$CACHE_CHECK" = fail ] && die "$msg (CACHE_CHECK=warn to run anyway)"
    warn "$msg"
  else
    log "dataset $(hr "$DATASET_BYTES") = ${ratio}x the storage cache ($STORAGE_CACHE) - measures the media, not the cache"
  fi
}

# ------------------------------------------------------- async IO preflight ---
# elbencho uses Linux libaio for --iodepth > 1. Container runtimes can block its syscalls with a
# seccomp profile (error "Getting async IO events (io_getevents) failed ... Operation not permitted").
# Sync IO (--iodepth 1) is not affected, and N threads x iodepth 1 gives the same concurrency.
aio_emulate() {   # aio_emulate <threads-var> <iodepth-var>: iodepth N -> N x threads at iodepth 1
  local t=${!1} q=${!2}
  [ "$q" -gt 1 ] 2>/dev/null || return 0
  local n=$(( t * q )); [ "$n" -le "$AIO_MAX_THREADS" ] || n=$AIO_MAX_THREADS
  printf -v "$1" '%s' "$n"; printf -v "$2" '%s' 1
}
AIO_EMULATE=0
aio_preflight() {
  [ "$FAMILY" != s3 ] || return 0
  case "$AIO" in native) return 0 ;; emulate) AIO_EMULATE=1 ;; auto) ;; *) die "AIO must be auto | emulate | native" ;; esac
  if [ "$AIO" = auto ]; then
    # only when this run uses libaio: IODEPTH > 1 (test 15 has its own KV_IODEPTH; PRECOND=steady uses random writes)
    if [ "${IODEPTH:-1}" -le 1 ] 2>/dev/null && [ "$TEST" != 15 ] && [ "$PRECOND" != steady ]; then return 0; fi
    local script out rc
    if [ "$FAMILY" = block ]; then
      script='timeout -s KILL 120 elbencho -r --direct --iodepth 2 -s 64k -b 4k --nolive /dev/elbencho 2>&1'
    else
      script='f=/data/.aio-check-$$; timeout -s KILL 120 elbencho -w -s 64k -b 4k --nolive $f >/dev/null 2>&1 && timeout -s KILL 120 elbencho -r --direct --iodepth 2 -s 64k -b 4k --nolive $f 2>&1; rc=$?; rm -f $f; exit $rc'
    fi
    out=$($K exec "$FULL-0" -c elbencho -- sh -c "$script" 2>&1) && rc=0 || rc=$?
    if [ "$rc" = 0 ]; then
      log "async IO (libaio) works in the pods"
      return 0
    elif printf '%s' "$out" | grep -qi "async io"; then
      AIO_EMULATE=1
      warn "async IO (libaio) is blocked in the pods (usually a seccomp profile): $(printf '%s' "$out" | grep -i 'async io' | head -1 | cut -c1-200)"
    else
      warn "async IO check was inconclusive (exit $rc): $(printf '%s' "$out" | tail -1 | cut -c1-200) - continuing with native async IO"
      return 0
    fi
  fi
  if [ "$AIO_EMULATE" = 1 ]; then
    # test 15 has no THREADS/IODEPTH of its own (it emulates KV_IODEPTH inside the test)
    if [ -n "${THREADS:-}" ] && [ -n "${IODEPTH:-}" ]; then
      local t0=$THREADS q0=$IODEPTH
      aio_emulate THREADS IODEPTH
      [ "$q0" -gt 1 ] 2>/dev/null && log "emulating async IO: THREADS=$t0 x IODEPTH=$q0 -> THREADS=$THREADS IODEPTH=1 (same concurrency per pod; AIO=native to disable)"
    fi
    echo "AIO_EMULATED=1" >> "$RUN_DIR/params.env"
    warn "permanent fix: run the pods without a seccomp filter (see benchmarks/README.md, 'async IO blocked')"
  fi
}
