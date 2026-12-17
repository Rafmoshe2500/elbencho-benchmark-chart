# Multi-run orchestration: S3 matrix (18), REPEATS, sweeps (12/17), latency curve (19). Sourced by run.sh.

pgd_range() {   # pgd_range <large|small> -> "min max" object size in bytes
  local r lo hi
  case "$1" in large) r=$MATRIX_LARGE ;; small) r=$MATRIX_SMALL ;; *) die "object class must be large or small, got '$1'" ;; esac
  [[ $r =~ ^[0-9.]+[kKmMgG]?[iI]?[bB]?-[0-9.]+[kKmMgG]?[iI]?[bB]?$ ]] || die "object size range must be <min>-<max>, e.g. 1m-4m, got '$r'"
  lo=$(to_bytes "${r%%-*}"); hi=$(to_bytes "${r#*-}")
  [ "$lo" -ge 1 ] && [ "$hi" -ge "$lo" ] || die "object size range '$r': min must be >= 1 byte and <= max"
  echo "$lo $hi"
}
pgd_objects() {   # pgd_objects <large|small> <pods> <threads> -> objects of the cell
  local per min max w f
  case "$1" in
    large) per=$MATRIX_LARGE_OBJS min=$MATRIX_LARGE_MIN max=$MATRIX_LARGE_MAX ;;
    small) per=$MATRIX_SMALL_OBJS min=$MATRIX_SMALL_MIN max=$MATRIX_SMALL_MAX ;;
  esac
  w=$(( $2 * $3 )); f=$(( w * per ))
  [ "$f" -ge "$min" ] || f=$min; [ "$f" -le "$max" ] || f=$max; [ "$f" -ge "$w" ] || f=$w
  echo "$f"
}
# One row per test (= operation of a cell) in the matrix CSV. Latencies in ms:
#   lat_*   per object, the whole operation as the application sees it (elbencho "Objects latency")
#   clat_*  per S3 request: completion latency from sending the request to the end of the response (elbencho
#           "IO latency"; DELETE has one request per object and elbencho measures it once: clat = lat)
#   storage_lat_*  the storage system's own latency (STORAGE_LAT_CMD or Prometheus, see README); empty if not set
#   client_cpu_util_pct  CPU use of the load generator nodes during the phase (elbencho --cpu, /proc/stat)
#   pod_cpu_*  CPU the elbencho containers used themselves (cgroup counters, see cpu_end)
MATRIX_HDR="test_no,matrix_id,operation,size_class,object_size_range,pods,threads_per_pod,total_threads,run_mode,dataset_objects,objects,total_mib,avg_object_kib,elapsed_s,ops_per_s,mib_per_s,lat_avg_ms,lat_min_ms,lat_max_ms,lat_p50_ms,lat_p90_ms,lat_p99_ms,lat_p99_9_ms,clat_avg_ms,clat_min_ms,clat_max_ms,clat_p50_ms,clat_p90_ms,clat_p99_ms,clat_p99_9_ms,storage_lat_avg_ms,storage_lat_p50_ms,storage_lat_p90_ms,storage_lat_p99_ms,client_cpu_util_pct,pod_cpu_avg_cores,pod_cpu_busiest_cores,pod_cpu_busiest_pct,pod_cpu_throttled_pct,verdict,start_utc,end_utc,run_dir"
matrix_row() {   # matrix_row key=value ... -> one CSV line in MATRIX_HDR order (missing keys stay empty)
  awk -v hdr="$MATRIX_HDR" 'BEGIN { for (i = 1; i < ARGC; i++) { k = ARGV[i]; sub(/=.*/, "", k); val[k] = substr(ARGV[i], length(k) + 2) }
    n = split(hdr, h, ","); for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? "," : ""), val[h[i]]; printf "\n" }' "$@"
}

# Read a matrix .grid file written by run_matrix (KEY=%q lines). Parsed, never sourced: only the known keys are taken
# and the values may hold only plain characters, so a changed or planted .grid file cannot run commands.
load_matrix_grid() {
  local f=$1 line k v ok='^[A-Za-z0-9 ._:,/\+-]*$'
  local keys=" MATRIX_MODE MATRIX_DELETE MATRIX_SEED DURATION MATRIX_PODS MATRIX_THREADS MATRIX_SIZES MATRIX_LARGE MATRIX_SMALL MATRIX_LARGE_OBJS MATRIX_LARGE_MIN MATRIX_LARGE_MAX MATRIX_SMALL_OBJS MATRIX_SMALL_MIN MATRIX_SMALL_MAX "
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*($|#) ]] && continue
    [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || die "MATRIX_RESUME: bad line in $f: '$line'"
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    [[ $keys == *" $k "* ]] || die "MATRIX_RESUME: unknown key '$k' in $f"
    if [ "$v" = "''" ]; then v=""; fi
    [[ $v =~ $ok ]] || die "MATRIX_RESUME: unexpected characters in $k in $f"
    v=${v//\\/}   # undo the %q escapes (backslash before a space etc.)
    printf -v "$k" '%s' "$v"
  done < "$f"
  return 0
}

run_matrix() {
  : "${MATRIX_PODS:=1 4 16 64 256 1024}"
  : "${MATRIX_THREADS:=1 2 4 8 16 32}"
  : "${MATRIX_SIZES:=large small}"
  : "${CONTINUE:=1}"             # 1 = go on with the next cell after a failed one (its rows say "failed")
  if [ "$PLAN" != 1 ]; then mkdir -p "$RESULTS_DIR"; fi
  if [ -n "${MATRIX_RESUME:-}" ]; then
    MATRIX_ID=$(basename "${MATRIX_RESUME%.csv}")
    [ -f "$RESULTS_DIR/$MATRIX_ID.csv" ] && [ -f "$RESULTS_DIR/$MATRIX_ID.grid" ] || die "MATRIX_RESUME: $RESULTS_DIR/$MATRIX_ID.csv / .grid not found"
    load_matrix_grid "$RESULTS_DIR/$MATRIX_ID.grid"   # the grid of the first run: the test numbers depend on it
    if [ "$MATRIX_DELETE" = end ]; then
      log "resuming $MATRIX_ID (delete at end): completed PUT/GET and DELETE phases are skipped, the others run (again)"
    else
      log "resuming $MATRIX_ID: cells with all three results are skipped, the others run (again)"
    fi
  elif [ "$PLAN" = 1 ]; then
    MATRIX_ID=matrix-RUN_ID${MATRIX_TAG:+-$MATRIX_TAG}
  else
    MATRIX_ID=matrix-$(date +%Y%m%d-%H%M%S)${MATRIX_TAG:+-$MATRIX_TAG}
  fi
  for x in $MATRIX_PODS $MATRIX_THREADS; do [ "$x" -ge 1 ] 2>/dev/null || die "MATRIX_PODS / MATRIX_THREADS must be numbers >= 1, got '$x'"; done
  for x in $MATRIX_SIZES; do pgd_range "$x" >/dev/null; done
  for v in MATRIX_LARGE_OBJS MATRIX_LARGE_MIN MATRIX_LARGE_MAX MATRIX_SMALL_OBJS MATRIX_SMALL_MIN MATRIX_SMALL_MAX; do
    [ "${!v}" -ge 1 ] 2>/dev/null || die "$v must be a number >= 1, got '${!v}'"
  done
  MATRIX_CSV="$RESULTS_DIR/$MATRIX_ID.csv"
  export MATRIX_MODE MATRIX_DELETE MATRIX_SEED DURATION MATRIX_LARGE MATRIX_SMALL MATRIX_LARGE_OBJS MATRIX_LARGE_MIN MATRIX_LARGE_MAX MATRIX_SMALL_OBJS MATRIX_SMALL_MIN MATRIX_SMALL_MAX
  if [ "$PLAN" != 1 ] && [ -z "${MATRIX_RESUME:-}" ]; then
    for v in MATRIX_MODE MATRIX_DELETE MATRIX_SEED DURATION MATRIX_PODS MATRIX_THREADS MATRIX_SIZES MATRIX_LARGE MATRIX_SMALL MATRIX_LARGE_OBJS MATRIX_LARGE_MIN \
             MATRIX_LARGE_MAX MATRIX_SMALL_OBJS MATRIX_SMALL_MIN MATRIX_SMALL_MAX; do printf '%s=%q\n' "$v" "${!v}"; done > "$RESULTS_DIR/$MATRIX_ID.grid"
    echo "$MATRIX_HDR" > "$MATRIX_CSV"
  fi
  ncell=0; for p in $MATRIX_PODS; do for s in $MATRIX_SIZES; do for t in $MATRIX_THREADS; do ncell=$((ncell + 1)); done; done; done
  total=$((ncell * 3))
  rev_pods=""; for p in $MATRIX_PODS; do rev_pods="$p${rev_pods:+ $rev_pods}"; done
  step=$([ "$MATRIX_DELETE" = end ] && echo 2 || echo 3)
  # the plan: objects and data per cell. elbencho uploads the object list (treefile) to every pod before each
  # phase, so its size x PODS is what the controller pod sends per phase
  if [ "$PLAN" = 1 ]; then
    echo "=== PLAN: $PROTO 18-put-get-delete-matrix (${ncell} cells, ${total} tests${PROFILE:+, profile: $PROFILE}) ==="
    printf 'Matrix: mode=%s  delete=%s  duration=%ss  warmup=%ss  bucket=%s-matrix  namespace=%s  release=%s-s3\n' \
      "$MATRIX_MODE" "$MATRIX_DELETE" "$DURATION" "${WARMUP:-0}" "$BUCKET_PREFIX" "$NAMESPACE" "$RELEASE_PREFIX"
  fi
  {
    printf '%-9s %-6s %5s %7s %8s %9s %10s %18s\n' tests class pods threads objects obj/thr data "treefile x pods"
    n=0; tobj=0; tdata=0
    for p in $MATRIX_PODS; do for s in $MATRIX_SIZES; do
      read -r lo hi <<< "$(pgd_range "$s")"
      for t in $MATRIX_THREADS; do
        f=$(pgd_objects "$s" "$p" "$t"); d=$(( f * (lo + hi) / 2 )); tobj=$((tobj + f)); tdata=$((tdata + d))
        printf '%-9s %-6s %5s %7s %8s %9s %10s %18s\n' "$((n + 1))-$((n + step))" "$s" "$p" "$t" "$f" "$((f / (p * t)))" \
          "$(hr "$d")" "$(hr $((f * 24))) x $p"
        n=$((n + step))
      done
    done; done
    if [ "$MATRIX_DELETE" = end ]; then
      echo "$total tests ($ncell cells: Pass 1 = PUT / GET tests 1-$((ncell * 2)), Pass 2 = DELETE tests $((ncell * 2 + 1))-$total in reverse pod order: $rev_pods)."
      echo "Object sets of all cells: $tobj objects, $(hr "$tdata") — ALL stay in S3 simultaneously until Pass 2 deletes them."
    elif [ "$MATRIX_MODE" = time ]; then
      echo "$total tests ($ncell cells x PUT / GET / DELETE). Object sets of all cells: $tobj objects, $(hr "$tdata") (each written once, then PUT overwrites it for ${DURATION}s; each cell deletes its set)."
    else
      echo "$total tests ($ncell cells x PUT / GET / DELETE): $tobj objects, $(hr "$tdata") written in total (each cell deletes its objects)."
    fi
    echo "Sizes: large = $MATRIX_LARGE, small = $MATRIX_SMALL (uniformly random per object; one object = one request)."
    if [ "$MATRIX_MODE" = time ]; then
      echo "Mode time: PUT and GET run ${DURATION}s each, DELETE removes the objects of the cell (at most ${DURATION}s)."
      echo "Measured time: $(awk -v c="$ncell" -v d="$DURATION" 'BEGIN { printf "%.1f h for PUT + GET, up to %.1f h more for DELETE", c * 2 * d / 3600, c * d / 3600 }') (+ writing each set once, deploys)."
    else
      echo "Mode count: every phase handles every object of its cell once; the time depends on the storage."
    fi
  } | if [ "$PLAN" = 1 ]; then cat; else tee "$RESULTS_DIR/$MATRIX_ID.plan"; fi
  if [ "$PLAN" = 1 ]; then
    first_p=$(awk '{print $1}' <<< "$MATRIX_PODS")
    first_s=$(awk '{print $1}' <<< "$MATRIX_SIZES")
    first_t=$(awk '{print $1}' <<< "$MATRIX_THREADS")
    first_phases=$([ "$MATRIX_DELETE" = end ] && echo put-get || echo all)
    mw=${WARMUP:-0}
    echo
    echo "--- First cell (1 of $ncell): PODS=$first_p THREADS=$first_t OBJ_CLASS=$first_s ---"
    env PLAN=1 PLAN_CHILD=1 MATRIX_PLAN=0 PLAN_TIME_FILE="" "$0" "$PROTO" pgd \
      PODS="$first_p" THREADS="$first_t" OBJ_CLASS="$first_s" MATRIX_ID="$MATRIX_ID" PGD_PHASES="$first_phases" KEEP=1 REST_SKIP_FIRST=1
    if [ "$ncell" -gt 1 ]; then
      echo "... plus $((ncell - 1)) more cell(s) listed in the matrix table above"
    fi
    if [ "$MATRIX_DELETE" = end ]; then
      echo "... followed by Pass 2: DELETE for all $ncell cell(s) in reverse pod order: $rev_pods"
    fi
    if [ "${KEEP:-1}" != 1 ] && [ "${PLAN_CHILD:-0}" != 1 ]; then
      echo "[cleanup] KEEP=0: would remove release $RELEASE_PREFIX-s3"
    fi
    # REST before every measured test except the first (time mode: also the first, it follows the prepare)
    nrest=$total; [ "$MATRIX_MODE" = time ] || nrest=$((total - 1))
    rest_s=$((nrest * REST))
    if [ "$REST" -gt 0 ]; then
      echo "Rest: ${REST}s before each measured test ($nrest pauses, $(awk -v s="$rest_s" 'BEGIN { printf "%.1f h", s / 3600 }') in total; REST=0 = off)"
    else
      echo "Rest: off (REST=0)"
    fi
    if [ "$MATRIX_MODE" = time ]; then
      mmin=$(( ncell * 2 * (DURATION + mw) + rest_s ))
      mmax=$(( ncell * (3 * DURATION + 2 * mw) + rest_s ))
      echo "Estimated total time: $(plan_fmt_est "$mmin" "$mmax" "prepare,mkbucket-matrix")"
      plan_emit_time 0 0 "$mmin" "$mmax" "prepare,mkbucket-matrix" ""
    else
      echo "Estimated total time: $(plan_fmt_est "$rest_s" "$rest_s" "mkbucket-matrix,put,get,delete")"
      plan_emit_time 0 0 "$rest_s" "$rest_s" "mkbucket-matrix" "put,get,delete"
    fi
    if [ "${PLAN_VIA_MATRIX:-0}" = 1 ]; then
      log "MATRIX_PLAN=1 (alias for PLAN=1): plan only, nothing was run"
    else
      log "PLAN=1: plan only, nothing was run"
    fi
    exit 0
  fi
  nfail=0
  rfirst=1   # REST: no pause before the first operation of the matrix (also of a resumed one)
  if [ "$MATRIX_DELETE" = per-cell ]; then
    cell_rows() { awk -F, -v a="$1" 'NR > 1 && $1 > a && $1 <= a + 3' "$MATRIX_CSV"; }   # the 3 rows of the cell after test a
    n=0
    for p in $MATRIX_PODS; do for s in $MATRIX_SIZES; do for t in $MATRIX_THREADS; do
      base=$n; n=$((n + 3))
      if [ -n "${MATRIX_RESUME:-}" ]; then
        rows=$(cell_rows "$base")
        if [ "$(printf '%s\n' "$rows" | grep -c .)" = 3 ] && ! printf '%s\n' "$rows" | grep -q ',failed,'; then continue; fi
        awk -F, -v a="$base" 'NR == 1 || !($1 > a && $1 <= a + 3)' "$MATRIX_CSV" > "$MATRIX_CSV.tmp" && mv "$MATRIX_CSV.tmp" "$MATRIX_CSV"
      fi
      log "matrix: tests $((base + 1))-$((base + 3)) of $total: PUT / GET / DELETE of $s objects ($(
        [ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")), PODS=$p THREADS=$t"
      rc=0
      "$0" "$PROTO" pgd PODS="$p" THREADS="$t" OBJ_CLASS="$s" MATRIX_ID="$MATRIX_ID" MATRIX_CSV="$MATRIX_CSV" \
        MATRIX_SEQ="$base" PGD_PHASES=all KEEP=1 REST_SKIP_FIRST="$rfirst" || rc=$?
      rfirst=0
      k=0
      for op in PUT GET DELETE; do   # a cell that died before its rows were written: "failed" rows
        k=$((k + 1))
        awk -F, -v x=$((base + k)) 'NR > 1 && $1 == x { f = 1 } END { exit !f }' "$MATRIX_CSV" && continue
        matrix_row test_no=$((base + k)) matrix_id="$MATRIX_ID" operation=$op size_class="$s" pods="$p" threads_per_pod="$t" \
          object_size_range="$([ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")" total_threads=$((p * t)) run_mode="$MATRIX_MODE" dataset_objects="$(pgd_objects "$s" "$p" "$t")" verdict=failed >> "$MATRIX_CSV"
      done
      if [ "$rc" != 0 ]; then
        nfail=$((nfail + 1)); warn "matrix: cell PODS=$p THREADS=$t $s failed (exit $rc)"
        [ "$CONTINUE" = 1 ] || { warn "CONTINUE=0: stopping the matrix"; break 3; }
      fi
    done; done; done
  else
    # MATRIX_DELETE=end: Pass 1 runs PUT + GET for every cell (zero deletes), Pass 2 runs measured DELETE for every cell
    log "matrix: pass 1/2 — PUT / GET for all $ncell cells (tests 1-$((ncell * 2)); no deletes until pass 2)"
    n=0; stop=0
    for p in $MATRIX_PODS; do for s in $MATRIX_SIZES; do for t in $MATRIX_THREADS; do
      base=$n; n=$((n + 2))
      if [ -n "${MATRIX_RESUME:-}" ]; then
        rows=$(awk -F, -v a="$base" 'NR > 1 && $1 > a && $1 <= a + 2' "$MATRIX_CSV")
        if [ "$(printf '%s\n' "$rows" | grep -c .)" = 2 ] && ! printf '%s\n' "$rows" | grep -q ',failed,'; then continue; fi
        awk -F, -v a="$base" 'NR == 1 || !($1 > a && $1 <= a + 2)' "$MATRIX_CSV" > "$MATRIX_CSV.tmp" && mv "$MATRIX_CSV.tmp" "$MATRIX_CSV"
        # Rerunning PUT/GET recreates this cell's objects, so drop any prior DELETE row so Pass 2 deletes them again
        awk -F, -v s="$s" -v p="$p" -v t="$t" 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; print; next }
          !($(h["operation"]) == "DELETE" && $(h["size_class"]) == s && $(h["pods"]) == p && $(h["threads_per_pod"]) == t)' "$MATRIX_CSV" > "$MATRIX_CSV.tmp" && mv "$MATRIX_CSV.tmp" "$MATRIX_CSV"
      fi
      log "matrix: tests $((base + 1))-$((base + 2)) of $total: PUT / GET of $s objects ($(
        [ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")), PODS=$p THREADS=$t"
      rc=0
      "$0" "$PROTO" pgd PODS="$p" THREADS="$t" OBJ_CLASS="$s" MATRIX_ID="$MATRIX_ID" MATRIX_CSV="$MATRIX_CSV" \
        MATRIX_SEQ="$base" PGD_PHASES=put-get KEEP=1 REST_SKIP_FIRST="$rfirst" || rc=$?
      rfirst=0
      k=0
      for op in PUT GET; do
        k=$((k + 1))
        awk -F, -v x=$((base + k)) 'NR > 1 && $1 == x { f = 1 } END { exit !f }' "$MATRIX_CSV" && continue
        matrix_row test_no=$((base + k)) matrix_id="$MATRIX_ID" operation=$op size_class="$s" pods="$p" threads_per_pod="$t" \
          object_size_range="$([ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")" total_threads=$((p * t)) run_mode="$MATRIX_MODE" dataset_objects="$(pgd_objects "$s" "$p" "$t")" verdict=failed >> "$MATRIX_CSV"
      done
      if [ "$rc" != 0 ]; then
        nfail=$((nfail + 1)); warn "matrix: PUT/GET cell PODS=$p THREADS=$t $s failed (exit $rc)"
        [ "$CONTINUE" = 1 ] || { warn "CONTINUE=0: stopping the matrix"; stop=1; break 3; }
      fi
    done; done; done
    if [ "$stop" = 0 ]; then
      log "matrix: pass 2/2 — DELETE for all $ncell cells (tests $((ncell * 2 + 1))-$total, pod order: $rev_pods)"
      n=$((ncell * 2))
      for p in $rev_pods; do for s in $MATRIX_SIZES; do for t in $MATRIX_THREADS; do
        base=$n; n=$((n + 1))
        if [ -n "${MATRIX_RESUME:-}" ]; then
          rows=$(awk -F, -v x="$n" 'NR > 1 && $1 == x' "$MATRIX_CSV")
          if [ "$(printf '%s\n' "$rows" | grep -c .)" = 1 ] && ! printf '%s\n' "$rows" | grep -q ',failed,'; then continue; fi
          awk -F, -v x="$n" 'NR == 1 || $1 != x' "$MATRIX_CSV" > "$MATRIX_CSV.tmp" && mv "$MATRIX_CSV.tmp" "$MATRIX_CSV"
        fi
        # Only measure DELETE if this cell's PUT succeeded (otherwise the object set is missing or incomplete)
        if ! awk -F, -v s="$s" -v p="$p" -v t="$t" 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next }
            $(h["operation"]) == "PUT" && $(h["size_class"]) == s && $(h["pods"]) == p && $(h["threads_per_pod"]) == t && $(h["verdict"]) != "failed" { ok = 1 }
            END { exit !ok }' "$MATRIX_CSV"; then
          warn "matrix: test $n of $total: skipping measured DELETE of $s PODS=$p THREADS=$t (its PUT phase failed)"
          matrix_row test_no="$n" matrix_id="$MATRIX_ID" operation=DELETE size_class="$s" pods="$p" threads_per_pod="$t" \
            object_size_range="$([ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")" total_threads=$((p * t)) run_mode="$MATRIX_MODE" dataset_objects="$(pgd_objects "$s" "$p" "$t")" verdict=failed >> "$MATRIX_CSV"
          continue
        fi
        log "matrix: test $n of $total: DELETE of $s objects ($(
          [ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")), PODS=$p THREADS=$t"
        rc=0
        "$0" "$PROTO" pgd PODS="$p" THREADS="$t" OBJ_CLASS="$s" MATRIX_ID="$MATRIX_ID" MATRIX_CSV="$MATRIX_CSV" \
          MATRIX_SEQ="$base" PGD_PHASES=delete KEEP=1 REST_SKIP_FIRST="$rfirst" || rc=$?
        rfirst=0
        if ! awk -F, -v x="$n" 'NR > 1 && $1 == x { f = 1 } END { exit !f }' "$MATRIX_CSV"; then
          matrix_row test_no="$n" matrix_id="$MATRIX_ID" operation=DELETE size_class="$s" pods="$p" threads_per_pod="$t" \
            object_size_range="$([ "$s" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")" total_threads=$((p * t)) run_mode="$MATRIX_MODE" dataset_objects="$(pgd_objects "$s" "$p" "$t")" verdict=failed >> "$MATRIX_CSV"
        fi
        if [ "$rc" != 0 ]; then
          nfail=$((nfail + 1)); warn "matrix: DELETE cell PODS=$p THREADS=$t $s failed (exit $rc)"
          [ "$CONTINUE" = 1 ] || { warn "CONTINUE=0: stopping the matrix"; break 3; }
        fi
      done; done; done
    fi
  fi
  # results in run order (test_no), one line per test
  sort -t, -k1,1n "$MATRIX_CSV" | awk 'NR == 1 || $0 !~ /^test_no,/' > "$MATRIX_CSV.tmp" && mv "$MATRIX_CSV.tmp" "$MATRIX_CSV"
  {
    awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i
        printf "%-5s %-6s %-5s %5s %4s %10s %8s %9s %9s %9s %9s %9s %9s %8s %5s  %s\n", "test", "op", "class", "pods", "thr", "ops/s", "MiB/s", "lat_avg", "lat_p50", "lat_p90", "lat_p99", "clat_p50", "clat_p99", "stor_avg", "cpu%", "verdict"; next }
      function f(k) { return ($(h[k]) == "") ? "-" : $(h[k]) }
      { printf "%-5s %-6s %-5s %5s %4s %10s %8s %9s %9s %9s %9s %9s %9s %8s %5s  %s\n", f("test_no"), f("operation"), f("size_class"), f("pods"),
          f("threads_per_pod"), f("ops_per_s"), f("mib_per_s"), f("lat_avg_ms"), f("lat_p50_ms"), f("lat_p90_ms"), f("lat_p99_ms"),
          f("clat_p50_ms"), f("clat_p99_ms"), f("storage_lat_avg_ms"), f("pod_cpu_busiest_pct"), f("verdict") }' "$MATRIX_CSV"
    echo "(latencies in ms; cpu% = busiest load generator pod)"
    [ "$nfail" = 0 ] || echo "$nfail cell(s) failed: rerun only those with MATRIX_RESUME=$MATRIX_ID"
  } | tee "$RESULTS_DIR/$MATRIX_ID.txt"
  log "matrix CSV: $MATRIX_CSV"
  if [ "${KEEP:-1}" = 1 ]; then
    log "the daemons stay deployed (KEEP=1); remove them with: ./benchmarks/cleanup.sh s3"
  else
    "$BENCH_DIR/cleanup.sh" "$PROTO" "RELEASES=$RELEASE_PREFIX-s3" "NAMESPACE=$NAMESPACE" >/dev/null
  fi
  [ "$nfail" = 0 ] || exit 1
  exit 0
}

# Child runs (REPEATS, the steps of 12 / 17, the points of 19) keep the deployment: KEEP=0 removes it once, after
# the last child; PREPARE=always prepares before the first child only.
CHILD_N=0; CHILD_ARGS=()
child_next() {
  CHILD_N=$((CHILD_N + 1)); CHILD_ARGS=(KEEP=1 "PREPARE=$PREPARE")
  if [ "$CHILD_N" -gt 1 ] && [ "$PREPARE" = always ]; then CHILD_ARGS=(KEEP=1 PREPARE=auto); fi
  return 0
}
children_cleanup() {   # children_cleanup <test the children ran>
  [ "$KEEP" = 1 ] && return 0
  local rel="$RELEASE_PREFIX-$([ "$PROTO" = raw-block ] && echo blk || echo "$PROTO")"
  [ "$FAMILY" != s3 ] && [[ $1 =~ ^(08|09|14|15)$ ]] && rel="$rel-single"
  log "KEEP=0: removing deployment $rel"
  "$BENCH_DIR/cleanup.sh" "$PROTO" "RELEASES=$rel" "NAMESPACE=$NAMESPACE" >/dev/null || warn "cleanup of $rel failed"
}

run_repeats() {
  if [ "$PLAN" = 1 ]; then
    echo "=== PLAN: $PROTO $TEST-$TNAME (REPEATS=$REPEATS${PROFILE:+, profile: $PROFILE}) ==="
    _PLAN_RTF=$(mktemp)
    _PLAN_RPREP_OWN=0
    if [ -z "${PLAN_SEEN_PREP:-}" ]; then
      export PLAN_SEEN_PREP
      PLAN_SEEN_PREP=$(mktemp)
      _PLAN_RPREP_OWN=1
    fi
    trap 'rm -f "${_PLAN_RTF:-}"; if [ "${_PLAN_RPREP_OWN:-0}" = 1 ]; then rm -f "${PLAN_SEEN_PREP:-}"; fi' EXIT
    echo "--- Repeat 1 of $REPEATS ---"
    child_next
    env "${CHILD_ARGS[@]}" REPEAT_IDX=1 PLAN=1 PLAN_CHILD=1 PLAN_TIME_FILE="$_PLAN_RTF" "$0" "$PROTO" "$TEST"
    IFS='|' read -r pmin pmax mmin mmax put mut <<< "$(plan_sum_file "$_PLAN_RTF")"
    # Subsequent repeats reuse the prepared dataset; cooldown applies when a test writes AND reads.
    cd_lo=0; cd_hi=0
    if [ "$COOLDOWN" -gt 0 ] && [[ $TEST =~ ^(05|06|07|10)$ ]]; then
      cd_hi=$(( (REPEATS - 1) * COOLDOWN ))
      if [ -z "$COOLDOWN_CMD" ]; then cd_lo=$cd_hi; fi
      echo "--- Repeats 2..$REPEATS ($((REPEATS - 1)) more identical repeat(s); dataset reused, KEEP=1 between repeats, cooldown ${COOLDOWN}s before each) ---"
    else
      echo "--- Repeats 2..$REPEATS ($((REPEATS - 1)) more identical repeat(s); dataset reused, KEEP=1 between repeats) ---"
    fi
    if [ "$KEEP" != 1 ] && [ "${PLAN_CHILD:-0}" != 1 ]; then
      rrel="$RELEASE_PREFIX-$([ "$PROTO" = raw-block ] && echo blk || echo "$PROTO")"
      if [ "$FAMILY" != s3 ] && [[ $TEST =~ ^(08|09|14|15)$ ]]; then rrel="$rrel-single"; fi
      echo "[cleanup] KEEP=0: would remove release $rrel after the last repeat"
    fi
    tot_mmin=$(( REPEATS * mmin + cd_lo ))
    tot_mmax=$(( REPEATS * mmax + cd_hi ))
    tut=$(plan_merge_csv "$put" "$mut")
    if [ "${PLAN_CHILD:-0}" != 1 ]; then
      echo "Estimated total time: $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
    else
      echo "Estimated step time:  $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
    fi
    plan_emit_time "$pmin" "$pmax" "$tot_mmin" "$tot_mmax" "$put" "$mut"
    rm -f "$_PLAN_RTF"
    if [ "$_PLAN_RPREP_OWN" = 1 ]; then rm -f "$PLAN_SEEN_PREP"; fi
    trap - EXIT
    exit 0
  fi
  : "${REPEAT_ID:=rep-$(date +%Y%m%d-%H%M%S)-$PROTO-$TEST}"; export REPEAT_ID
  mkdir -p "$RESULTS_DIR"; rfail=0
  for i in $(seq 1 "$REPEATS"); do
    log "repeat $i of $REPEATS ($REPEAT_ID)"
    child_next
    if [ "$i" -gt 1 ] && [[ $TEST =~ ^(01|03|05|06|07|09|10)$ ]]; then
      CHILD_ARGS+=(PREV_PHASE_WROTE=1 "PREV_PHASE_NAME=repeat-$((i - 1))")
    fi
    env "${CHILD_ARGS[@]}" REPEAT_IDX="$i" "$0" "$PROTO" "$TEST" || { rfail=$((rfail + 1)); warn "repeat $i failed"; }
  done
  children_cleanup "$TEST"
  {
    echo "REPEATS: $PROTO test $TEST, $REPEATS runs ($REPEAT_ID)$([ "$rfail" = 0 ] || echo ", $rfail failed")"
    printf '%-14s %5s %12s %12s %12s %7s %10s %8s %8s %8s %8s %-9s\n' phase runs "ops/s(med)" min max "cov%" "MiB/s(med)" rd_avg rd_p99 wr_avg wr_p99 steady
    run_rows "repeat_id=$REPEAT_ID" | awk -F'\t' '{ printf "%-14s %5s %12s %12s %12s %7s %10s %8s %8s %8s %8s %-9s\n", $1, $16, $2, $18, $19, $15, $3, $6, $7, $4, $5, $17
      if ($15 != "-" && $15+0 > cv+0) cv = $15 }
      END { if (cv+0 > lim+0) printf "WARNING: the runs differ by up to %s%% (CoV) - more than %s%%: one run is not a reliable number here (longer DURATION / WARMUP, check noisy neighbours)\n", cv, lim }' lim="$STEADY_COV"
    echo "(median of the runs; latencies in ms; cov% = standard deviation / mean of ops/s between the runs)"
  } | tee "$RESULTS_DIR/$REPEAT_ID.txt"
  log "saved to: $RESULTS_DIR/$REPEAT_ID.txt"
  [ "$rfail" = 0 ] || exit 1
  exit 0
}

run_sweep() {
  : "${SWEEP_TEST:=02}"; : "${SWEEP_THREADS:=}"
  case "$TEST" in
    12) : "${SWEEP_PODS:=1 2 4 8}"; : "${SWEEP_IODEPTH:=}" ;;
    17) : "${SWEEP_PODS:=$PODS}"; : "${FIND_STOP:=1}"; : "${FIND_REFINE:=2}"
        if [ -z "$SWEEP_THREADS${SWEEP_IODEPTH:-}" ]; then
          if [ "$FAMILY" = s3 ]; then
            case "$SWEEP_TEST" in 03|04|16) SWEEP_THREADS="2 4 8 16 32 64" ;; *) SWEEP_THREADS="8 16 32 64 128 256" ;; esac
          else
            case "$SWEEP_TEST" in 03|04|07) SWEEP_IODEPTH="1 2 4 8 16 32" ;; *) SWEEP_IODEPTH="1 2 4 8 16 32 64 128" ;; esac
          fi
        fi
        : "${SWEEP_IODEPTH:=}" ;;
  esac
  : "${FIND_STOP:=0}"            # 1 = stop a ladder at the first step that misses the target / is client-limited / is flat
  : "${MIN_GAIN:=3}"             # a step that gains less than this % over the best so far counts as flat
  : "${FIND_REFINE:=0}"          # steps that bisect between the last step within the target and the first over it (17: 2)
  : "${SWEEP_PODS_PER_NODE:=}"   # with PODS=auto: daemons per node, e.g. "1 2 4" - how many load generators a node needs
  : "${SWEEP_NCONNECT:=}"        # nfs only, e.g. "1 4 8 16"
  case "$SWEEP_TEST" in 03|04) : "${SWEEP_METRIC:=mibs}" ;; *) : "${SWEEP_METRIC:=ops}" ;; esac
  : "${SWEEP_DATASET_SIZE:=}"    # total dataset sizes, e.g. "100g 400g 1600g": where the storage cache ends
  [[ $SWEEP_TEST =~ ^(0[1-9]|1[01]|16)$ ]] || die "SWEEP_TEST must be one of 01..11, 16 (got '$SWEEP_TEST')"
  [[ $FIND_REFINE =~ ^[0-9]+$ ]] || die "FIND_REFINE must be a whole number >= 0, got '$FIND_REFINE'"
  [ -z "$SWEEP_PODS_PER_NODE" ] || [ "$SWEEP_PODS" = auto ] || die "SWEEP_PODS_PER_NODE needs SWEEP_PODS=auto (daemons per node only apply to PODS=auto)"
  [ -z "$SWEEP_IODEPTH" ] || [ "$SWEEP_TEST" != 10 ] || die "test 10 is fixed at QD1 - sweep another test"
  SWEEP_ID=sweep-$(date +%Y%m%d-%H%M%S)${SWEEP_TAG:+-$SWEEP_TAG}
  # one dataset for all steps: sized for the largest pod count (fewer pods use a part of it), so that a pod
  # sweep does not prepare (and for xfs / raw-block: create volumes) again at every step
  if [ "$FAMILY" != s3 ] && [ -z "${DATASET_PODS:-}" ]; then
    DATASET_PODS=$(printf '%s\n' $SWEEP_PODS | grep -E '^[0-9]+$' | sort -n | tail -1 || true)
    [ -n "$DATASET_PODS" ] && [ "$(printf '%s\n' $SWEEP_PODS | sort -u | wc -l)" -gt 1 ] && export DATASET_PODS || DATASET_PODS=""
  fi
  # S3 read tests over a THREADS ladder. elbencho names objects per thread, so a run reads only the objects of its
  # own threads. SWEEP_S3_DATASET:
  #   same   (default) every step reads the whole DATASET_SIZE: the objects per thread follow THREADS, and a step
  #          with another thread count writes the dataset again. Fair: every step has the same working set.
  #   subset write once for the highest step; a step with fewer threads reads only its part (THREADS/max of it).
  #          Faster, but the small steps run on a smaller, cache-friendlier working set (the dataset column shows it).
  : "${SWEEP_S3_DATASET:=same}"
  case "$SWEEP_S3_DATASET" in same|subset) ;; *) die "SWEEP_S3_DATASET must be same or subset" ;; esac
  if [ "$FAMILY" = s3 ] && [ -n "$SWEEP_THREADS" ] && [[ $SWEEP_TEST =~ ^(02|04|08|16)$ ]] && [ "$SWEEP_S3_DATASET" = subset ]; then
    PREP_MIN_THREADS=$(printf '%s\n' $SWEEP_THREADS | sort -n | tail -1); export PREP_MIN_THREADS
  fi
  if [ "$PLAN" = 1 ]; then
    lvar=""; if [ "$(wc -w <<< "$SWEEP_IODEPTH")" -gt 1 ]; then lvar=q; elif [ "$(wc -w <<< "$SWEEP_THREADS")" -gt 1 ]; then lvar=t; fi
    ncombo=$(( $(wc -w <<< "${SWEEP_PODS_PER_NODE:-_}") * $(wc -w <<< "$SWEEP_PODS") * $(wc -w <<< "${SWEEP_NCONNECT:-_}") * $(wc -w <<< "${SWEEP_DATASET_SIZE:-_}") ))
    echo "=== PLAN: $PROTO $TEST-$TNAME (sweep of test $SWEEP_TEST${PROFILE:+, profile: $PROFILE}) ==="
    printf 'Sweep settings: metric=%s  FIND_STOP=%s  FIND_REFINE=%s  REPEATS=%s' "$SWEEP_METRIC" "$FIND_STOP" "$FIND_REFINE" "$REPEATS"
    if [ -n "${DATASET_PODS:-}" ]; then printf '  DATASET_PODS=%s' "$DATASET_PODS"; fi
    if [ "$FAMILY" = s3 ]; then printf '  SWEEP_S3_DATASET=%s' "$SWEEP_S3_DATASET"; fi
    if [ -n "${PREP_MIN_THREADS:-}" ]; then printf '  PREP_MIN_THREADS=%s' "$PREP_MIN_THREADS"; fi
    printf '\nTarget: %s\n' "$(slo_text "$SWEEP_TEST")"
    printf '%-5s %-6s %-4s %-8s %-10s %-7s %-7s\n' step pods ppn nconnect dataset threads iodepth
    nsteps=0; first_extra=()
    for ppn in ${SWEEP_PODS_PER_NODE:-_}; do
      for p in $SWEEP_PODS; do
        for n in ${SWEEP_NCONNECT:-_}; do
          for z in ${SWEEP_DATASET_SIZE:-_}; do
            for t in ${SWEEP_THREADS:-_}; do
              for q in ${SWEEP_IODEPTH:-_}; do
                nsteps=$((nsteps + 1))
                printf '%-5d %-6s %-4s %-8s %-10s %-7s %-7s\n' "$nsteps" "$p" "${ppn/_/-}" "${n/_/-}" "${z/_/-}" "${t/_/-}" "${q/_/-}"
                if [ "$nsteps" -eq 1 ]; then
                  child_next
                  first_extra=(PODS="$p" "${CHILD_ARGS[@]}")
                  if [ "$n" != _ ]; then first_extra+=(NCONNECT="$n"); fi
                  if [ "$t" != _ ]; then first_extra+=(THREADS="$t"); fi
                  if [ "$q" != _ ]; then first_extra+=(IODEPTH="$q"); fi
                  if [ "$ppn" != _ ]; then first_extra+=(PODS_PER_NODE="$ppn"); fi
                  if [ "$z" != _ ]; then first_extra+=("DATASET_SIZE=$z" CACHE_CHECK=warn); fi
                fi
              done
            done
          done
        done
      done
    done
    refine_max=0
    if [ "$FIND_STOP" = 1 ] && [ -n "$lvar" ] && [ "${FIND_REFINE:-0}" -gt 0 ]; then
      refine_max=$(( ncombo * FIND_REFINE ))
      echo "(FIND_STOP=1: may stop early on target/client/net/flat; up to $refine_max bisection refinement step(s) if target is missed)"
    elif [ "$FIND_STOP" = 1 ]; then
      echo "(FIND_STOP=1: may stop early on target/client/net/flat)"
    fi
    _PLAN_STF=$(mktemp)
    trap 'rm -f "${_PLAN_STF:-}"' EXIT
    echo
    echo "--- Step 1 of $nsteps ---"
    env PLAN=1 PLAN_CHILD=1 PLAN_TIME_FILE="$_PLAN_STF" "$0" "$PROTO" "$SWEEP_TEST" "${first_extra[@]}"
    IFS='|' read -r pmin pmax mmin mmax put mut <<< "$(plan_sum_file "$_PLAN_STF")"
    if [ "$nsteps" -gt 1 ]; then
      echo "... plus $((nsteps - 1)) more step(s) listed above"
    fi
    if [ "$KEEP" != 1 ] && [ "${PLAN_CHILD:-0}" != 1 ]; then
      srel="$RELEASE_PREFIX-$([ "$PROTO" = raw-block ] && echo blk || echo "$PROTO")"
      if [ "$FAMILY" != s3 ] && [[ $SWEEP_TEST =~ ^(08|09|14|15)$ ]]; then srel="$srel-single"; fi
      echo "[cleanup] KEEP=0: would remove release $srel after the last step"
    fi
    min_steps=$nsteps; max_steps=$((nsteps + refine_max))
    if [ "$FIND_STOP" = 1 ]; then min_steps=$ncombo; fi
    extra_ut="$mut"
    if [ "$(wc -w <<< "$SWEEP_DATASET_SIZE")" -gt 1 ]; then extra_ut=$(plan_merge_csv "$extra_ut" "prepare-per-dataset"); fi
    if [ "$FAMILY" = s3 ] && [ "$SWEEP_S3_DATASET" = same ] && [ "$(wc -w <<< "$SWEEP_THREADS")" -gt 1 ]; then extra_ut=$(plan_merge_csv "$extra_ut" "prepare-per-threads"); fi
    tot_mmin=$(( min_steps * mmin )); tot_mmax=$(( max_steps * mmax ))
    tut=$(plan_merge_csv "$put" "$extra_ut")
    if [ "${PLAN_CHILD:-0}" != 1 ]; then
      echo "Estimated total time: $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
    else
      echo "Estimated item time:  $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
    fi
    plan_emit_time "$pmin" "$pmax" "$tot_mmin" "$tot_mmax" "$put" "$extra_ut"
    rm -f "$_PLAN_STF"
    trap - EXIT
    exit 0
  fi
  mkdir -p "$RESULTS_DIR"
  STEPS="$RESULTS_DIR/$SWEEP_ID.tsv"; : > "$STEPS"
  last_dir() { [ -f "$RESULTS_DIR/summary.csv" ] && awk -F, -v id="$SWEEP_ID" 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $(h["sweep_id"])==id{d=$(h["run_dir"])} END{print d}' "$RESULTS_DIR/summary.csv"; }
  prev_dir=""; why=""; k_step=0
  # one step of a ladder: runs SWEEP_TEST, appends its rows to STEPS, sets v (verdict) and m (the metric)
  # sweep_step <pods> <nconnect> <dataset> <threads> <iodepth> <pods-per-node>   ("_" = not swept)
  sweep_step() {
    local p=$1 n=$2 z=$3 t=$4 q=$5 ppn=$6 rc dir rows first load
    k_step=$((k_step + 1)); child_next; local extra=(PODS="$p" SWEEP_ID="$SWEEP_ID" "${CHILD_ARGS[@]}")
    [ "$REPEATS" -gt 1 ] && extra+=(REPEAT_ID="$SWEEP_ID-s$k_step")
    [ "$n" != _ ] && extra+=(NCONNECT="$n")
    [ "$t" != _ ] && extra+=(THREADS="$t")
    [ "$q" != _ ] && extra+=(IODEPTH="$q")
    [ "$ppn" != _ ] && extra+=(PODS_PER_NODE="$ppn")
    [ "$z" != _ ] && extra+=("DATASET_SIZE=$z" CACHE_CHECK=warn)
    log "sweep: test $SWEEP_TEST with ${extra[*]}"
    rc=0; "$0" "$PROTO" "$SWEEP_TEST" "${extra[@]}" || rc=$?
    dir=$(last_dir || true)
    if [ $rc != 0 ] || [ -z "$dir" ] || [ "$dir" = "$prev_dir" ]; then
      warn "sweep step failed: ${extra[*]}"
      printf 'failed\t-\t-\t-\t-\t-\t-\t-\t%s\t%s\t%s\t-\t%s\t-\tfailed\t0\n' "$p" "${t/_/-}" "${q/_/-}" "${n/_/-}" >> "$STEPS"
      v=failed; m=0; return 1
    fi
    prev_dir=$dir
    if [ "$REPEATS" -gt 1 ]; then rows=$(run_rows "repeat_id=$SWEEP_ID-s$k_step"); else rows=$(run_rows "$dir"); fi
    IFS=$'\t' read -r _g ops mibs wa wp ra rp cpu _rest <<< "$rows"     # first group decides
    v=$(verdict "$SWEEP_TEST" "$wa" "$wp" "$ra" "$rp" "$cpu" "$(head -1 <<< "$rows" | cut -f20)")
    m=$ops; [ "$SWEEP_METRIC" = mibs ] && m=$mibs
    if [ "$v" = ok ] && [ "${REFINING:-0}" = 0 ]; then
      if awk -v m="$m" -v b="$best" -v g="$MIN_GAIN" 'BEGIN{ exit !(m > b*(1+g/100)) }'; then flat=0; else flat=$((flat+1)); v=flat; fi
      awk -v m="$m" -v b="$best" 'BEGIN{ exit !(m > b) }' && best=$m
    fi
    # the same total load as the step before (AIO emulation caps THREADS x IODEPTH at AIO_MAX_THREADS):
    # not a new data point, and no evidence of saturation either. Compared: pods:threads:iodepth as elbencho ran
    # them (emulation runs the capped count as threads at iodepth 1), not their product - 4x8 and 8x4 differ
    load=$(awk -F'\t' 'NR==1 { print $9 ":" $10 ":" $11 }' <<< "$rows")
    [ "${REFINING:-0}" = 0 ] && [ -n "$prev_load" ] && [ "$load" = "$prev_load" ] && [ "$v" != slo ] && [ "$v" != client ] && [ "$v" != net ] && v=clamped
    prev_load=$load
    first=1
    # STEPS columns: 1-14 run_rows, 15 verdict, 16 first group of the step, 17-23 run_rows 15-21 (repeats, steady, net)
    while IFS= read -r row; do [ -n "$row" ] && printf '%s\t%s\t%s\t%s\n' "$(cut -f1-14 <<< "$row")" "$v" "$first" "$(cut -f15- <<< "$row")" >> "$STEPS"; first=0; done <<< "$rows"
    return 0
  }
  # the ladder dimension: IODEPTH or THREADS, whichever has several steps (refinement works on it)
  lvar=""; [ "$(wc -w <<< "$SWEEP_IODEPTH")" -gt 1 ] && lvar=q; [ -z "$lvar" ] && [ "$(wc -w <<< "$SWEEP_THREADS")" -gt 1 ] && lvar=t
  whys=""; ncombo=$(( $(wc -w <<< "${SWEEP_PODS_PER_NODE:-_}") * $(wc -w <<< "$SWEEP_PODS") * $(wc -w <<< "${SWEEP_NCONNECT:-_}") * $(wc -w <<< "${SWEEP_DATASET_SIZE:-_}") ))
  for ppn in ${SWEEP_PODS_PER_NODE:-_}; do
  for p in $SWEEP_PODS; do
    for n in ${SWEEP_NCONNECT:-_}; do
      for z in ${SWEEP_DATASET_SIZE:-_}; do
        best=0; flat=0; prev_load=""; ok_val=""; fail_val=""; stop=""; why=""
        for t in ${SWEEP_THREADS:-_}; do
          if [ "$lvar" = q ]; then ok_val=""; fi   # an IODEPTH ladder starts again at every THREADS value
          for q in ${SWEEP_IODEPTH:-_}; do
            if ! sweep_step "$p" "$n" "$z" "$t" "$q" "$ppn"; then
              [ "$FIND_STOP" = 1 ] && { why="a step failed"; break 2; }
              continue
            fi
            cur=$([ "$lvar" = q ] && echo "$q" || echo "$t")
            case "$v" in ok|flat) ok_val=$cur ;; esac
            if [ "$FIND_STOP" = 1 ]; then
              case "$v" in
                slo)    why="the latency target was missed ($(slo_text "$SWEEP_TEST"))"; fail_val=$cur; stop=slo; break 2 ;;
                client) why="the load generators were the limit (a daemon used >= ${CLIENT_CPU_MAX}% of its CPU): add PODS / CPU, not threads"; break 2 ;;
                net)    why="the client network was the limit (a node moved >= ${NET_MAX_PCT}% of NET_GBPS=${NET_GBPS}): spread the load over more nodes"; break 2 ;;
                flat)   [ "$flat" -ge 2 ] && { why="no gain of more than ${MIN_GAIN}% in the last 2 steps (saturated)"; break 2; } ;;
                clamped) why="the load did not grow any more (AIO emulation caps THREADS x IODEPTH at AIO_MAX_THREADS=$AIO_MAX_THREADS per pod): add PODS"; break 2 ;;
              esac
            fi
          done
        done
        # Refinement (FIND_REFINE steps, test 17): the ladder doubles the load, so the target lies somewhere between
        # the last step within it and the first one over it. Bisect that interval: the maximum within the target is
        # then found to a quarter (2 steps) of the gap instead of a factor of 2.
        if [ "$stop" = slo ] && [ -n "$lvar" ] && [ -n "$ok_val" ] && [ "${FIND_REFINE:-0}" -gt 0 ]; then
          lo=$ok_val hi=$fail_val r=0 rstop=""
          while [ $r -lt "$FIND_REFINE" ] && [ $((hi - lo)) -gt 1 ]; do
            r=$((r + 1)); mid=$(( (lo + hi) / 2 ))
            log "refine $r/$FIND_REFINE: the target lies between $([ "$lvar" = q ] && echo IODEPTH || echo THREADS) $lo and $hi - trying $mid"
            if [ "$lvar" = q ]; then REFINING=1 sweep_step "$p" "$n" "$z" "$t" "$mid" "$ppn" || { rstop="the step at $mid failed"; break; }
            else REFINING=1 sweep_step "$p" "$n" "$z" "$mid" "$q" "$ppn" || { rstop="the step at $mid failed"; break; }; fi
            case "$v" in ok) lo=$mid ;; slo) hi=$mid ;; *) rstop="stopped at $mid: $v"; break ;; esac
          done
          if [ "$r" -gt 0 ]; then
            why="$why; refined between $ok_val and $fail_val: the highest load within the target is $([ "$lvar" = q ] && echo IODEPTH || echo THREADS)=$lo${rstop:+ (refinement $rstop)}"
          fi
        fi
        if [ -n "$why" ]; then   # one line per combination (several with SWEEP_PODS_PER_NODE / PODS / NCONNECT / DATASET_SIZE)
          lab="PODS=$p"
          if [ "$ppn" != _ ]; then lab+=" PODS_PER_NODE=$ppn"; fi
          if [ "$n" != _ ]; then lab+=" NCONNECT=$n"; fi
          if [ "$z" != _ ]; then lab+=" DATASET_SIZE=$z"; fi
          if [ "$ncombo" -gt 1 ]; then whys+="stopped ($lab): $why"$'\n'; else whys+="stopped: $why"$'\n'; fi
        fi
      done
    done
  done
  done
  unit="ops/s"; [ "$SWEEP_METRIC" = mibs ] && unit="MiB/s"
  log "sweep results ($SWEEP_ID), test $SWEEP_TEST. Target: $(slo_text "$SWEEP_TEST")"
  {
    awk -F'\t' 'BEGIN { printf "%-5s %-8s %-7s %-7s %-7s %-9s %-14s %11s %9s %8s %8s %8s %8s %6s %6s %6s %-8s  %s\n","pods","nconnect","threads","iodepth","block","dataset","phase","ops/s","MiB/s","rd_avg","rd_p99","wr_avg","wr_p99","cpu%","netGb","cov%","steady","verdict" }
      { v=$15; if (v=="slo") v="over target"; else if (v=="client") v="CLIENT-LIMITED"; else if (v=="net") v="NET-LIMITED"; else if (v=="flat") v="ok (no gain)"; else if (v=="clamped") v="same load (thread cap)"
        printf "%-5s %-8s %-7s %-7s %-7s %-9s %-14s %11s %9s %8s %8s %8s %8s %6s %6s %6s %-8s  %s\n", $9,$13,$10,$11,$12,$14,$1,$2,$3,$6,$7,$4,$5,$8,($23==""?"-":$23),($17==""?"-":$17),($19==""?"-":$19),v }' "$STEPS"
    echo "(latencies in ms; netGb = busiest load generator node, Gbit/s; cov% = spread between REPEATS runs; steady = the rate was stable during the phase)"
    [ -n "$whys" ] && printf '%s' "$whys"
    awk -F'\t' -v col="$([ "$SWEEP_METRIC" = mibs ] && echo 3 || echo 2)" -v slo="$(has_targets && echo " within target ($(slo_text "$SWEEP_TEST"))")" '
      function lat(a, p) { return (a=="-" && p=="-") ? "" : sprintf(" avg %s / p99 %s ms", a, p) }
      $16==1 && ($15=="ok" || $15=="flat") && $col+0 > best { best=$col+0; l=$0 }
      END { if (l=="") { print "BEST: no step met the target and was not client-limited"; exit }
            split(l, f, "\t"); r=lat(f[6], f[7]); w=lat(f[4], f[5])
            printf "BEST%s: %s ops/s, %s MiB/s%s%s  ->  PODS=%s THREADS=%s IODEPTH=%s%s (daemon cpu %s%%)\n", slo, f[2], f[3],
              (r==""?"":", read"r), (w==""?"":", write"w), f[9], f[10], f[11], (f[13]=="-"?"":" NCONNECT="f[13]), f[8] }' "$STEPS"
  } | tee "$RESULTS_DIR/$SWEEP_ID.txt"
  log "saved to: $RESULTS_DIR/$SWEEP_ID.txt"
  children_cleanup "$SWEEP_TEST"
  exit 0
}

run_latency_curve() {
  : "${SWEEP_TEST:=02}"
  : "${CURVE_PCTS:=10 25 50 75 90}"
  case "$SWEEP_TEST" in
    01|03|09) lim=--limitwrite ;;
    02|04|08|16) lim=--limitread ;;
    05|06|07) [ "$FAMILY" != s3 ] || die "test 19: the S3 mixes are two coordinated runs - use SWEEP_TEST 01 02 03 04 08 09 16"
              lim=--limitwrite ;;   # with --rwmixpct the write limit is the limit for read + write
    *) die "test 19: SWEEP_TEST must be one of 01 02 03 04 05 06 07 08 09 16" ;;
  esac
  [ -n "${CURVE_PCTS// /}" ] || die "CURVE_PCTS is empty"
  for x in $CURVE_PCTS; do [[ $x =~ ^[0-9]+$ ]] && [ "$x" -ge 1 ] && [ "$x" -le 100 ] || die "CURVE_PCTS: whole percents 1..100, got '$x'"; done
  # file / block: the concurrency comes from THREADS at IODEPTH 1 (the rate limiter paces a thread, and with a
  # deeper queue it sends bursts that elbencho partly drops from the latency statistics)
  cargs=()
  if [ "$FAMILY" != s3 ]; then
    if [ -z "${IODEPTH:-}" ]; then
      IODEPTH=1; : "${THREADS:=32}"
      log "test 19: THREADS=$THREADS IODEPTH=1 (file/block default of the latency curve; set THREADS / IODEPTH to change)"
    elif [ "$IODEPTH" -gt 1 ] 2>/dev/null; then
      warn "test 19 with IODEPTH=$IODEPTH: the rate limiter lets a thread send its requests in bursts, and elbencho drops some of them from the latency statistics - for a clean curve use IODEPTH=1 and more THREADS (e.g. THREADS=$(( ${THREADS:-16} * IODEPTH )) IODEPTH=1)"
    fi
    cargs+=(IODEPTH="$IODEPTH")
  fi
  [ -n "${THREADS:-}" ] && cargs+=(THREADS="$THREADS")
  if [ "$PLAN" = 1 ]; then
    pct_list=()
    for pct in $CURVE_PCTS; do
      if [ "$pct" != 100 ]; then pct_list+=("$pct"); fi
    done
    npts=$(( 1 + ${#pct_list[@]} ))
    echo "=== PLAN: $PROTO 19-latency-curve (test $SWEEP_TEST${PROFILE:+, profile: $PROFILE}) ==="
    echo "Planned points ($npts total):"
    echo "  1. 100% (unlimited reference)"
    ci=1
    for pct in ${pct_list[@]+"${pct_list[@]}"}; do
      ci=$((ci + 1))
      printf '  %d. %s%% (%s <bytes/s computed from 100%% run>)\n' "$ci" "$pct" "$lim"
    done
    _PLAN_CTF=$(mktemp)
    trap 'rm -f "${_PLAN_CTF:-}"' EXIT
    echo
    echo "--- Point 1 of $npts (100% unlimited) ---"
    child_next
    env PLAN=1 PLAN_CHILD=1 PLAN_TIME_FILE="$_PLAN_CTF" "$0" "$PROTO" "$SWEEP_TEST" REPEATS=1 "${CHILD_ARGS[@]}" ${cargs[@]+"${cargs[@]}"}
    IFS='|' read -r pmin pmax mmin mmax put mut <<< "$(plan_sum_file "$_PLAN_CTF")"
    if [ "${#pct_list[@]}" -gt 0 ]; then
      echo "... plus ${#pct_list[@]} rate-limited point(s): ${pct_list[*]}% (using $lim per thread from the 100% run)"
    fi
    if [ "$KEEP" != 1 ] && [ "${PLAN_CHILD:-0}" != 1 ]; then
      crel="$RELEASE_PREFIX-$([ "$PROTO" = raw-block ] && echo blk || echo "$PROTO")"
      if [ "$FAMILY" != s3 ] && [[ $SWEEP_TEST =~ ^(08|09|14|15)$ ]]; then crel="$crel-single"; fi
      echo "[cleanup] KEEP=0: would remove release $crel after the last point"
    fi
    tot_mmin=$(( npts * mmin )); tot_mmax=$(( npts * mmax ))
    tut=$(plan_merge_csv "$put" "$mut")
    if [ "${PLAN_CHILD:-0}" != 1 ]; then
      echo "Estimated total time: $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
    else
      echo "Estimated item time:  $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
    fi
    plan_emit_time "$pmin" "$pmax" "$tot_mmin" "$tot_mmax" "$put" "$mut"
    rm -f "$_PLAN_CTF"
    trap - EXIT
    exit 0
  fi
  SWEEP_ID=curve-$(date +%Y%m%d-%H%M%S)${SWEEP_TAG:+-$SWEEP_TAG}
  mkdir -p "$RESULTS_DIR"
  curve_dir() { [ -f "$RESULTS_DIR/summary.csv" ] || return 0
                awk -F, -v id="$SWEEP_ID" 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $(h["sweep_id"])==id{d=$(h["run_dir"])} END{print d}' "$RESULTS_DIR/summary.csv" 2>/dev/null || true; }
  # pct, target MiB/s, then the measured phase rows of that run: ops MiB/s avg p50 p99 p999, read half, steady, op
  curve_row() {
    awk -F, -v dir="$2" -v pct="$1" -v tgt="$3" 'NR==1{for(i=1;i<=NF;i++)h[$i]=i;next}
      $(h["run_dir"])==dir && $(h["phase"]) !~ /^(prepare|precond|mkbucket)/ {
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", pct, tgt, $(h["total_iops"]), $(h["mib_s"])+$(h["read_mib_s"]),
          $(h["lat_avg_us"]), $(h["p50_us"]), $(h["p99_us"]), $(h["p999_us"]), $(h["read_lat_avg_us"]), $(h["read_p99_us"]), $(h["steady"]), $(h["operation"]),
          $(h["read_p50_us"]), $(h["read_p999_us"]) }' "$RESULTS_DIR/summary.csv"
  }
  OUT="$RESULTS_DIR/$SWEEP_ID.tsv"; : > "$OUT"
  log "latency curve: test $SWEEP_TEST unlimited first (100 %), then at $CURVE_PCTS % of its rate"
  child_next
  "$0" "$PROTO" "$SWEEP_TEST" SWEEP_ID="$SWEEP_ID" REPEATS=1 "${CHILD_ARGS[@]}" ${cargs[@]+"${cargs[@]}"} || die "the unlimited run failed"
  d=$(curve_dir); [ -n "$d" ] || die "no result of the unlimited run"
  row=$(run_rows "$d" | head -1)
  # the rate of the unlimited run in bytes/s: ops/s x block size when the block size is one number (exact, also
  # for small objects where MiB/s rounds to 0), else MiB/s. Only whole numbers go on (they are used in arithmetic).
  read -r bps pods thr <<< "$(awk -F'\t' '{ b=$3*1048576; if ($12 ~ /^[0-9]+$/ && $2+0 > 0) b=$2*$12; printf "%.0f %d %d\n", b, $9, $10 }' <<< "$row")"
  [[ ${bps:-} =~ ^[0-9]+$ ]] && [ "$bps" -gt 0 ] || die "the unlimited run moved no data (rate = '${bps:-}' bytes/s)"
  [[ ${pods:-} =~ ^[1-9][0-9]*$ && ${thr:-} =~ ^[1-9][0-9]*$ ]] || die "unexpected pods / threads in the result of the unlimited run ('${pods:-}' / '${thr:-}')"
  mibf() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }
  curve_row 100 "$d" "$(mibf "$bps")" >> "$OUT"
  # the 100 % run is the reference: if the load generators or their network were the limit, every point is a share
  # of the client limit, not of the storage maximum
  IFS=$'\t' read -r _g _o _m wa wp ra rp cpu _rest <<< "$row"
  base=$(verdict "$SWEEP_TEST" "$wa" "$wp" "$ra" "$rp" "$cpu" "$(cut -f20 <<< "$row")")
  bnote=""
  case "$base" in
    client) bnote="WARNING: the 100 % run was CLIENT-LIMITED (daemon CPU ${cpu}%): the curve is relative to the load generators, not the storage - add PODS / CPU" ;;
    net)    bnote="WARNING: the 100 % run was NET-LIMITED: the curve is relative to the client network, not the storage - spread over more nodes" ;;
  esac
  [ "$(cut -f17 <<< "$row")" = unsteady ] && bnote="${bnote:+$bnote$'\n'}NOTE: the 100 % run was unsteady (its rate moved during the phase): the reference rate is uncertain - longer DURATION / WARMUP"
  if [ -n "$bnote" ]; then while IFS= read -r l; do l=${l#WARNING: }; warn "${l#NOTE: }"; done <<< "$bnote"; fi
  for pct in $CURVE_PCTS; do
    [ "$pct" = 100 ] && continue
    per=$(( bps * pct / 100 / (pods * thr) )); [ "$per" -ge 1 ] || per=1
    log "latency curve: ${pct}% = $(mibf $(( bps * pct / 100 ))) MiB/s in total, $per bytes/s per thread ($pods pods x $thr threads)"
    prev=$d; child_next
    "$0" "$PROTO" "$SWEEP_TEST" SWEEP_ID="$SWEEP_ID" REPEATS=1 "${CHILD_ARGS[@]}" ${cargs[@]+"${cargs[@]}"} EXTRA_ARGS="$EXTRA_ARGS $lim $per" \
      || { warn "the ${pct}% run failed"; continue; }
    d=$(curve_dir); [ -n "$d" ] && [ "$d" != "$prev" ] || { warn "the ${pct}% run left no result"; d=$prev; continue; }
    curve_row "$pct" "$d" "$(mibf $(( bps * pct / 100 )))" >> "$OUT"
  done
  sort -t$'\t' -k1,1n -o "$OUT" "$OUT"
  {
    echo "LATENCY CURVE ($SWEEP_ID): $PROTO test $SWEEP_TEST, $pods pods x $thr threads; 100 % = unlimited = $(mibf "$bps") MiB/s"
    printf '%5s %10s %12s %10s %10s %10s %10s %10s %-9s %s\n' load% "target" ops/s MiB/s lat_avg p50 p99 p99.9 steady op
    awk -F'\t' 'function ms(v) { return (v=="") ? "-" : sprintf("%.2f", v/1000) }
      { printf "%5s %10s %12s %10.1f %10s %10s %10s %10s %-9s %s\n", $1, $2, $3, $4, ms($5), ms($6), ms($7), ms($8), ($11==""?"-":$11), $12
        if ($9 != "") printf "%5s %10s %12s %10s %10s %10s %10s %10s %-9s %s\n", "", "", "", "", ms($9), ms($13), ms($10), ms($14), "", "(read half)" }' "$OUT"
    echo "(target and MiB/s in MiB/s, latencies in ms. The knee - where p99 starts to climb - is the load to plan with, not 100 %."
    echo " Paced closed-loop threads: a lower bound of the latency at that load, see README \"Latency vs. load\")"
    awk -F'\t' '$1<100 && $2+0>0 && $3>0 { if ($4 < 0.9*$2) printf "NOTE: at %s%% only %.1f of %s MiB/s were reached: the limit is per thread, and some threads were slower\n", $1, $4, $2 }' "$OUT"
    [ -z "$bnote" ] || printf '%s\n' "$bnote"
  } | tee "$RESULTS_DIR/$SWEEP_ID.txt"
  log "saved to: $RESULTS_DIR/$SWEEP_ID.txt"
  children_cleanup "$SWEEP_TEST"
  exit 0
}
