# Parameter defaults, unit helpers, validation, and params.env writer. Sourced by run.sh.

# sizes: 4k / 16m / 2g / 1t / 50Gi / 1TiB / plain bytes -> bytes ; bytes -> "1.5 GiB"
to_bytes() {
  local v; v=$(printf "%s" "$1" | tr "A-Z" "a-z"); v=${v%b}; v=${v%i}
  awk -v v="$v" 'BEGIN{ n=v+0; u=substr(v,length(v)); m=1
    if(u=="k")m=1024; else if(u=="m")m=1048576; else if(u=="g")m=1073741824; else if(u=="t")m=1099511627776
    printf "%.0f\n", n*m }'
}
hr() { awk -v b="$1" 'BEGIN{ split("B KiB MiB GiB TiB PiB",u," "); i=1; while (b>=1024 && i<6) { b/=1024; i++ } printf "%.1f %s", b, u[i] }'; }
# average size of a weighted mix "32k:1,64k:2" (or a single size) in bytes
mix_avg() { local tot=0 w=0 e s n; for e in ${1//,/ }; do s=$(to_bytes "${e%%:*}"); n=${e#*:}; [ "$n" = "$e" ] && n=1; tot=$((tot + s*n)); w=$((w + n)); done; echo $((tot / w)); }

# CPU quantity ("8", "1.5", "500m") -> millicores
to_milli() { awk -v v="$1" 'BEGIN{ if (v ~ /m$/) printf "%d\n", v+0; else printf "%d\n", v*1000 }'; }

init_global_defaults() {
# ---------------------------------------------------------------- defaults ---
# Global defaults (protocol profile and per-test defaults come on top; KEY=VALUE always wins).
: "${NAMESPACE:=elbencho-bench}"
: "${RELEASE_PREFIX:=eb}"
: "${CHART:=$REPO_DIR/charts/elbencho}"
: "${IMAGE_REPO:=}"            # default: chart default (rafmoshe2500/elbencho, see ../Dockerfile)
: "${IMAGE_TAG:=}"             # default: chart default (v<appVersion>)
: "${PODS:=auto}"              # number of elbencho daemons (load generators); auto = PODS_PER_NODE on every node
: "${PODS_PER_NODE:=1}"        # PODS=auto: daemons per node
: "${TOLERATE_ALL:=}"          # 1 = tolerate every node taint (control plane...). Default: 1 with PODS=auto, else 0
: "${SPREAD:=preferred}"       # spread daemons over nodes: preferred | required | even | none
: "${NODE_SELECTOR:=}"         # e.g. "node-role/bench=true" (key=value)
: "${CPU:=}"                   # cpu request per daemon pod, e.g. "8"; auto = CPU_SHARE % of the free CPU of the
                               # weakest node, divided between its daemons; none = no request (default with PODS=auto: auto)
: "${CPU_SHARE:=80}"           # CPU=auto: percent of a node's free CPU given to its daemons
: "${CPU_LIMIT:=0}"            # 1 = cpu limit = request (Guaranteed QoS / static CPU manager). 0 = request only:
                               #     no CFS throttling, which would show up as storage latency
: "${MEMORY:=}"                # memory request+limit per daemon, e.g. "16Gi"
: "${CLIENT_CPU:=1}"           # 1 = measure the CPU the daemons used in every measured phase (cgroup counters)
: "${CLIENT_CPU_MAX:=80}"      # busiest daemon above this % of its CPU -> the result is client-limited
: "${NET_GBPS:=}"              # NIC speed of a load generator node in Gbit/s (e.g. 25). Unset: the network is shown, not judged
: "${NET_MAX_PCT:=80}"         # busiest node above this % of NET_GBPS (one direction) -> the result is NET-LIMITED
# Latency targets in ms, "avg/p99", for the verdict of every run and where test 17 stops:
#   LAT_READ  LAT_WRITE   (defaults per protocol in profile.env; TPUT_LAT_FACTOR multiplies them for 03 04 07)
# Dataset (all protocols): DATASET_SIZE = total size of all pods together. The number of files / objects per
#   thread follows from it and the file / object size (FILE_SIZE, OBJ_SIZE). Defaults in profile.env / below.
: "${IOPS_COVER_MIN:=20}"      # IOPS tests: warn when the random IO goes through the dataset faster than this (min)
: "${DATASET_SIZE:=}"          # total dataset; default: nfs/xfs/raw-block 4t, S3 16g (IOPS, mixes) / 4t (throughput)
: "${PREPARE:=auto}"           # dataset creation before read/mixed tests: auto | always | never
: "${PRECOND:=fill}"           # raw-block / xfs preconditioning: none | fill | seq2x | steady (SNIA SSS PTS)
: "${PRECOND_BS:=4k}"          # PRECOND=steady: random-write block size
: "${PRECOND_ROUND_S:=60}"     # PRECOND=steady: seconds per random-write round
: "${PRECOND_MAX_ROUNDS:=25}"  # PRECOND=steady: maximum number of rounds
: "${KEEP:=1}"                 # 1 = keep the deployment for the next test (see cleanup.sh)
: "${LIVE:=1}"                 # 1 = live progress lines during the run
: "${LAT:=1}"                  # 1 = latency + percentiles (p99, p99.9, p99.99)
: "${LAT_PODS:=1}"             # test 10 (QD1 latency): run on the first N daemons only (all = every daemon)
: "${EXTRA_ARGS:=}"            # extra elbencho args for the measured phases
# Measurement quality (see README "Methodology"):
: "${WARMUP:=}"                # s of unmeasured load before every timed measured phase (same args). Default 30, 0 for test 18
: "${COOLDOWN:=0}"             # s to wait between a write phase / prepare and a following read phase (0 = off)
: "${COOLDOWN_CMD:=}"          # optional command polled on the operator host until exit 0 or COOLDOWN timeout
: "${REPEATS:=1}"              # run the measured part N times: median / min / max / CoV per phase (prepare runs once)
: "${STEADY_COV:=10}"          # a phase is "unsteady" when the per-interval rate varies more than this % (CoV) ...
: "${STEADY_DRIFT:=10}"        # ... or the last third differs from the first third by more than this %
: "${SKEW_MAX_PCT:=125}"       # PODS > 1: warn when fastest/slowest daemon IOPS (--svcminmax) exceeds this % (125 = 1.25x)
: "${LIVE_INT:=}"              # ms between live samples (console + <phase>.live time series). Default: ~30 samples per phase, 1000-5000
: "${WRITE_MODE:=overwrite}"   # write tests: 03 (nfs, xfs), 01 03 09 (s3). overwrite = rewrite an existing, prepared dataset
                               # fresh = write data that did not exist before (new files / new object keys, removed afterwards)
: "${FRESH_CLEANUP:=1}"        # S3 WRITE_MODE=fresh cleanup: 1|multidel (list+DeleteObjects), parallel (all pods -F), 0|none|off (skip)
: "${MIX_MODE:=auto}"           # S3 mixes 05-07: tree (one object list) | split (one run per object size) | auto (tree up to MIX_TREE_MAX objects)
: "${MIX_TREE_MAX:=2000000}"
: "${PREP_IODEPTH:=16}"         # S3 split mixes: PUTs in flight per prepare thread
: "${CLEANUP_PAR:=16}"          # S3 cleanups (fresh, mixes): parallel list+delete processes per daemon pod
: "${MIX_CLEANUP:=1}"          # S3 mixes 05-07: remove the objects the writers created (<bucket>/mix-NN/w/) after the run
: "${HELM_ARGS:=}"             # extra helm args, e.g. "--set tolerations[0].operator=Exists"
: "${RESULTS_DIR:=$BENCH_DIR/results}"
[[ $TEST == 18 || $TEST == pgd ]] && : "${WAIT_TIMEOUT:=30m}"   # the matrix goes up to 1024 pods
: "${WAIT_TIMEOUT:=10m}"
: "${STORAGE_CACHE:=}"         # cache of the storage system (controllers DRAM/NVRAM + SSD cache), e.g. 512g
: "${CACHE_FACTOR:=2}"         # the dataset should be at least CACHE_FACTOR x STORAGE_CACHE
: "${CACHE_CHECK:=warn}"       # warn | fail | off
: "${BLOCKVARPCT:=}"           # % of every written block refilled with random data (elbencho default 100 =
                               # incompressible). Lower = compressible/dedupable data, e.g. 50
: "${DETACH:=1}"               # 1 = benchmarks run detached in the controller pod and survive a lost
                               #     kubectl connection (VPN/SSH drop); output is polled every POLL s
: "${POLL:=5}"
: "${HEARTBEAT:=30}"           # a status line after this many seconds without new output (connect, treefile upload,
                               # waiting for a common start): no phase looks like a hang. 0 = off
: "${AIO:=auto}"              # async IO (libaio, used when IODEPTH > 1) on nfs/xfs/raw-block:
                               #   auto   = check once in a pod; if the cluster blocks it (seccomp), emulate it
                               #   emulate= never use libaio: THREADS x IODEPTH threads with IODEPTH=1
                               #   native = no check, no fallback (fails if libaio is blocked)
: "${AIO_MAX_THREADS:=1024}"   # cap for the emulated thread count
: "${RECONNECT_TIMEOUT:=3600}" # give up after this many seconds without a working connection
: "${START_DELAY:=auto}"       # two runs at once (S3 05-07, test 14 CKPT_MODE=async): seconds until their common
                               # start. auto = time their setup with a dry run first (see eb_pair)
: "${CPU_SAMPLE_PODS:=64}"   # with more pods, the CPU of this many pods (evenly spread) is sampled
: "${NET_IFACE:=}"
  return 0
}

init_protocol_and_test() {
# shellcheck disable=SC1090
source "$BENCH_DIR/$PROTO/profile.env"
for v in LAT_AVG_MAX LAT_P99_MAX LAT_READ_AVG_MAX LAT_READ_P99_MAX LAT_WRITE_AVG_MAX LAT_WRITE_P99_MAX \
         TPUT_DATASET EXPECTED_IOPS TPUT_OBJ_SIZE TPUT_OBJECTS RANGE_OBJ_SIZE RANGE_OBJECTS OBJECTS MIX_OBJECTS \
         SWEEP_FILE_SIZE SWEEP_DEV_SIZE SWEEP_OBJECTS; do
  [ -z "${!v+x}" ] || die "$v was replaced: latency targets are LAT_READ=avg/p99 and LAT_WRITE=avg/p99 (e.g. LAT_WRITE=2/10); datasets are DATASET_SIZE (+ FILE_SIZE / OBJ_SIZE), sweeps SWEEP_DATASET_SIZE. See benchmarks/README.md"
done
: "${LAT_READ=}"; : "${LAT_WRITE=}"
for v in LAT_READ LAT_WRITE; do
  [[ ${!v} =~ ^(([0-9.]+|-)(/([0-9.]+|-))?)?$ ]] || die "$v must be avg/p99 in ms, e.g. 2/5 (or -/5 for p99 only), got '${!v}'"
done
: "${TPUT_LAT_FACTOR:=10}"

case "$PROTO" in
  nfs|xfs) FAMILY=file ;;
  raw-block) FAMILY=block ;;
  s3) FAMILY=s3 ;;
esac

# ------------------------------------------------------------ test catalog ---
# name | layout (multi = every daemon on its own volume/buckets, single = one shared PVC/bucket)
case "$TEST" in
  01) TNAME=write-iops ;;          02) TNAME=read-iops ;;
  03) TNAME=write-throughput ;;    04) TNAME=read-throughput ;;
  05) TNAME=mix70-32k-128k ;;      06) TNAME=mix70-4k ;;
  07) TNAME=mix70-256k-1m ;;
  08) TNAME=single-target-read-iops ;;  09) TNAME=single-target-write-iops ;;
  10) TNAME=latency-qd1 ;;         11) TNAME=metadata ;;
  12) TNAME=scaling-sweep ;;
  13) die "test 13 is now part of test 12: ./12-scaling-sweep.sh SWEEP_PODS=<pods> SWEEP_IODEPTH=\"1 2 4 8 16 32 64 128\"" ;;
  14) TNAME=ai-training ;;         15) TNAME=ai-inference ;;
  16) TNAME=range-read ;;
  17) TNAME=find-max ;;
  19) TNAME=latency-curve ;;
  18) TNAME=put-get-delete-matrix ;;
  pgd) TNAME=put-get-delete ;;      # one cell of test 18 (PODS, THREADS, OBJ_CLASS); test 18 runs it per cell
  deploy) TNAME=deploy ;;           # only deploy the daemons + controller, for elbencho runs by hand
  *) die "unknown test id '$TEST'" ;;
esac
case "$TEST" in
  11) [ "$FAMILY" != block ] || die "test 11 (metadata) needs a filesystem - not available for raw-block" ;;
  14|15) [ "$PROTO" = nfs ] || [ "$PROTO" = s3 ] || die "tests 14/15 (AI) are for nfs and s3 (shared datasets)" ;;
  16) [ "$FAMILY" = s3 ] || die "test 16 (range reads in large objects) is for s3" ;;
  18|pgd) [ "$FAMILY" = s3 ] || die "test 18 (PUT / GET / DELETE matrix) is for s3" ;;
esac
# AI tests: one dataset shared by all pods (like a real training cluster / inference fleet)
LAYOUT=multi; [[ $TEST == 08 || $TEST == 09 || $TEST == 14 || $TEST == 15 ]] && LAYOUT=single

# Per-test defaults
case "$TEST" in
  01|02|08|09) : "${BS:=4k}"; : "${THREADS:=16}"; : "${IODEPTH:=16}" ;;
  03|04)       : "${BS:=1m}"; : "${THREADS:=8}";  : "${IODEPTH:=4}" ;;
  05)          : "${BS_MIX:=32k:1,64k:1,128k:1}";  : "${THREADS:=16}"; : "${IODEPTH:=8}" ;;
  06)          : "${BS_MIX:=$MIX_SMALL_DEFAULT}";  : "${THREADS:=16}"; : "${IODEPTH:=16}" ;;
  07)          : "${BS_MIX:=256k:1,512k:1,1m:1}";  : "${THREADS:=8}";  : "${IODEPTH:=4}" ;;
  10)          : "${BS:=4k}"; THREADS=${LAT_THREADS:-1}; IODEPTH=${LAT_IODEPTH:-1} ;;  # always QD1 unless LAT_*
  11)          : "${THREADS:=16}"; : "${IODEPTH:=1}" ;;
esac
: "${READ_PCT:=70}"
[[ $READ_PCT =~ ^[0-9]+$ ]] && [ "$READ_PCT" -ge 1 ] && [ "$READ_PCT" -le 99 ] || die "READ_PCT must be a whole percent 1..99 (reads in the mixes 05-07; 0 / 100 = use the write / read tests), got '$READ_PCT'"
# S3: concurrency comes from threads (one request in flight per thread by default) and the
# "block" of the IOPS tests is the object size; throughput tests use 16 MiB multipart parts.
if [ "$FAMILY" = s3 ]; then
  case "$TEST" in
    01|02|08|09) THREADS=${USER_THREADS:-32}; IODEPTH=1; OBJ_SIZE=${USER_BS:-${OBJ_SIZE:-4k}}; BS=$OBJ_SIZE   # BS = OBJ_SIZE here
                 # verified with elbencho 3.3-3: one PUT/GET per object is always synchronous, --iodepth changes nothing
                 [ "${USER_IODEPTH:-1}" = 1 ] || warn "IODEPTH has no effect on S3 whole-object requests (concurrency = PODS x THREADS) - using IODEPTH=1; raise THREADS instead" ;;
    03|04)       THREADS=${USER_THREADS:-16}; IODEPTH=${USER_IODEPTH:-1}; BS=${USER_BS:-16m}; : "${OBJ_SIZE:=256m}" ;;
    05|06|07)    THREADS=${USER_THREADS:-20} ;;
    16)          THREADS=${USER_THREADS:-16}; IODEPTH=${USER_IODEPTH:-1}; : "${OBJ_SIZE:=256m}" ;;
    pgd)         THREADS=${USER_THREADS:-8}; IODEPTH=1; : "${OBJ_CLASS:=large}"
                 case "$OBJ_CLASS" in large|small) ;; *) die "OBJ_CLASS must be large or small, got '$OBJ_CLASS'" ;; esac
                 [ "$LAT" = 1 ] || { warn "test 18 measures latency: LAT=1"; LAT=1; } ;;
  esac
fi

# ----------------------------------------- S3 PUT / GET / DELETE matrix (18) ---
# Every cell of PODS x THREADS x object class runs three tests on one set of objects: PUT (every object once),
# GET (every object once), DELETE (every object once). Object sizes are uniformly random within the range of
# the class; one object = one S3 request (multipart parts must be >= 5 MiB, so a 1-4 MiB "block" is the whole
# object). Objects per cell = <class>_OBJS per thread x PODS x THREADS, at least <class>_MIN, at most
# <class>_MAX (and at least one per thread).
: "${MATRIX_LARGE:=1m-4m}"        # object size range of the "large" class
: "${MATRIX_SMALL:=3k-4k}"        # object size range of the "small" class
: "${MATRIX_LARGE_OBJS:=10}";  : "${MATRIX_LARGE_MIN:=500}";  : "${MATRIX_LARGE_MAX:=100000}"
: "${MATRIX_SMALL_OBJS:=50}";  : "${MATRIX_SMALL_MIN:=5000}"; : "${MATRIX_SMALL_MAX:=300000}"
# time  = PUT and GET loop over the object set for DURATION s each (default 600), DELETE removes the set (at most DURATION s)
# count = every phase handles every object exactly once, as long as that takes
: "${MATRIX_MODE:=time}"
case "$MATRIX_MODE" in time|count) ;; *) die "MATRIX_MODE must be time or count, got '$MATRIX_MODE'" ;; esac
# per-cell = PUT -> GET -> DELETE per cell (default; only one cell's objects live in S3 at a time)
# end      = PUT -> GET for every cell first (zero deletes during the sweep, so deletion GC cannot affect PUT/GET),
#            then measured DELETE for every cell at the end (reverse pod order so the StatefulSet only scales down)
: "${MATRIX_DELETE:=per-cell}"
case "$MATRIX_DELETE" in per-cell|end) ;; *) die "MATRIX_DELETE must be per-cell or end, got '$MATRIX_DELETE'" ;; esac
: "${PGD_PHASES:=all}"
case "$PGD_PHASES" in all|put-get|delete) ;; *) die "PGD_PHASES must be all, put-get or delete, got '$PGD_PHASES'" ;; esac
: "${MATRIX_SEED:=42}"
if [[ $TEST == 18 || $TEST == pgd ]]; then
  : "${DURATION:=600}"         # 10 min per measured run (the default DURATION of the other tests is 300)
  : "${REST:=600}"             # pause before every measured PUT / GET / DELETE except the first of the matrix (0 = off)
  rest_check "$REST"
  [ "$DURATION" -ge 1 ] 2>/dev/null || die "DURATION must be seconds >= 1, got '$DURATION'"
fi
  return 0
}

validate_params() {
: "${DURATION:=300}"           # seconds per timed phase (5 min: past write caches, steadier numbers)
[[ $TEST == 18 || $TEST == pgd ]] && : "${WARMUP:=0}"
: "${WARMUP:=30}"
case "$WRITE_MODE" in overwrite|fresh) ;; *) die "WRITE_MODE must be overwrite or fresh, got '$WRITE_MODE'" ;; esac
case "$FRESH_CLEANUP" in 1|multidel|0|none|off|parallel) ;; *) die "FRESH_CLEANUP must be 1|multidel, parallel, or 0|none|off, got '$FRESH_CLEANUP'" ;; esac
case "$MIX_MODE" in auto|tree|split) ;; *) die "MIX_MODE must be auto, tree or split, got '$MIX_MODE'" ;; esac
[[ $MIX_TREE_MAX =~ ^[0-9]+$ ]] || die "MIX_TREE_MAX must be a number of objects, got '$MIX_TREE_MAX'"
[[ $PREP_IODEPTH =~ ^[1-9][0-9]*$ ]] || die "PREP_IODEPTH must be a positive number, got '$PREP_IODEPTH'"
[[ $CLEANUP_PAR =~ ^[1-9][0-9]*$ ]] || die "CLEANUP_PAR must be a positive number, got '$CLEANUP_PAR'"
case "$MIX_CLEANUP" in 0|1) ;; *) die "MIX_CLEANUP must be 0 or 1, got '$MIX_CLEANUP'" ;; esac
for v in WARMUP REPEATS STEADY_COV STEADY_DRIFT; do [ "${!v}" -ge 0 ] 2>/dev/null || die "$v must be a whole number >= 0, got '${!v}'"; done
[ "$REPEATS" -ge 1 ] || die "REPEATS must be >= 1"
[[ $NET_MAX_PCT =~ ^[0-9]+$ ]] && [ "$NET_MAX_PCT" -ge 1 ] && [ "$NET_MAX_PCT" -le 100 ] || die "NET_MAX_PCT must be a whole percent 1..100, got '$NET_MAX_PCT'"
[ -z "$NET_GBPS" ] || [[ $NET_GBPS =~ ^[0-9]+([.][0-9]+)?$ ]] || die "NET_GBPS must be a number of Gbit/s (e.g. 25), got '$NET_GBPS'"
[[ $SKEW_MAX_PCT =~ ^[0-9]+$ ]] && [ "$SKEW_MAX_PCT" -ge 100 ] || die "SKEW_MAX_PCT must be a whole percent >= 100 (e.g. 125), got '$SKEW_MAX_PCT'"
[[ $LAT_PODS == all ]] || [[ $LAT_PODS =~ ^[1-9][0-9]*$ ]] || die "LAT_PODS must be a positive integer or 'all', got '$LAT_PODS'"
[[ $COOLDOWN =~ ^[0-9]+$ ]] || die "COOLDOWN must be a whole number of seconds >= 0, got '$COOLDOWN'"
if [ -n "$COOLDOWN_CMD" ] && [ "$COOLDOWN" -eq 0 ]; then
  die "COOLDOWN_CMD requires COOLDOWN > 0 (timeout in seconds)"
fi
case "$PRECOND" in none|fill|seq2x|steady) ;; *) die "PRECOND must be none, fill, seq2x or steady, got '$PRECOND'" ;; esac
if [ "$PRECOND" != fill ] && [ "$PROTO" != raw-block ] && [ "$PROTO" != xfs ]; then
  die "PRECOND=$PRECOND applies to raw-block and xfs only (not '$PROTO')"
fi
if ! [[ $PRECOND_BS =~ ^[0-9]+([.][0-9]+)?[kKmMgG]?[iI]?[bB]?$ ]] || [ "$(to_bytes "$PRECOND_BS")" -lt 512 ]; then
  die "PRECOND_BS must be a block size >= 512 bytes (e.g. 4k), got '$PRECOND_BS'"
fi
[[ $PRECOND_ROUND_S =~ ^[1-9][0-9]*$ ]] || die "PRECOND_ROUND_S must be a positive integer (seconds), got '$PRECOND_ROUND_S'"
[[ $PRECOND_MAX_ROUNDS =~ ^[1-9][0-9]*$ ]] || die "PRECOND_MAX_ROUNDS must be a positive integer, got '$PRECOND_MAX_ROUNDS'"
if [ "$PRECOND" = steady ] && [ "$PRECOND_MAX_ROUNDS" -lt 5 ]; then
  warn "PRECOND_MAX_ROUNDS=$PRECOND_MAX_ROUNDS is below 5; SNIA steady state needs a 5-round window and cannot be reached"
fi
if [ -z "$LIVE_INT" ]; then
  LIVE_INT=$(( DURATION * 1000 / 30 )); [ "$LIVE_INT" -ge 1000 ] || LIVE_INT=1000; [ "$LIVE_INT" -le 5000 ] || LIVE_INT=5000
fi
  return 0
}

# Record all parameters of this run (shared list also used by env.json; never includes literal secrets)
PARAM_KEYS=(
  PROTO TEST TNAME LAYOUT PROFILE NAMESPACE REL PODS THREADS IODEPTH BS BS_MIX READ_PCT DURATION
  FILES FILE_SIZE PVC_SIZE STORAGE_CLASS NFS_SERVER NFS_PATH NFS_STORAGE_CLASS NFS_VERS NCONNECT
  RSIZE WSIZE NFS_EXTRA_OPTS S3_ENDPOINT S3_REGION BUCKET_PREFIX BUCKETS OBJ_SIZE OBJECTS
  MIX_OBJECTS META_DIRS META_FILES EXTRA_ARGS SPREAD CPU CPU_LIMIT MEMORY
  PODS_PER_NODE TOLERATE_ALL NODE_SELECTOR LAT_READ LAT_WRITE TPUT_LAT_FACTOR DATASET_SIZE IOPS_COVER_MIN
  DATASET_PODS DEV_SIZE STORAGE_CACHE CACHE_FACTOR BLOCKVARPCT DETACH AIO RANGE_BS START_DELAY
  OBJ_CLASS PGD_OBJECTS PGD_PHASES MATRIX_ID MATRIX_SEQ MATRIX_MODE MATRIX_DELETE MATRIX_SEED MATRIX_LARGE MATRIX_SMALL
  WARMUP COOLDOWN COOLDOWN_CMD_SET REST PRECOND PRECOND_BS PRECOND_ROUND_S PRECOND_MAX_ROUNDS
  REPEATS REPEAT_ID REPEAT_IDX STEADY_COV STEADY_DRIFT SKEW_MAX_PCT LIVE_INT WRITE_MODE FRESH_CLEANUP MIX_CLEANUP MIX_MODE MIX_TREE_MAX PREP_IODEPTH CLEANUP_PAR
  NET_GBPS NET_MAX_PCT NET_IFACE FIND_REFINE SWEEP_PODS_PER_NODE CURVE_PCTS LAT_PODS
)

write_params_env() {
# COOLDOWN_CMD may carry credentials (curl -u, tokens): the results only record that one was set, never the text
COOLDOWN_CMD_SET=""
if [ -n "$COOLDOWN_CMD" ]; then COOLDOWN_CMD_SET=1; fi
if [ "$PLAN" != 1 ]; then
  {
    echo "# $PROTO $TEST-$TNAME  ($RUN_ID)"
    for v in "${PARAM_KEYS[@]}"; do
      if [ -n "${!v:-}" ]; then printf '%s=%q\n' "$v" "${!v}"; fi
    done
  } > "$RUN_DIR/params.env"
fi
  return 0
}
