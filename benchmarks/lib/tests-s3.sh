# Test definitions for S3 object storage. Sourced by run.sh.
#
#   layout multi : load spread over BUCKETS buckets  (<BUCKET_PREFIX>-1 .. -N)
#   layout single: all daemons and threads on ONE bucket (<BUCKET_PREFIX>-single)
#   mix tests 05-07: ONE bucket <BUCKET_PREFIX>-mix (elbencho custom tree mode is single-bucket only)
# Every dataset kind lives under its own key prefix, so tests do not disturb each other.
# "IOPS" for S3 = object requests/s (PUT/GET of OBJ_SIZE objects, one request per object).

# Sizes: OBJ_SIZE (4k IOPS tests, 256m throughput / range tests) and DATASET_SIZE; OBJECTS (per thread) and
# MIX_OBJECTS (mixes, in total) are computed by size_dataset in run.sh.
: "${META_FILES:=2000}"       # test 11: objects per thread (S3 has no directories: META_DIRS does not apply)
: "${RANGE_BS:=64k:1,1m:2,8m:1}"  # test 16: size of every ranged GET (footer reads + column chunks)

dataset_bytes() {
  case "$TEST" in
    01|02|08|09|03|04|16) echo $(( OBJECTS * THREADS * PODS * $(to_bytes "$OBJ_SIZE") )) ;;   # the part this run touches
    05|06|07)    echo $(( MIX_OBJECTS * $(mix_avg "$BS_MIX") )) ;;
    10)          echo $(( 1000 * LAT_EFF_PODS * $(to_bytes "$BS") )) ;;
    pgd)         local lo hi; read -r lo hi <<< "$(pgd_range "$OBJ_CLASS")"; echo $(( PGD_OBJECTS * (lo + hi) / 2 )) ;;
    *)           echo 0 ;;
  esac
}
dataset_hint() { echo "Raise DATASET_SIZE."; }

# S3 mixes 05-07, two ways to mix object sizes:
#   tree : ONE reader and ONE writer run over an object list (treefile) of every object: exact size mix per request.
#          Every elbencho run loads the whole list into every daemon (~100 B RAM per object, ~5 s per million), so it
#          does not scale: 500g of 1-4k objects = 225 million entries = ~21 GiB RAM per daemon instance.
#   split: per object size of BS_MIX, its own reader run and writer run over plain -n/-N objects (no list: setup and
#          memory do not grow with the dataset), all started in the same second on 2 x <sizes> service instances.
#          The threads are split by the weights of BS_MIX; the request share of each size is reported (SIZES line).
#   auto : tree up to MIX_TREE_MAX objects, split above.
MIX_SPLIT=0
if [[ $TEST =~ ^0[5-7]$ ]]; then
  case "$MIX_MODE" in
    tree) ;;
    split) MIX_SPLIT=1 ;;
    auto) [ "${MIX_OBJECTS:-0}" -gt "$MIX_TREE_MAX" ] && MIX_SPLIT=1 ;;
  esac
  if [ "$MIX_SPLIT" = 1 ]; then
    MIX_K=$(printf '%s\n' "${BS_MIX//,/$'\n'}" | grep -c .)
    [ "$(printf '%s\n' "${BS_MIX//,/$'\n'}" | cut -d: -f1 | sort -u | grep -c .)" = "$MIX_K" ] \
      || die "MIX_MODE=split: every size of BS_MIX must be given once, got '$BS_MIX'"
    INSTANCES=$((2 * MIX_K)); BOTH_ACTIVE=1
    log "mix mode: split ($MIX_OBJECTS objects$([ "$MIX_MODE" = auto ] && echo " > MIX_TREE_MAX=$MIX_TREE_MAX")$([ "$MIX_MODE" = split ] && echo ", MIX_MODE=split")): one reader and one writer run per object size, $INSTANCES service instances per pod"
  fi
  [ "${PLAN:-0}" = 1 ] || echo "MIX_MODE_RUN=$([ "$MIX_SPLIT" = 1 ] && echo split || echo tree)" >> "$RUN_DIR/params.env"
fi

if [ "$LAYOUT" = single ]; then BUCKETS_PATH="$BUCKET_PREFIX-single"
else BUCKETS_PATH="$BUCKET_PREFIX-[1-$BUCKETS]"; fi
TIMED=(--timelimit "$DURATION" --infloop)
IOPS_DS=(-n 1 -N "${OBJECTS:-1}" -s "$OBJ_SIZE" -b "$OBJ_SIZE" --s3objprefix iops/)

mkbuckets() {   # always (idempotent, cheap): buckets may have been deleted outside of this suite
  eb mkbuckets 0 ELBENCHO_HOSTS -d -t 1 "$BUCKETS_PATH"
}

# Object names depend only on the global thread number ("rank" 0 .. PODS x THREADS - 1), not on how the
# ranks are split into pods and threads (verified with elbencho 3.3-3, several buckets). So a run with fewer
# pods/threads reads a subset of a larger dataset, and a new prepare is needed only when a run needs MORE
# ranks than exist. Sweeps over THREADS / PODS therefore do not rewrite the dataset at every step.
need_prepare_ranks() {   # need_prepare_ranks <kind> <signature without ranks> [want_ranks]
  local want=${3:-$((PODS * THREADS))}
  case "$PREPARE" in always) return 0 ;; never) return 1 ;; esac
  ds_content_ok "$1" || return 0
  local cur; cur=$(ds_get "$1")
  if [ "${cur%,ranks=*}" = "$2" ] && [ "${cur##*,ranks=}" -ge "$want" ] 2>/dev/null; then return 1; fi
  return 0
}

s3_bucket_for_rank() {   # s3_bucket_for_rank <rank>
  if [ "$LAYOUT" = single ]; then
    echo "$BUCKET_PREFIX-single"
  else
    echo "$BUCKET_PREFIX-$(( ($1 % BUCKETS) + 1 ))"
  fi
}

# Cheap existence probe of one or more bucket/key paths via elbencho --stat (run via the controller).
s3_stat_paths() {
  local script="" p prev="" miss
  for p in "$@"; do
    if [ "$p" = "$prev" ]; then continue; fi
    prev=$p
    # Separate call per path: elbencho --stat rejects two paths in different buckets in one invocation.
    script+=$(printf 'timeout 30 elbencho %s --hosts "${ELBENCHO_HOSTS%%%%,*}" --nolive --stat -t 1 %q >/dev/null 2>&1 || { echo %q; exit 1; }' "$S3_AUTH" "$p" "$p")$'\n'
  done
  if [ -z "$script" ]; then return 0; fi
  if ! miss=$(ctl "$script" </dev/null 2>/dev/null | tr -d '\r' | tail -1); then
    DS_VERIFY_ERR="missing or unreadable object '${miss:-$1}'"
    return 1
  fi
  return 0
}

s3_verify_ranks() {   # s3_verify_ranks <prefix-with-trailing-slash> <n_obj_per_rank> <total_ranks>
  local pfx=$1 n=$2 ranks=$3 lr lf b1 b2
  lr=$(( ranks - 1 )); if [ "$lr" -lt 0 ]; then lr=0; fi
  lf=$(( n - 1 )); if [ "$lf" -lt 0 ]; then lf=0; fi
  b1=${S3_VERIFY_BUCKET:-$(s3_bucket_for_rank 0)}
  b2=${S3_VERIFY_BUCKET:-$(s3_bucket_for_rank "$lr")}
  s3_stat_paths "$b1/${pfx}r0/d0/r0-f0" "$b2/${pfx}r${lr}/d0/r${lr}-f${lf}"
}

s3_need_prepare_ranks() {   # s3_need_prepare_ranks <kind> <sig> <prefix> <n_obj> <ranks>
  if [ "${PLAN:-0}" = 1 ]; then
    if need_prepare_ranks "$1" "$2" "$5"; then
      plan_add_prep_note "yes ($1: marker missing/changed or PREPARE=always for $2, ranks>=$5)"
      return 0
    fi
    if [ "$PREPARE" = never ]; then
      plan_add_prep_note "no ($1: PREPARE=never)"
      return 1
    fi
    if plan_marker_is_simulated "$1"; then
      plan_add_prep_note "no ($1: prepared earlier in this plan)"
      return 1
    fi
    plan_add_prep_note "no ($1: marker matches $2; objects not exec-verified in PLAN=1)"
    return 1
  fi
  if need_prepare_ranks "$1" "$2" "$5"; then return 0; fi
  if [ "$PREPARE" = never ]; then return 1; fi
  if ! s3_verify_ranks "$3" "$4" "$5"; then
    warn "S3 dataset '$1' validation failed ($DS_VERIFY_ERR) - preparing again"
    return 0
  fi
  log "S3 dataset '$1' already prepared and verified ($2) - skipping (PREPARE=always to force)"
  return 1
}

prepare_iops() {
  local sig="$BUCKETS_PATH,obj=$OBJ_SIZE,n=$OBJECTS"
  if s3_need_prepare_ranks "iops-$LAYOUT" "$sig" "iops/" "$OBJECTS" "$((PODS * THREADS))"; then
    # a THREADS ladder (test 17) names its highest step, so that the small objects are written only once
    local pt=$THREADS; [ "${PREP_MIN_THREADS:-0}" -gt "$pt" ] 2>/dev/null && pt=$PREP_MIN_THREADS
    log "preparing $((OBJECTS*pt*PODS)) objects of $OBJ_SIZE"
    PROG_OBJ=$((OBJECTS * pt * PODS))
    eb prepare 0 ELBENCHO_HOSTS -w -t "$pt" "${IOPS_DS[@]}" "$BUCKETS_PATH"
    ds_set "iops-$LAYOUT" "$sig,ranks=$((PODS * pt))"
  fi
}

prepare_tput() {
  local sig="$BUCKETS_PATH,obj=$OBJ_SIZE,n=$OBJECTS,b=$BS"
  local pt=$THREADS; [ "${PREP_MIN_THREADS:-0}" -gt "$pt" ] 2>/dev/null && pt=$PREP_MIN_THREADS
  if s3_need_prepare_ranks tput "$sig" "tput/" "$OBJECTS" "$((PODS * THREADS))"; then
    log "preparing $((OBJECTS*pt*PODS)) objects of $OBJ_SIZE"
    PROG_OBJ=$((OBJECTS * pt * PODS))
    eb prepare 0 ELBENCHO_HOSTS -w -t "$pt" -n 1 -N "$OBJECTS" -s "$OBJ_SIZE" -b "$BS" --s3objprefix tput/ "$BUCKETS_PATH"
    ds_set tput "$sig,ranks=$((PODS * pt))"
  fi
}

# Mixed object sizes: S3 does not allow --rwmixpct, and --rwmixthr cannot be combined with mixed
# sizes. So readers (READ_PCT % of THREADS) and writers run as two coordinated elbencho runs that
# start at the same second, against two service instances in every daemon pod (ports 1611/1612).
mix_test() {
  [ "$MIX_SPLIT" = 1 ] && { mix_split_test; return; }
  # custom tree mode supports a single bucket only -> the mix tests use "<BUCKET_PREFIX>-mix"
  local tree=$REMOTE_DIR/tree.txt prefix="mix-$TEST" maxb
  BUCKETS_PATH="$BUCKET_PREFIX-mix"
  eb mkbucket-mix 0 ELBENCHO_HOSTS -d -t 1 "$BUCKETS_PATH"
  maxb=$(echo "$BS_MIX" | tr ',' '\n' | cut -d: -f1 | awk '
    function b(x){u=tolower(substr(x,length(x)));n=x+0;if(u=="k")n*=1024;else if(u=="m")n*=1048576;else if(u=="g")n*=1073741824;return n}
    {v=b($1); if(v>m)m=v} END{print m}')
  mix_size_note
  if [ "${PLAN:-0}" = 1 ]; then
    plan_note "generate treefile $tree ($MIX_OBJECTS objects of $BS_MIX) in controller pod"
  else
    log "generating the object list ($MIX_OBJECTS objects) in the controller pod"
    ctl "mkdir -p $REMOTE_DIR && echo '$BS_MIX' | tr ',' '\n' | awk -v n=$MIX_OBJECTS '
      function b(x){u=tolower(substr(x,length(x)));v=x+0;if(u==\"k\")v*=1024;else if(u==\"m\")v*=1048576;return v}
      { split(\$0,a,\":\"); s[NR]=b(a[1]); w[NR]=(a[2]==\"\"?1:a[2]); tw+=w[NR]; k=NR }
      function rnd(){ x=(16807*x)%2147483647; return x/2147483647 }
      END { x=42; for(i=0;i<n;i++){ r=rnd()*tw; c=0; for(j=1;j<=k;j++){ c+=w[j]; if(r<c) break } printf \"f %d d%d/o%d\\n\", s[j], i%100, i } }' > $tree && wc -l < $tree" >/dev/null
  fi
  # tree=pm: the object list comes from a seeded generator of its own (awk's srand(seed) is not reproducible in
  # mawk, the awk of Debian/Ubuntu images: datasets written from such a list do not match the next run's list)
  local sig="$BUCKETS_PATH,mix=$BS_MIX,n=$MIX_OBJECTS,pods=$PODS,tree=pm" do_prep=0 last_i
  if need_prepare "$prefix" "$sig"; then
    do_prep=1
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "yes ($prefix: marker missing/changed or PREPARE=always for $sig)"; fi
  elif [ "$PREPARE" = never ]; then
    if [ "${PLAN:-0}" = 1 ]; then plan_add_prep_note "no ($prefix: PREPARE=never)"; fi
  elif [ "${PLAN:-0}" = 1 ]; then
    if plan_marker_is_simulated "$prefix"; then
      plan_add_prep_note "no ($prefix: prepared earlier in this plan)"
    else
      plan_add_prep_note "no ($prefix: marker matches $sig; objects not exec-verified in PLAN=1)"
    fi
  else
    last_i=$((MIX_OBJECTS - 1))
    if ! s3_stat_paths "$BUCKETS_PATH/$prefix/r/d0/o0" "$BUCKETS_PATH/$prefix/r/d$((last_i % 100))/o$last_i"; then
      warn "S3 dataset '$prefix' validation failed ($DS_VERIFY_ERR) - preparing again"
      do_prep=1
    else
      log "S3 dataset '$prefix' already prepared and verified ($sig) - skipping (PREPARE=always to force)"
    fi
  fi
  if [ "$do_prep" = 1 ]; then
    log "preparing $MIX_OBJECTS objects with sizes $BS_MIX"
    PROG_OBJ=$MIX_OBJECTS
    eb prepare 0 ELBENCHO_HOSTS -w -t "$THREADS" --treefile "$tree" -b "$maxb" --s3objprefix "$prefix/r/" "$BUCKETS_PATH"
    ds_set "$prefix" "$sig"
  fi
  local rt=$(( (THREADS * READ_PCT + 50) / 100 )); [ "$rt" -lt 1 ] && rt=1
  local wt=$(( THREADS - rt )); [ "$wt" -lt 1 ] && wt=1
  log "mixed run: $rt reader + $wt writer threads per daemon, object sizes $BS_MIX"
  local rd wr
  rd=$(eb_cmd mix-read 1 ELBENCHO_HOSTS -r --s3fastget -t "$rt" --treefile "$tree" --treerand -b "$maxb" --s3objprefix "$prefix/r/" "${TIMED[@]}" --start '$S' "$BUCKETS_PATH")
  wr=$(eb_cmd mix-write 1 ELBENCHO_HOSTS_2 -w -t "$wt" --treefile "$tree" -b "$maxb" --s3objprefix "$prefix/w/" "${TIMED[@]}" --start '$S' "$BUCKETS_PATH")
  local rc=0
  eb_pair mix-read "$rd" mix-write "$wr" || rc=$?   # common start after the treefile reached every daemon
  # The writers created new objects under $prefix/w/. They are removed, so that every run writes new keys (a second
  # run would otherwise overwrite the keys of the first one: another operation for many object stores).
  if [ "$MIX_CLEANUP" = 1 ]; then
    log "removing the objects the writers created (not measured): $BUCKETS_PATH/$prefix/w/ (MIX_CLEANUP=0 to keep them)"
    s3_prefix_delete mix-cleanup "$prefix/w/" "$BUCKETS_PATH" 1 \
      || warn "cleanup failed: objects under $BUCKETS_PATH/$prefix/w/ stay (remove them with your S3 tools)"
  else
    log "MIX_CLEANUP=0: the objects the writers created stay under $BUCKETS_PATH/$prefix/w/"
  fi
  return $rc
}

# Split mode (see MIX_MODE): per size class i of BS_MIX a dataset <bucket>/mix-NN/r/c<size>/ of plain objects
# (-n 1 -N n_i -s size), read with random whole-object GETs; writers PUT new keys under mix-NN/w/c<size>/.
# Readers and writers of every class run at the same time on their own service instance of every daemon.
# The object names belong to the global thread number, so a class is prepared with the threads that read it.
mix_hosts_var() { [ "$1" = 0 ] && echo ELBENCHO_HOSTS || echo "ELBENCHO_HOSTS_$(( $1 + 1 ))"; }
mix_split_test() {
  local prefix="mix-$TEST" B="$BUCKET_PREFIX-mix" e w W=0 i nc
  local szs=() szb=() wts=() rtk=() wtk=() nk=() nwk=()
  for e in ${BS_MIX//,/ }; do
    szs+=("${e%%:*}"); szb+=("$(to_bytes "${e%%:*}")"); w=${e#*:}; [ "$w" = "$e" ] && w=1; wts+=("$w"); W=$((W + w))
  done
  nc=${#szs[@]}
  BUCKETS_PATH=$B
  eb mkbucket-mix 0 ELBENCHO_HOSTS -d -t 1 "$B"
  local rt=$(( (THREADS * READ_PCT + 50) / 100 )); [ "$rt" -lt 1 ] && rt=1
  local wt=$(( THREADS - rt )); [ "$wt" -lt 1 ] && wt=1
  for i in "${!szs[@]}"; do
    rtk[i]=$(( (rt * wts[i] + W / 2) / W )); [ "${rtk[i]}" -ge 1 ] || rtk[i]=1
    wtk[i]=$(( (wt * wts[i] + W / 2) / W )); [ "${wtk[i]}" -ge 1 ] || wtk[i]=1
    nk[i]=$(( MIX_OBJECTS * wts[i] / W / (PODS * rtk[i]) )); [ "${nk[i]}" -ge 1 ] || nk[i]=1
    nwk[i]=$(( MIX_OBJECTS * wts[i] / W / (PODS * wtk[i]) )); [ "${nwk[i]}" -ge 1 ] || nwk[i]=1
  done
  log "split mix: $nc sizes; per daemon readers $(for i in "${!szs[@]}"; do printf '%s=%s ' "${szs[i]}" "${rtk[i]}"; done)/ writers $(for i in "${!szs[@]}"; do printf '%s=%s ' "${szs[i]}" "${wtk[i]}"; done)threads"
  # prepare: every class on its own, with the reader threads of that class (async PUTs: PREP_IODEPTH in flight)
  local pfx kind sig tot
  for i in "${!szs[@]}"; do
    pfx="$prefix/r/c${szs[i]}/"; kind="$prefix-c${szs[i]}"; sig="$B,obj=${szs[i]},n=${nk[i]},t=${rtk[i]},pods=$PODS"
    tot=$(( nk[i] * rtk[i] * PODS ))
    if S3_VERIFY_BUCKET=$B s3_need_prepare_ranks "$kind" "$sig" "$pfx" "${nk[i]}" "$((PODS * rtk[i]))"; then
      log "preparing size class ${szs[i]}: $tot objects ($(hr $(( tot * szb[i] ))))"
      PROG_OBJ=$tot
      eb "prepare-c${szs[i]}" 0 ELBENCHO_HOSTS -w -t "${rtk[i]}" --iodepth "$PREP_IODEPTH" -n 1 -N "${nk[i]}" -s "${szs[i]}" -b "${szs[i]}" \
         --s3objprefix "$pfx" "$B" || return 1
      ds_set "$kind" "$sig,ranks=$((PODS * rtk[i]))"
    fi
  done
  # the measured runs: readers of class i on instance i, writers of class i on instance K + i
  local runs=()
  for i in "${!szs[@]}"; do
    runs+=("mix-read-${szs[i]}" "$(eb_cmd "mix-read-${szs[i]}" 1 "$(mix_hosts_var "$i")" -r --s3randobj --s3fastget -t "${rtk[i]}" \
      -n 1 -N "${nk[i]}" -s "${szs[i]}" -b "${szs[i]}" --s3objprefix "$prefix/r/c${szs[i]}/" \
      --randamount "$(( nk[i] * rtk[i] * PODS * szb[i] * 1000 ))" "${TIMED[@]}" --start '$S' "$B")")
  done
  for i in "${!szs[@]}"; do
    runs+=("mix-write-${szs[i]}" "$(eb_cmd "mix-write-${szs[i]}" 1 "$(mix_hosts_var $((nc + i)))" -w -t "${wtk[i]}" \
      -n 1 -N "${nwk[i]}" -s "${szs[i]}" -b "${szs[i]}" --s3objprefix "$prefix/w/c${szs[i]}/" "${TIMED[@]}" --start '$S' "$B")")
  done
  local rc=0
  eb_multi "${runs[@]}" || rc=$?
  if [ "$MIX_CLEANUP" = 1 ]; then
    log "removing the objects the writers created (not measured): $B/$prefix/w/ on all $PODS pod(s) in parallel (MIX_CLEANUP=0 to keep them)"
    local subs=()
    for i in "${!szs[@]}"; do mapfile -t -O "${#subs[@]}" subs < <(s3_rank_prefixes "$prefix/w/c${szs[i]}/" "$((PODS * wtk[i]))"); done
    s3_rank_delete mix-cleanup "$prefix/w/" "$B" 1 "${subs[@]}" \
      || warn "cleanup failed: objects under $B/$prefix/w/ stay (remove them with your S3 tools)"
  else
    log "MIX_CLEANUP=0: the objects the writers created stay under $B/$prefix/w/"
  fi
  return $rc
}

# The object list (treefile) of a mix goes to every daemon instance, which parses it before the first request:
# ~100 bytes of RAM per object in every instance, ~5 s per million objects. Say so before it starts.
mix_size_note() {
  local mib=$(( MIX_OBJECTS * 100 / 1048576 )) secs=$(( MIX_OBJECTS / 200000 + 1 )) lim
  log "object list: $MIX_OBJECTS objects -> every daemon instance needs ~${mib} MiB RAM for it and ~${secs}s to load it (before every elbencho run of this test)"
  if [ -n "$MEMORY" ]; then
    lim=$(( $(to_bytes "$MEMORY") / 1048576 ))
    if [ "$mib" -gt $(( lim / 2 )) ]; then
      warn "MEMORY=$MEMORY per daemon container: the object list alone needs ~${mib} MiB - the daemons may be OOM-killed. Raise MEMORY or lower DATASET_SIZE (or use larger objects in BS_MIX)"
    fi
  fi
  if [ "$MIX_OBJECTS" -gt 5000000 ]; then
    warn "$MIX_OBJECTS objects: every elbencho run of this test first loads the object list for minutes (shown as '... still running'). A smaller DATASET_SIZE shortens that"
  fi
  return 0
}

# ------------------------------------------- test 18: one cell of the matrix ---
# PUT, GET and DELETE of PGD_OBJECTS objects of random size (OBJ_CLASS range), every object once per phase.
# The object list (treefile) gives every object its own size; --treerand mixes the sizes over the threads, and
# -b = the largest size makes every object one request. Each cell uses its own key prefix.
PGD_AWK='function rnd() { x = (16807 * x) % 2147483647; return x / 2147483647 }
BEGIN { x = seed % 2147483646 + 1; for (i = 0; i < n; i++) { s = lo + int(rnd() * (hi - lo + 1)); if (s > hi) s = hi; t += s
  printf "f %d d%d/o%d\n", s, i % 100, i > f } close(f); printf "%d %.0f\n", n, t }'
pgd_test() {
  local lo hi tree out nobj bucket="$BUCKET_PREFIX-matrix" pfx c phases="${PGD_PHASES:-all}"
  read -r lo hi <<< "$(pgd_range "$OBJ_CLASS")"
  tree=/tmp/eb/pgd-tree-$RUN_ID.txt
  pfx="pgd/${MATRIX_ID:-$RUN_ID}/$OBJ_CLASS-p$PODS-t$THREADS/"
  eb mkbucket-matrix 0 ELBENCHO_HOSTS -d -t 1 "$bucket"
  if [ "${PLAN:-0}" = 1 ]; then
    PGD_BYTES=$(( PGD_OBJECTS * (lo + hi) / 2 ))
    plan_note "generate treefile $tree ($PGD_OBJECTS objects, $(hr "$lo") - $(hr "$hi"), ~$(hr "$PGD_BYTES")) in controller pod"
    if [ "$MATRIX_MODE" = time ] && [ "$phases" != delete ]; then
      plan_add_prep_note "yes (pgd time mode writes $PGD_OBJECTS $OBJ_CLASS objects once before measured PUT/GET)"
    else
      plan_add_prep_note "no (pgd $MATRIX_MODE mode, phases=$phases)"
    fi
  else
    out=$(ctl "mkdir -p /tmp/eb && awk -v n=$PGD_OBJECTS -v lo=$lo -v hi=$hi -v seed=$(( ${MATRIX_SEED:-42} + PODS * 100 + THREADS )) -v f=$tree '$PGD_AWK'")
    read -r nobj PGD_BYTES <<< "$out"
    [ "${nobj:-0}" = "$PGD_OBJECTS" ] && [ "${PGD_BYTES:-0}" -gt 0 ] 2>/dev/null || die "creating the object list in the controller pod failed: $out"
    echo "PGD_BYTES=$PGD_BYTES" >> "$RUN_DIR/params.env"
  fi
  log "$PGD_OBJECTS objects, $(hr "$PGD_BYTES") in total (avg $(hr $(( PGD_BYTES / PGD_OBJECTS )))), prefix $bucket/$pfx (phases: $phases)"
  c=(-t "$THREADS" --treefile "$tree" --treerand -b "$hi" --s3objprefix "$pfx" --lathisto --cpu)
  local tp=() td=() left=0 done_n
  if [ "$MATRIX_MODE" = time ]; then
    # PUT and GET loop over the object set for DURATION s; the set is written once before (not measured), so that
    # every object exists for GET. DELETE cannot loop (a deleted object is gone, and deleting a missing key
    # "succeeds" in S3 without work): it deletes the set once, with DURATION as the upper limit.
    tp=(--timelimit "$DURATION" --infloop); td=(--timelimit "$DURATION")
    case "$phases" in
      all)     log "time mode: PUT and GET run ${DURATION}s each, DELETE removes the $PGD_OBJECTS objects (at most ${DURATION}s)" ;;
      put-get) log "time mode: PUT and GET run ${DURATION}s each (objects stay in S3 for DELETE at the end)" ;;
      delete)  log "time mode: DELETE removes the $PGD_OBJECTS objects (at most ${DURATION}s)" ;;
    esac
    if [ "$phases" != delete ]; then
      eb prepare 0 ELBENCHO_HOSTS -w "${c[@]}" "$bucket" || RUN_FAILED=put
    fi
  fi
  if [ "$phases" != delete ]; then
    if [ -n "$RUN_FAILED" ]; then :
    elif ! eb put 1 ELBENCHO_HOSTS -w "${c[@]}" ${tp[@]+"${tp[@]}"} "$bucket"; then RUN_FAILED=put
    elif ! eb get 1 ELBENCHO_HOSTS -r --s3fastget "${c[@]}" ${tp[@]+"${tp[@]}"} "$bucket"; then RUN_FAILED=get
    fi
  fi
  if [ "$phases" != put-get ] && [ -z "$RUN_FAILED" ]; then
    if ! eb delete 1 ELBENCHO_HOSTS -F "${c[@]}" ${td[@]+"${td[@]}"} "$bucket"; then RUN_FAILED=delete
    elif [ "$MATRIX_MODE" = time ]; then   # DELETE stopped by the time limit: the rest is removed below
      if [ "${PLAN:-0}" = 1 ]; then
        plan_note "if DELETE stops at ${DURATION}s before $PGD_OBJECTS objects, remaining objects are removed (unmeasured)"
      else
        done_n=$(ctl "cat $REMOTE_DIR/delete.csv" 2>/dev/null | awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next } /^[0-9]/ { print $(h["entries [last]"]); exit }')
        [ "${done_n:-0}" -ge "$PGD_OBJECTS" ] 2>/dev/null || { left=1; log "DELETE reached the ${DURATION}s limit after ${done_n:-?} of $PGD_OBJECTS objects"; }
      fi
    fi
  fi
  if [ -n "$RUN_FAILED" ] || [ "$left" = 1 ]; then
    [ -n "$RUN_FAILED" ] && warn "phase '$RUN_FAILED' failed"
    if [ "$phases" != put-get ]; then
      log "removing the remaining objects of this cell (not measured)"
      eb cleanup 0 ELBENCHO_HOSTS -F --nodelerr -t "$THREADS" --treefile "$tree" -b "$hi" --s3objprefix "$pfx" "$bucket" \
        || warn "cleanup failed: objects under $bucket/$pfx stay (remove them with your S3 tools)"
      ctl "rm -f $REMOTE_DIR/cleanup.csv $REMOTE_DIR/cleanup.txt" || true   # not a result
    else
      warn "leaving any written objects under $bucket/$pfx (no deletes during the PUT/GET pass)"
    fi
  fi
  if [ "${PLAN:-0}" != 1 ]; then ctl "rm -f $tree" || true; fi
}

# awk functions: ISO 8601 time ("2026-11-23T06:29:16.557+0000") <-> epoch seconds (no mktime / strftime in mawk)
AWK_TIME='
function days(y, m, d,   era, yoe, doy) { y -= (m <= 2); era = int((y >= 0 ? y : y - 399) / 400); yoe = y - era * 400
  doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1; return era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468 }
function iso2epoch(s,   z, o, sg) { if (s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9]/) return ""
  o = 0; if (match(s, /[+-][0-9][0-9]:?[0-9][0-9]$/)) { z = substr(s, RSTART); sg = (substr(z, 1, 1) == "-") ? -1 : 1
    gsub(/[^0-9]/, "", z); o = sg * (substr(z, 1, 2) * 3600 + substr(z, 3, 2) * 60) }
  return days(substr(s, 1, 4) + 0, substr(s, 6, 2) + 0, substr(s, 9, 2) + 0) * 86400 + substr(s, 12, 2) * 3600 + substr(s, 15, 2) * 60 + substr(s, 18) - o }
function epoch2iso(e,   d, s, z, era, doe, yoe, y, doy, mp, dd, m) { d = int(e / 86400); s = e - d * 86400; z = d + 719468
  era = int((z >= 0 ? z : z - 146096) / 146097); doe = z - era * 146097
  yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365); y = yoe + era * 400
  doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100)); mp = int((5 * doy + 2) / 153)
  dd = doy - int((153 * mp + 2) / 5) + 1; m = mp + (mp < 10 ? 3 : -9); y += (m <= 2)
  return sprintf("%04d-%02d-%02dT%02d:%02d:%06.3fZ", y, m, dd, int(s / 3600), int((s - int(s / 3600) * 3600) / 60), s - int(s / 60) * 60) }'

# Storage-side latency of a phase: "avg p50 p90 p99" in ms ("-" = unknown).
#   STORAGE_LAT_CMD  any command; it gets OP (PUT|GET|DELETE), S3_API (PutObject|GetObject|DeleteObject),
#                    START_EPOCH, END_EPOCH (the phase), PODS, THREADS, OBJ_CLASS and prints "avg p50 p90 p99" in ms
#   PROM_URL         or Prometheus: PROM_Q_AVG / PROM_Q_P50 / PROM_Q_P90 / PROM_Q_P99 are PromQL queries with the
#                    placeholders %API% (PutObject), %api% (putobject), %op% (put|get|del) and %range% (the phase
#                    window, e.g. 95s), evaluated at the end of the window; PROM_UNIT = unit of the result (s|ms|us)
#   STORAGE_LAT_WAIT seconds to wait after a phase before asking (metrics are scraped with a delay); the window
#                    is phase start .. phase end + STORAGE_LAT_WAIT
: "${STORAGE_LAT_CMD:=}"; : "${PROM_URL:=}"; : "${PROM_UNIT:=s}"; : "${STORAGE_LAT_WAIT:=30}"
storage_lat_on() { [ -n "$STORAGE_LAT_CMD$PROM_URL" ]; }
prom_query() {   # prom_query <promql> <eval-epoch> -> value, or "-"
  local a=(-sS -G --max-time 30) out v
  [ "${PROM_INSECURE:-0}" = 1 ] && a+=(-k)
  [ -n "${PROM_TOKEN:-}" ] && a+=(-H "Authorization: Bearer $PROM_TOKEN")
  out=$(curl "${a[@]}" "${PROM_URL%/}/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$2" 2>&1) \
    || { warn "Prometheus query failed: $(printf '%s' "$out" | head -c 300)"; echo -; return 0; }
  out=$(printf '%s' "$out" | tr -d ' \n')
  v=$(printf '%s' "$out" | sed -n 's/.*"value":\[[^],]*,"\([^"]*\)"\].*/\1/p')
  [ -n "$v" ] || v=$(printf '%s' "$out" | sed -n 's/.*"resultType":"scalar","result":\[[^],]*,"\([^"]*\)"\].*/\1/p')
  case "$v" in
    ''|NaN|*Inf) [[ $out == *'"status":"error"'* ]] && warn "Prometheus: $(printf '%s' "$out" | head -c 300) (query: $1)"
                 echo - ;;
    *) echo "$v" ;;
  esac
}
storage_lat() {   # storage_lat <PUT|GET|DELETE> <start-epoch> <end-epoch>
  local op=$1 api k q t r out=""
  case "$op" in PUT) api=PutObject ;; GET) api=GetObject ;; *) api=DeleteObject ;; esac
  if [ -n "$STORAGE_LAT_CMD" ]; then
    out=$(OP=$op S3_API=$api START_EPOCH=$2 END_EPOCH=$3 PODS=$PODS THREADS=$THREADS OBJ_CLASS=$OBJ_CLASS \
          bash -c "$STORAGE_LAT_CMD" 2>>"$RUN_DIR/console.log" | awk 'NF { print; exit }') \
      || warn "STORAGE_LAT_CMD failed for $op (see console.log)"
  else
    t=$(awk -v e="$3" -v w="$STORAGE_LAT_WAIT" 'BEGIN { printf "%d", e + w + 0.999 }')
    r=$(awk -v s="$2" -v t="$t" 'BEGIN { printf "%ds", t - s + 0.999 }')
    for k in AVG P50 P90 P99; do
      q="PROM_Q_$k"; q=${!q:-}
      if [ -z "$q" ]; then out="$out -"; continue; fi
      q=$(awk -v q="$q" -v a="$api" -v o="$op" -v r="$r" 'function rep(s, p, v,   i) { while ((i = index(s, p)) > 0) s = substr(s, 1, i - 1) v substr(s, i + length(p)); return s }
        BEGIN { lo = (o == "DELETE") ? "del" : tolower(o); q = rep(q, "%API%", a); q = rep(q, "%api%", tolower(a)); q = rep(q, "%op%", lo); print rep(q, "%range%", r) }')
      out="$out $(prom_query "$q" "$t")"
    done
  fi
  # numbers only, converted to ms; anything else is "-"
  echo "$out" | awk -v u="$([ -n "$STORAGE_LAT_CMD" ] && echo ms || echo "$PROM_UNIT")" '{ f = (u == "s") ? 1000 : (u == "us") ? 0.001 : 1
    for (i = 1; i <= 4; i++) printf "%s%s", (i > 1 ? " " : ""), ($i ~ /^[0-9.]+([eE][-+]?[0-9]+)?$/) ? sprintf("%.3f", $i * f) : "-"; printf "\n" }'
}

# The rows of this cell for the matrix CSV ($RUN_DIR/matrix.csv, and appended to MATRIX_CSV)
matrix_rows() {
  local i=0 ph phases op w st en vals pct cpu sl last=0 rng rows="$RUN_DIR/matrix.csv"
  case "${PGD_PHASES:-all}" in
    all)     phases="put get delete" ;;
    put-get) phases="put get" ;;
    delete)  phases="delete" ;;
  esac
  rng=$([ "$OBJ_CLASS" = large ] && echo "$MATRIX_LARGE" || echo "$MATRIX_SMALL")
  echo "$MATRIX_HDR" > "$rows"
  # phase windows from elbencho's start time + elapsed time ("start end" in epoch seconds)
  for ph in $phases; do
    w=""; [ -s "$RUN_DIR/$ph.csv" ] && w=$(awk -F, "$AWK_TIME"'
      NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next }
      /^[0-9]/ { s = iso2epoch($(h["ISO date"])); if (s != "") printf "%.3f %.3f\n", s, s + $(h["time ms [last]"]) / 1000; exit }' "$RUN_DIR/$ph.csv")
    printf -v "WIN_$ph" '%s' "$w"
    [ -n "$w" ] && last=${w#* }
  done
  if storage_lat_on && [ "$last" != 0 ]; then
    local pause; pause=$(awk -v l="$last" -v w="$STORAGE_LAT_WAIT" -v n="$(date +%s)" 'BEGIN { x = int(l + w - n + 1); print (x > 0 ? x : 0) }')
    [ "$pause" -gt 0 ] && { log "storage-side latency: waiting ${pause}s for the metrics of the last phase"; sleep "$pause"; }
  fi
  for ph in $phases; do
    i=$((i + 1)); op=$(echo "$ph" | tr 'a-z' 'A-Z'); w="WIN_$ph"; w=${!w}
    set -- test_no=$(( ${MATRIX_SEQ:-0} + i )) matrix_id="${MATRIX_ID:-}" operation="$op" size_class="$OBJ_CLASS" \
      object_size_range="$rng" pods="$PODS" threads_per_pod="$THREADS" total_threads=$((PODS * THREADS)) run_mode="$MATRIX_MODE" \
      dataset_objects="$PGD_OBJECTS" run_dir="$RUN_DIR"
    if [ -z "$w" ] || [ "$ph" = "$RUN_FAILED" ]; then matrix_row "$@" verdict=failed >> "$rows"; continue; fi
    st=${w% *}; en=${w#* }
    # elbencho csv: objects done, elapsed, client cpu, latency min/avg/max (per object and per request), MiB done
    vals=$(awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next }
      function v(k) { return (k in h && $(h[k]) != "") ? $(h[k]) : "-" }
      /^[0-9]/ { print v("entries [last]"), v("time ms [last]"), v("CPU% [last]"), v("Ent lat us [min]"), v("Ent lat us [avg]"),
                       v("Ent lat us [max]"), v("IO lat us [min]"), v("IO lat us [avg]"), v("IO lat us [max]"), v("MiB [last]"); exit }' "$RUN_DIR/$ph.csv")
    # p50 / p90 / p99 / p99.9 in us, per object ("Objects ...") and per request ("IO ..."). p50, p99 and p99.9 are
    # elbencho's own percentiles ("lat % us" line). elbencho prints no p90: it comes from the latency histogram
    # ("lat hist", --lathisto), computed the way elbencho computes its percentiles (upper bound of the bucket);
    # the histogram is also the fallback for the others
    pct=$(awk 'function pc(line, q,   b, n, i, kv, ub, c, tot, cum) { sub(/.*\[ */, "", line); sub(/ *\].*/, "", line)
          n = split(line, b, ", "); tot = 0; for (i = 1; i <= n; i++) { split(b[i], kv, ": "); ub[i] = kv[1]; c[i] = kv[2]; tot += c[i] }
          if (tot == 0) return ""; cum = 0; for (i = 1; i <= n; i++) { cum += c[i]; if (cum >= q / 100 * tot) return ub[i] } return ub[n] }
      function pp(line, q,   re) { re = q; gsub(/[.]/, "[.]", re)   # "99%<=9216" -> 9216 (q = 50, 99, 99.9)
          if (match(line, " " re "%<=[0-9]+")) return substr(line, RSTART + length(q) + 4, RLENGTH - length(q) - 4); return "" }
      function pick(a, b) { return (a != "") ? a : (b != "") ? b : "-" }
      / lat % us / { k = ($1 == "IO") ? "io" : "ent"; e50[k] = pp($0, "50"); e99[k] = pp($0, "99"); e999[k] = pp($0, "99.9") }
      / lat hist / { k = ($1 == "IO") ? "io" : "ent"; h50[k] = pc($0, 50); h90[k] = pc($0, 90); h99[k] = pc($0, 99); h999[k] = pc($0, 99.9) }
      END { for (j = 1; j <= 2; j++) { k = (j == 1) ? "ent" : "io"
              printf "%s%s %s %s %s", (j > 1 ? " " : ""), pick(e50[k], h50[k]), pick("", h90[k]), pick(e99[k], h99[k]), pick(e999[k], h999[k]) }
            printf "\n" }' "$RUN_DIR/$ph.txt" 2>/dev/null || echo "- - - - - - - -")
    cpu=$(cat "$RUN_DIR/$ph.cpu" 2>/dev/null || echo "- - - - -")
    sl="- - - -"; storage_lat_on && sl=$(storage_lat "$op" "$st" "$en")
    # shellcheck disable=SC2086
    matrix_row "$@" $(awk -v op="$op" -v b="${PGD_BYTES:-0}" -v nset="$PGD_OBJECTS" -v mode="$MATRIX_MODE" -v st="$st" -v en="$en" -v vals="$vals" -v pct="$pct" -v cpu="$cpu" -v sl="$sl" \
        -v cmax="$CLIENT_CPU_MAX" "$AWK_TIME"'
      function ms(x) { return (x == "-" || x == "") ? "" : sprintf("%.3f", x / 1000) }
      function n(x) { return (x == "-" || x == "") ? "" : x }
      BEGIN { split(vals, v, " "); split(pct, p, " "); split(cpu, c, " "); split(sl, s, " ")
        # objects / MiB actually done: count mode = the set once; time mode = what elbencho counted (repeats included).
        # DELETE moves no data: its MiB = deleted objects x the average object size of the set
        obj = v[1]; el = v[2] / 1000; avg = (nset > 0) ? b / nset : 0
        if (op == "DELETE") mib = obj * avg / 1048576; else if (mode == "time" && v[10] != "-") mib = v[10]; else mib = b / 1048576
        printf "objects=%s total_mib=%.1f avg_object_kib=%.1f elapsed_s=%.3f ", obj, mib, avg / 1024, el
        if (el > 0) { printf "ops_per_s=%.1f ", obj / el; if (op != "DELETE") printf "mib_per_s=%.1f ", mib / el }
        printf "lat_min_ms=%s lat_avg_ms=%s lat_max_ms=%s ", ms(v[4]), ms(v[5]), ms(v[6])
        printf "lat_p50_ms=%s lat_p90_ms=%s lat_p99_ms=%s lat_p99_9_ms=%s ", ms(p[1]), ms(p[2]), ms(p[3]), ms(p[4])
        if (op == "DELETE") { v[7] = v[4]; v[8] = v[5]; v[9] = v[6]; p[5] = p[1]; p[6] = p[2]; p[7] = p[3]; p[8] = p[4] }   # one request per object
        printf "clat_min_ms=%s clat_avg_ms=%s clat_max_ms=%s ", ms(v[7]), ms(v[8]), ms(v[9])
        printf "clat_p50_ms=%s clat_p90_ms=%s clat_p99_ms=%s clat_p99_9_ms=%s ", ms(p[5]), ms(p[6]), ms(p[7]), ms(p[8])
        printf "storage_lat_avg_ms=%s storage_lat_p50_ms=%s storage_lat_p90_ms=%s storage_lat_p99_ms=%s ", n(s[1]), n(s[2]), n(s[3]), n(s[4])
        printf "client_cpu_util_pct=%s pod_cpu_avg_cores=%s pod_cpu_busiest_cores=%s pod_cpu_busiest_pct=%s pod_cpu_throttled_pct=%s ", n(v[3]), n(c[1]), n(c[2]), n(c[3]), n(c[4])
        printf "verdict=%s start_utc=%s end_utc=%s\n", (c[3] != "-" && c[3] + 0 >= cmax + 0) ? "CLIENT-LIMITED" : "ok", epoch2iso(st), epoch2iso(en) }') >> "$rows"
  done
  [ -z "${MATRIX_CSV:-}" ] || tail -n +2 "$rows" >> "$MATRIX_CSV"
  echo "--- matrix rows (latencies in ms): $rows"
  awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next }
    function f(k) { return ($(h[k]) == "") ? "-" : $(h[k]) }
    { printf "%-4s %-7s %-6s pods=%-5s threads=%-3s ops/s=%-10s MiB/s=%-8s lat avg/p50/p90/p99 %s/%s/%s/%s  clat p50/p99 %s/%s  storage avg %s  cpu %s%%  %s\n",
        f("test_no"), f("operation"), f("size_class"), f("pods"), f("threads_per_pod"), f("ops_per_s"), f("mib_per_s"), f("lat_avg_ms"),
        f("lat_p50_ms"), f("lat_p90_ms"), f("lat_p99_ms"), f("clat_p50_ms"), f("clat_p99_ms"), f("storage_lat_avg_ms"), f("pod_cpu_busiest_pct"), f("verdict") }' "$rows"
}

post_summary() {
  [ "$TEST" = pgd ] && { matrix_rows; return 0; }
  ls "$RUN_DIR"/mix-read*.csv >/dev/null 2>&1 && ls "$RUN_DIR"/mix-write*.csv >/dev/null 2>&1 || return 0
  awk -F, 'FNR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $0~/^[0-9]/{o=$(h["IOPS [first]"]); m=$(h["MiB/s [first]"]); if(FILENAME~/read/){r+=o;rm+=m}else{w+=o;wm+=m}}
    END{t=r+w; sh=(t?100*r/t:0); printf "COMBINED  ops/s read=%d write=%d total=%d  (read share %.1f%%)  MiB/s read=%d write=%d total=%d\n", r,w,t,sh,rm,wm,rm+wm
      # READ_PCT splits the THREADS (readers / writers), not the requests: faster GETs give more than READ_PCT % reads
      if (t && want>0 && want<100 && (sh-want > 5 || want-sh > 5)) printf "NOTE      the request mix is %.0f/%.0f, not the %d/%d thread split: reads and writes have different latencies. For a %d%% request mix set READ_PCT=%d (estimate)\n", sh, 100-sh, want, 100-want, want, (sh>0 && sh<100 && want>0 && want<100) ? int(0.5 + 100/(1 + ((100-want)/want)^2 * sh/(100-sh))) : want}' \
    want="$READ_PCT" "$RUN_DIR"/mix-read*.csv "$RUN_DIR"/mix-write*.csv
  # split mode: which share of the requests each object size got (the threads are split by the BS_MIX weights)
  if [ "$MIX_SPLIT" = 1 ]; then
    awk -F, 'FNR==1{for(i=1;i<=NF;i++)h[$i]=i;next} $0~/^[0-9]/{f=FILENAME; sub(/.*\/mix-(read|write)-/,"",f); sub(/\.csv$/,"",f)
        o=$(h["IOPS [first]"]); n[f]+=o; t+=o; if(!(f in seen)){seen[f]=1; ord[++k]=f}}
      END{printf "SIZES     share of the requests:"; for(i=1;i<=k;i++) printf " %s=%.1f%%", ord[i], (t?100*n[ord[i]]/t:0); printf "  (BS_MIX=%s)\n", mix}' \
      mix="$BS_MIX" $(ls "$RUN_DIR"/mix-read-*.csv "$RUN_DIR"/mix-write-*.csv 2>/dev/null)
  fi
}

# s3_prefix_delete <step-name> <prefix> <bucket path> <buckets>: remove everything under <bucket>/<prefix> (not
# measured): list + DeleteObjects in batches of 1000 from one daemon, one thread per bucket, with live progress.
# Afterwards a listing checks that nothing is left. Returns 1 when the delete or the check fails.
s3_prefix_delete() {
  local step=$1 p=$2 bp=$3 nb=$4 cmd left
  cmd="elbencho \$ELBENCHO_S3 --hosts \"\${ELBENCHO_HOSTS%%,*}\" -t $nb --s3multidel 1000 --s3objprefix $(printf '%q' "$p") $(printf '%q' "$bp")"
  if [ "${PLAN:-0}" = 1 ]; then
    plan_add_untimed prep "$step"
    plan_record_step "$step" unmeasured 0 0 "untimed" "$cmd" prep
    return 0
  fi
  CUR_PHASE=$step; CUR_HINT="listing and deleting the objects under <bucket>/$p"
  ctl_run "elbencho $S3_AUTH --hosts \"\${ELBENCHO_HOSTS%%,*}\" $LIVE_FLAGS --liveint $LIVE_INT -t $nb --s3multidel 1000 --s3objprefix $(printf '%q' "$p") $(printf '%q' "$bp")" \
    2>&1 | tee -a "$RUN_DIR/console.log" || return 1
  # check: list what is left (at most 1000 keys per bucket are enough to know). elbencho prints no "Objects total"
  # line when it found nothing; a failed listing exits non-zero.
  left=$(ctl "elbencho $S3_AUTH --hosts \"\${ELBENCHO_HOSTS%%,*}\" --nolive -t $nb --s3listobj 1000 --s3objprefix $(printf '%q' "$p") $(printf '%q' "$bp") 2>&1 && echo LIST-OK" </dev/null \
         | tr -d '\r' | awk '/Objects total/ { n = $NF } /^LIST-OK$/ { ok = 1 } END { print ok ? n + 0 : "?" }')
  case "$left" in
    0) log "$step: nothing left under <bucket>/$p" ;;
    '?') warn "$step: could not list <bucket>/$p to check the delete" ;;
    *) warn "$step: $left object(s) still under <bucket>/$p after the delete"; return 1 ;;
  esac
  return 0
}

# s3_rank_delete <step> <prefix> <bucket path> <buckets> <rank-prefix>...: remove the objects that elbencho wrote
# with -n 1 (keys <prefix>r<rank>/d0/r<rank>-f<i>), as fast as the storage allows, with progress on screen.
#  - work units: every rank prefix split 10 ways by the first digit of the object number (r5/d0/r5-f0 .. -f9:
#    disjoint, as numbers have no leading zero), so even a few big ranks give many units;
#  - the units are dealt round-robin to every daemon pod; each pod runs a detached job (survives a dropped
#    kubectl connection) with CLEANUP_PAR parallel list + DeleteObjects (1000 keys per request) processes,
#    using the S3 settings of its own container. More pods, more parallel deletes;
#  - every POLL s one line: units done, objects deleted, objects/s, ETA;
#  - at the end a listing checks that nothing is left under <prefix> (if something is: one more pass).
s3_rank_prefixes() { local r; for ((r = 0; r < $2; r++)); do printf '%sr%d/\n' "$1" "$r"; done; }   # <prefix> <ranks>
s3_rank_delete() {
  local step=$1 p=$2 bp=$3 nb=$4; shift 4
  local units=() rp r d i np=$PODS par=${CLEANUP_PAR:-16} jd left
  for rp in "$@"; do r=${rp%/}; r=${r##*/}; for d in 0 1 2 3 4 5 6 7 8 9; do units+=("${rp}d0/$r-f$d"); done; done
  [ "$np" -gt "${#units[@]}" ] && np=${#units[@]}
  if [ "${PLAN:-0}" = 1 ]; then
    plan_add_untimed prep "$step"
    plan_record_step "$step" unmeasured 0 0 "untimed" "${#units[@]} key ranges under $p ($# thread prefixes x 10), dealt to $np pod(s), $par in parallel per pod, each: elbencho \$ELBENCHO_S3 -t $nb --s3multidel 1000 --s3objprefix ${p}r<rank>/d0/r<rank>-f<digit> $bp" prep
    return 0
  fi
  jd="/tmp/eb-del-$RUN_ID-$step"
  log "$step: ${#units[@]} key ranges under <bucket>/$p on $np pod(s), $par parallel deletes per pod"
  # start one detached job per pod
  for ((i = 0; i < np; i++)); do
    { cat <<SH
cd $jd || exit 1
del() {
  local out rc n
  out=\$(elbencho $S3_AUTH --nolive -t $nb --s3multidel 1000 --s3objprefix "\$1" $(printf '%q' "$bp") 2>&1); rc=\$?
  n=\$(printf '%s\n' "\$out" | awk '/Objects total/ { n = \$NF } END { print n + 0 }')
  if [ \$rc = 0 ]; then echo "\$n" >> done; else echo "\$1: \$(printf '%s\n' "\$out" | grep -v '^ *\$' | tail -3 | tr '\n' ' ')" >> fail; fi
}
export -f del
xargs -P $par -n 1 bash -c 'del "\$0"' < units
echo \$? > rc
SH
    } > "$RUN_DIR/.del-$i.sh"
    for ((r = i; r < ${#units[@]}; r += np)); do printf '%s\n' "${units[r]}"; done > "$RUN_DIR/.del-$i.units"
    $K exec "$FULL-$i" -c elbencho -- bash -c "rm -rf $jd && mkdir -p $jd && : > $jd/done && : > $jd/fail" </dev/null \
      && $K exec -i "$FULL-$i" -c elbencho -- bash -c "cat > $jd/run.sh" < "$RUN_DIR/.del-$i.sh" \
      && $K exec -i "$FULL-$i" -c elbencho -- bash -c "cat > $jd/units" < "$RUN_DIR/.del-$i.units" \
      && $K exec "$FULL-$i" -c elbencho -- bash -c "cd $jd && { nohup setsid bash run.sh > out 2>&1 < /dev/null & }" </dev/null \
      || { warn "$step: could not start the delete in pod $FULL-$i"; return 1; }
    rm -f "$RUN_DIR/.del-$i.sh" "$RUN_DIR/.del-$i.units"
  done
  # Ctrl+C stops the delete in the pods as well
  trap 'for ((i = 0; i < np; i++)); do $K exec "$FULL-$i" -c elbencho -- bash -c "pkill -f \"$jd\" ; pkill -f \"s3objprefix $p\"" </dev/null >/dev/null 2>&1 & done; wait; exit 130' INT TERM
  local t0 now st fin nu no nf line tot=${#units[@]} last_no=0 last_t eta rate
  t0=$(date +%s); last_t=$t0
  while :; do
    sleep "${POLL:-5}"
    st=$(for ((i = 0; i < np; i++)); do
           $K exec "$FULL-$i" -c elbencho -- bash -c "cd $jd 2>/dev/null && echo \$(cat rc 2>/dev/null || echo -) \$(wc -l < done) \$(awk '{ s += \$1 } END { print s + 0 }' done) \$(wc -l < fail) || echo x 0 0 0" </dev/null 2>/dev/null | tr -d '\r' &
         done; wait)
    fin=$(awk '$1 != "-" && $1 != "x"' <<< "$st" | grep -c .); nu=$(awk '{ s += $2 } END { print s + 0 }' <<< "$st")
    no=$(awk '{ s += $3 } END { print s + 0 }' <<< "$st"); nf=$(awk '{ s += $4 } END { print s + 0 }' <<< "$st")
    now=$(date +%s)
    rate=$(( (no - last_no) / ( now - last_t > 0 ? now - last_t : 1 ) )); last_no=$no; last_t=$now
    eta=""; [ "$nu" -gt 0 ] && [ "$nu" -lt "$tot" ] && eta=", ~$(plan_fmt_dur $(( (now - t0) * (tot - nu) / nu ))) left"
    line="$step: $nu of $tot key ranges done, $no objects deleted ($rate/s)$eta, $((now - t0))s"
    [ "$nf" -gt 0 ] && line="$line, $nf FAILED"
    echo "$line" | tee -a "$RUN_DIR/console.log"
    [ "$fin" -ge "$np" ] && break
    if [ "$(grep -c '^x' <<< "$st")" -gt 0 ] && [ $((now - t0)) -gt 60 ] && [ "$nu" = 0 ]; then warn "$step: cannot read the progress of the delete in the pods"; fi
  done
  trap - INT TERM
  log "$step: $no objects deleted in $(plan_fmt_dur $(( $(date +%s) - t0 )))"
  if [ "$nf" -gt 0 ]; then
    for ((i = 0; i < np; i++)); do $K exec "$FULL-$i" -c elbencho -- bash -c "head -3 $jd/fail" </dev/null 2>/dev/null; done | head -5 | sed 's/^/  /' >&2
  fi
  for ((i = 0; i < np; i++)); do $K exec "$FULL-$i" -c elbencho -- rm -rf "$jd" </dev/null >/dev/null 2>&1 & done; wait
  [ "$nf" -gt 0 ] && return 1
  left=$(ctl "elbencho $S3_AUTH --hosts \"\${ELBENCHO_HOSTS%%,*}\" --nolive -t $nb --s3listobj 1000 --s3objprefix $(printf '%q' "$p") $(printf '%q' "$bp") 2>&1 && echo LIST-OK" </dev/null \
         | tr -d '\r' | awk '/Objects total/ { n = $NF } /^LIST-OK$/ { ok = 1 } END { print ok ? n + 0 : "?" }')
  case "$left" in
    0) log "$step: nothing left under <bucket>/$p" ;;
    '?') warn "$step: could not list <bucket>/$p to check the delete" ;;
    *) warn "$step: $left object(s) still under <bucket>/$p after the delete - one more pass over the whole prefix"
       s3_prefix_delete "$step" "$p" "$bp" "$nb" || return 1 ;;
  esac
  return 0
}

# WRITE_MODE=fresh (tests 01 03 09): every PUT creates a key that never existed. Overwriting a key costs many object
# stores more (old version / garbage collection, versioning) or less (no new index entry) than a new one, so the
# two are measured separately. The objects of the run go to their own prefix, are written ONCE (no loop, at most
# DURATION s) and removed afterwards (not measured; keys that were never written count as deleted).
s3_fresh() {   # s3_fresh <size args: -n 1 -N n -s size -b block>
  local p="fresh/$RUN_ID/" rc=0 nb=$BUCKETS
  if [ "${PLAN:-0}" = 1 ]; then
    case "$FRESH_CLEANUP" in
      0|none|off) plan_add_prep_note "no (WRITE_MODE=fresh writes new keys under <bucket>/$p; FRESH_CLEANUP=$FRESH_CLEANUP skips deletion)" ;;
      parallel)   plan_add_prep_note "no (WRITE_MODE=fresh writes new keys under <bucket>/$p and removes them in parallel across all pods)" ;;
      *)          plan_add_prep_note "no (WRITE_MODE=fresh writes new keys under <bucket>/$p and removes them afterwards)" ;;
    esac
  fi
  log "WRITE_MODE=fresh: new keys under <bucket>/$p, every object written once (at most ${DURATION}s)"
  eb "$TNAME" 1 ELBENCHO_HOSTS -w -t "$THREADS" --iodepth "$IODEPTH" "$@" --s3objprefix "$p" --timelimit "$DURATION" "$BUCKETS_PATH" || rc=$?
  case "$FRESH_CLEANUP" in
    0|none|off)
      log "FRESH_CLEANUP=$FRESH_CLEANUP: skipping object cleanup — objects remain under <bucket>/$p (remove via storage UI/Trash/Lifecycle)"
      return $rc ;;
    parallel)
      log "removing the objects of the fresh run in parallel across all $PODS pod(s) (not measured): <bucket>/$p"
      eb fresh-cleanup 0 ELBENCHO_HOSTS -F --nodelerr -t "$THREADS" "$@" --s3objprefix "$p" "$BUCKETS_PATH" \
        || warn "cleanup failed: objects under <bucket>/$p stay (remove them with your S3 tools)"
      if [ "${PLAN:-0}" != 1 ]; then ctl "rm -f $REMOTE_DIR/fresh-cleanup.csv $REMOTE_DIR/fresh-cleanup.txt" || true; fi
      return $rc ;;
  esac
  # Remove every object under the prefix, whatever each thread managed to write: list + DeleteObjects (batches of
  # 1000) per thread prefix r<rank>/, spread over every service instance of every pod. S3 without DeleteObjects:
  # key by key over all -N keys of every thread.
  [ "$LAYOUT" = single ] && nb=1
  log "removing the objects of the fresh run (not measured): list + delete under <bucket>/$p on all $PODS pod(s) in parallel (FRESH_CLEANUP=0 to skip)"
  local subs; mapfile -t subs < <(s3_rank_prefixes "$p" "$((PODS * THREADS))")
  if ! s3_rank_delete fresh-cleanup "$p" "$BUCKETS_PATH" "$nb" "${subs[@]}"; then
    warn "multi-object delete failed - deleting key by key"
    eb fresh-cleanup 0 ELBENCHO_HOSTS -F --nodelerr -t "$THREADS" "$@" --s3objprefix "$p" "$BUCKETS_PATH" \
      || warn "cleanup failed: objects under <bucket>/$p stay (remove them with your S3 tools)"
    ctl "rm -f $REMOTE_DIR/fresh-cleanup.csv $REMOTE_DIR/fresh-cleanup.txt" || true   # not a result
  fi
  return $rc
}

run_test() {
  [ "$TEST" = pgd ] && { pgd_test; return 0; }   # its own bucket (custom tree mode: one bucket)
  mkbuckets
  case "$TEST" in
    01|09) if [ "$WRITE_MODE" = fresh ]; then s3_fresh -n 1 -N "${OBJECTS:-1}" -s "$OBJ_SIZE" -b "$OBJ_SIZE"
           else prepare_iops   # overwrite: every PUT replaces an existing object (the same keys in a loop)
                eb "$TNAME" 1 ELBENCHO_HOSTS -w -t "$THREADS" --iodepth "$IODEPTH" "${IOPS_DS[@]}" "${TIMED[@]}" "$BUCKETS_PATH"; fi ;;
    02|08) prepare_iops
           eb "$TNAME" 1 ELBENCHO_HOSTS -r --s3randobj --s3fastget -t "$THREADS" --iodepth "$IODEPTH" "${IOPS_DS[@]}" \
              --randamount "$(( $(dataset_bytes) * 1000 ))" "${TIMED[@]}" "$BUCKETS_PATH" ;;
    03)    if [ "$WRITE_MODE" = fresh ]; then s3_fresh -n 1 -N "$OBJECTS" -s "$OBJ_SIZE" -b "$BS"
           else prepare_tput
                eb "$TNAME" 1 ELBENCHO_HOSTS -w -t "$THREADS" --iodepth "$IODEPTH" -n 1 -N "$OBJECTS" -s "$OBJ_SIZE" -b "$BS" --s3objprefix tput/ "${TIMED[@]}" "$BUCKETS_PATH"; fi ;;
    04)    prepare_tput
           eb "$TNAME" 1 ELBENCHO_HOSTS -r --s3fastget -t "$THREADS" --iodepth "$IODEPTH" -n 1 -N "$OBJECTS" -s "$OBJ_SIZE" -b "$BS" --s3objprefix tput/ "${TIMED[@]}" "$BUCKETS_PATH" ;;
    05|06|07) mix_test ;;
    10)    local l=(-t 1 -n 1 -N 1000 -s "$BS" -b "$BS" --s3objprefix lat/)
           local lp=$LAT_EFF_PODS
           # The GET phase reads all 1000 objects of every active daemon. The timed PUT phase may stop before it has
           # written them all (a slow S3 needs > DURATION for 1000 PUTs), so write them once beforehand.
           local sig="$BUCKETS_PATH,obj=$BS"
           if s3_need_prepare_ranks lat "$sig" "lat/" 1000 "$lp"; then
             log "preparing $((1000 * lp)) objects of $BS for the GET phase"
             PROG_OBJ=$((1000 * lp))
             eb prepare 0 "$LAT_HOSTS" -w -t 1 -n 1 -N 1000 -s "$BS" -b "$BS" --s3objprefix lat/ "$BUCKETS_PATH"
             ds_set lat "$sig,ranks=$lp"
           fi
           lat_log
           eb lat-put 1 "$LAT_HOSTS" -w "${l[@]}" "${TIMED[@]}" "$BUCKETS_PATH"
           eb lat-get 1 "$LAT_HOSTS" -r --s3randobj --s3fastget "${l[@]}" --randamount "$(( $(dataset_bytes) * 1000 ))" "${TIMED[@]}" "$BUCKETS_PATH" ;;
    16)    # random byte-range GETs inside large objects (analytics engines reading Parquet/ORC)
           local r=(-n 1 -N "$OBJECTS" -s "$OBJ_SIZE" --s3objprefix range/)
           local sig="$BUCKETS_PATH,obj=$OBJ_SIZE,n=$OBJECTS"
           local pt=$THREADS; [ "${PREP_MIN_THREADS:-0}" -gt "$pt" ] 2>/dev/null && pt=$PREP_MIN_THREADS
           if s3_need_prepare_ranks range "$sig" "range/" "$OBJECTS" "$((PODS * THREADS))"; then
             log "preparing $((OBJECTS*pt*PODS)) objects of $OBJ_SIZE"
             PROG_OBJ=$((OBJECTS * pt * PODS))
             eb prepare 0 ELBENCHO_HOSTS -w -t "$pt" "${r[@]}" -b 16m "$BUCKETS_PATH"
             ds_set range "$sig,ranks=$((PODS * pt))"
           fi
           log "random ranged GETs ($RANGE_BS) at random offsets of random objects"
           eb "$TNAME" 1 ELBENCHO_HOSTS -r --s3randobj --s3fastget -t "$THREADS" --iodepth "$IODEPTH" "${r[@]}" -b "$RANGE_BS" \
              --randamount "$(( $(dataset_bytes) * 1000 ))" "${TIMED[@]}" "$BUCKETS_PATH" ;;
    11)    [ -z "${META_DIRS:-}" ] || warn "META_DIRS has no effect on S3 (objects have no directories)"
           local m=(-t "$THREADS" -n 1 -N "$META_FILES" -s 0 --s3objprefix meta/)
           eb meta-create 1 ELBENCHO_HOSTS -w "${m[@]}" "$BUCKETS_PATH"
           eb meta-list   1 ELBENCHO_HOSTS --s3listobjpar "${m[@]}" "$BUCKETS_PATH"
           eb meta-head   1 ELBENCHO_HOSTS --stat "${m[@]}" "$BUCKETS_PATH"
           eb meta-delete 1 ELBENCHO_HOSTS -F "${m[@]}" "$BUCKETS_PATH" ;;
  esac
}
