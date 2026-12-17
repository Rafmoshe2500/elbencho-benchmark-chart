#!/usr/bin/env bash
# elbencho benchmark runner.
#   usage: run.sh <protocol> <test-id> [KEY=VALUE ...]
#   protocol: nfs | xfs | raw-block | s3
#   test-id:  01..17 (see benchmarks/README.md)
# All tunables can be given as KEY=VALUE arguments or as environment variables.
set -euo pipefail

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPO_DIR=$(cd "$BENCH_DIR/.." && pwd)

log()  { if [ "${PLAN_QUIET_LOG:-0}" = 1 ]; then return 0; fi; printf '\033[1;34m[bench]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[bench] WARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[bench] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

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

# Result groups of one run from summary.csv, one line per group (tab separated, "-" = no value):
#   1 group  2 ops/s  3 MiB/s  4 wr_avg_ms  5 wr_p99_ms  6 rd_avg_ms  7 rd_p99_ms  8 client_cpu_pct
#   9 pods  10 threads  11 iodepth  12 block  13 nconnect  14 dataset
# A group is a measured phase; the two halves of an S3 mix (mix-read + mix-write) are one group "mix".
# Reads and writes keep separate latencies, because they have separate targets.
#   15 ops_cov_pct (spread between repeats, "-" = one run)  16 runs  17 steady (ok | unsteady | -)  18 ops_min  19 ops_max
#   20 net_pct (busiest node, % of NET_GBPS, "-" = unknown)  21 net_gbps (busiest node)
# run_rows <run_dir>            one run
# run_rows repeat_id=<id>       all repeats of a test: median of every value over the runs (CPU: the highest)
run_rows() {
  [ -f "$RESULTS_DIR/summary.csv" ] || return 0
  local col=run_dir val=$1
  [[ $1 == repeat_id=* ]] && { col=repeat_id; val=${1#repeat_id=}; }
  awk -F, -v col="$col" -v val="$val" '
    function mx(a, k, v) { if (v != "" && (!(k in a) || v+0 > a[k]+0)) a[k]=v+0 }
    function med(a, g,   n, i, j, t, x) { n=0; for (i=1;i<=nr[g];i++) { k=g SUBSEP i; if (k in a) x[++n]=a[k]+0 }
      if (!n) return ""; for (i=2;i<=n;i++) { t=x[i]; for (j=i-1;j>=1 && x[j]>t;j--) x[j+1]=x[j]; x[j+1]=t }
      return (n%2) ? x[(n+1)/2] : (x[n/2]+x[n/2+1])/2 }
    function ms(v) { return (v=="") ? "-" : sprintf("%.2f", v/1000) }
    NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
    $(h[col])==val && $(h["phase"]) !~ /^(prepare|precond|mkbucket)/ {
      g=$(h["phase"]); mix=(g ~ /^mix-(read|write)$/); if (mix) g="mix"
      if (!(g in nr)) { order[++n]=g; nr[g]=0 }
      d=$(h["run_dir"]); if (!((g, d) in ri)) { ri[g, d]=++nr[g]; if (mix) thr[g]=0 }
      k=g SUBSEP ri[g, d]
      ops[k]+=$(h["total_iops"]); mib[k]+=$(h["mib_s"])+$(h["read_mib_s"])
      op=$(h["operation"])
      if (op ~ /^(READ|STAT|LISTOBJ)/) { mx(ra, k, $(h["lat_avg_us"])); mx(rp, k, $(h["p99_us"])) }
      else { mx(wa, k, $(h["lat_avg_us"])); mx(wp, k, $(h["p99_us"]))
             mx(ra, k, $(h["read_lat_avg_us"])); mx(rp, k, $(h["read_p99_us"])) }   # rwmix: read half
      c=$(h["client_cpu_pct"]); if (c!="" && c+0>=cpu[g]+0) cpu[g]=c
      x=$(h["net_pct"]); if (x!="" && x!="-" && x+0>=net[g]+0) net[g]=x
      x=$(h["net_gbps_node"]); if (x!="" && x!="-" && x+0>=ngb[g]+0) ngb[g]=x
      s=$(h["steady"]); if (s=="unsteady") st[g]="unsteady"; else if (s=="ok" && st[g]=="") st[g]="ok"
      thr[g]=(mix ? thr[g]+$(h["threads"]) : $(h["threads"])); qd[g]=$(h["iodepth"]); bs[g]=$(h["block"])
      pods[g]=$(h["pods"]); nc[g]=$(h["nconnect"]); ds[g]=$(h["dataset_gib"])
    }
    END { for (i=1;i<=n;i++) { g=order[i]; m=med(ops, g); lo=""; hi=""; sum=0; sq=0
      for (j=1;j<=nr[g];j++) { v=ops[g SUBSEP j]+0; sum+=v; sq+=v*v; if (lo=="" || v<lo) lo=v; if (hi=="" || v>hi) hi=v }
      cv="-"; if (nr[g]>1 && sum>0) { av=sum/nr[g]; var=sq/nr[g]-av*av; if (var<0) var=0; cv=sprintf("%.1f", 100*sqrt(var*nr[g]/(nr[g]-1))/av) }
      printf "%s\t%.0f\t%.0f\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%.0f\t%.0f\t%s\t%s\n", g, m, med(mib, g), ms(med(wa,g)), ms(med(wp,g)), ms(med(ra,g)), ms(med(rp,g)),
        (cpu[g]==""?"-":cpu[g]), pods[g], thr[g], qd[g], bs[g], (nc[g]==""?"-":nc[g]), (ds[g]==""?"-":ds[g]"G"), cv, nr[g], (st[g]==""?"-":st[g]), lo, hi,
        (net[g]==""?"-":net[g]), (ngb[g]==""?"-":ngb[g]) } }' "$RESULTS_DIR/summary.csv"
}
# Latency targets of a test in ms: "rd_avg rd_p99 wr_avg wr_p99" ("-" = none), from LAT_READ / LAT_WRITE
# ("avg/p99", e.g. 2/5; "-/5" = only p99, "2" = only avg, empty = no target). Large-block tests (throughput 03/04
# and the 256k-1m mix 07) get TPUT_LAT_FACTOR x the targets: one 1 MiB IO takes longer than a 4k IO.
targets() {
  local f=1; case "$1" in 03|04|07) f=${TPUT_LAT_FACTOR:-1} ;; esac
  awk -v f="$f" -v r="${LAT_READ:-}" -v w="${LAT_WRITE:-}" '
    function t(v) { return (v=="" || v=="-") ? "-" : v*f }
    BEGIN { split(r, a, "/"); split(w, b, "/"); print t(a[1]), t(a[2]), t(b[1]), t(b[2]) }'
}
has_targets() { [ -n "${LAT_READ:-}${LAT_WRITE:-}" ]; }
# verdict <test> <wr_avg> <wr_p99> <rd_avg> <rd_p99> <client_cpu_pct>
#   client = the load generators were the limit, slo = a latency target was missed, ok
verdict() {   # ... [net_pct]: net = the client network was the limit
  # shellcheck disable=SC2046
  awk -v wa="$2" -v wp="$3" -v ra="$4" -v rp="$5" -v c="$6" -v nt="${7:-}" -v nm="${NET_MAX_PCT:-80}" -v cm="${CLIENT_CPU_MAX:-80}" -v t="$(targets "$1")" '
    function over(v, lim) { return (v!="-" && v!="" && lim!="-" && v+0 > lim+0) }
    BEGIN { split(t, m, " ")
    if (c!="-" && c!="" && c+0>=cm+0) print "client"
    else if (nt!="-" && nt!="" && nt+0>=nm+0) print "net"
    else if (over(ra,m[1]) || over(rp,m[2]) || over(wa,m[3]) || over(wp,m[4])) print "slo"
    else print "ok" }'
}
slo_text() {   # slo_text <test>
  has_targets || { echo "no latency target set (LAT_READ / LAT_WRITE = avg/p99 in ms)"; return; }
  # shellcheck disable=SC2046
  set -- $(targets "$1") "$1"
  local r="" w=""
  [ "$1" != - ] && r="avg <= $1"; [ "$2" != - ] && r="${r:+$r, }p99 <= $2"
  [ "$3" != - ] && w="avg <= $3"; [ "$4" != - ] && w="${w:+$w, }p99 <= $4"
  echo "read ${r:-no target}; write ${w:-no target} (ms)"
}

# shellcheck source=benchmarks/lib/help.sh
source "$BENCH_DIR/lib/help.sh"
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
# shellcheck source=benchmarks/lib/profile.sh
source "$BENCH_DIR/lib/profile.sh"
load_profile run
: "${PLAN:=0}"
if [ -n "${MATRIX_PLAN:-}" ]; then
  case "$MATRIX_PLAN" in 0|1) ;; *) die "MATRIX_PLAN must be 0 or 1, got '$MATRIX_PLAN'" ;; esac
  if [ "$MATRIX_PLAN" = 1 ]; then PLAN=1; PLAN_VIA_MATRIX=1; fi
fi
case "$PLAN" in 0|1) ;; *) die "PLAN must be 0 or 1, got '$PLAN'" ;; esac
# shellcheck source=benchmarks/lib/plan.sh
source "$BENCH_DIR/lib/plan.sh"
USER_THREADS=${THREADS:-}; USER_BS=${BS:-}; USER_IODEPTH=${IODEPTH:-}; USER_DURATION=${DURATION:-}
if [ "$PLAN" != 1 ]; then
  command -v kubectl >/dev/null || die "kubectl not found"
  command -v helm >/dev/null || die "helm not found"
fi

# ---------------------------------------------------------------- defaults ---
# Global defaults (protocol profile and per-test defaults come on top; KEY=VALUE always wins).
: "${NAMESPACE:=elbencho-bench}"
: "${RELEASE_PREFIX:=eb}"
: "${CHART:=$REPO_DIR/charts/elbencho}"
: "${IMAGE_REPO:=}"            # default: chart default (rafmoshe2500/elbencho, see ../Dockerfile)
: "${IMAGE_TAG:=}"             # default: chart default (v<appVersion>)
[ "$TEST" = 17 ] && : "${PODS:=auto}"   # find-max: load generators on every node unless told otherwise
: "${PODS:=2}"                 # number of elbencho daemons (load generators); auto = PODS_PER_NODE on every node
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
: "${AIO:=auto}"              # async IO (libaio, used when IODEPTH > 1) on nfs/xfs/raw-block:
                               #   auto   = check once in a pod; if the cluster blocks it (seccomp), emulate it
                               #   emulate= never use libaio: THREADS x IODEPTH threads with IODEPTH=1
                               #   native = no check, no fallback (fails if libaio is blocked)
: "${AIO_MAX_THREADS:=1024}"   # cap for the emulated thread count
: "${RECONNECT_TIMEOUT:=3600}" # give up after this many seconds without a working connection
: "${START_DELAY:=auto}"       # two runs at once (S3 05-07, test 14 CKPT_MODE=async): seconds until their common
                               # start. auto = time their setup with a dry run first (see eb_pair)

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
  [ "$DURATION" -ge 1 ] 2>/dev/null || die "DURATION must be seconds >= 1, got '$DURATION'"
fi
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

if [ "$TEST" = 18 ]; then
  : "${MATRIX_PODS:=1 4 16 64 256 1024}"
  : "${MATRIX_THREADS:=1 2 4 8 16 32}"
  : "${MATRIX_SIZES:=large small}"
  : "${CONTINUE:=1}"             # 1 = go on with the next cell after a failed one (its rows say "failed")
  if [ "$PLAN" != 1 ]; then mkdir -p "$RESULTS_DIR"; fi
  if [ -n "${MATRIX_RESUME:-}" ]; then
    MATRIX_ID=$(basename "${MATRIX_RESUME%.csv}")
    [ -f "$RESULTS_DIR/$MATRIX_ID.csv" ] && [ -f "$RESULTS_DIR/$MATRIX_ID.grid" ] || die "MATRIX_RESUME: $RESULTS_DIR/$MATRIX_ID.csv / .grid not found"
    # shellcheck disable=SC1090
    source "$RESULTS_DIR/$MATRIX_ID.grid"   # the grid of the first run: the test numbers depend on it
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
      PODS="$first_p" THREADS="$first_t" OBJ_CLASS="$first_s" MATRIX_ID="$MATRIX_ID" PGD_PHASES="$first_phases" KEEP=1
    if [ "$ncell" -gt 1 ]; then
      echo "... plus $((ncell - 1)) more cell(s) listed in the matrix table above"
    fi
    if [ "$MATRIX_DELETE" = end ]; then
      echo "... followed by Pass 2: DELETE for all $ncell cell(s) in reverse pod order: $rev_pods"
    fi
    if [ "${KEEP:-1}" != 1 ] && [ "${PLAN_CHILD:-0}" != 1 ]; then
      echo "[cleanup] KEEP=0: would remove release $RELEASE_PREFIX-s3"
    fi
    if [ "$MATRIX_MODE" = time ]; then
      mmin=$(( ncell * 2 * (DURATION + mw) ))
      mmax=$(( ncell * (3 * DURATION + 2 * mw) ))
      echo "Estimated total time: $(plan_fmt_est "$mmin" "$mmax" "prepare,mkbucket-matrix")"
      plan_emit_time 0 0 "$mmin" "$mmax" "prepare,mkbucket-matrix" ""
    else
      echo "Estimated total time: $(plan_fmt_est 0 0 "mkbucket-matrix,put,get,delete")"
      plan_emit_time 0 0 0 0 "mkbucket-matrix" "put,get,delete"
    fi
    if [ "${PLAN_VIA_MATRIX:-0}" = 1 ]; then
      log "MATRIX_PLAN=1 (alias for PLAN=1): plan only, nothing was run"
    else
      log "PLAN=1: plan only, nothing was run"
    fi
    exit 0
  fi
  nfail=0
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
        MATRIX_SEQ="$base" PGD_PHASES=all KEEP=1 || rc=$?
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
        MATRIX_SEQ="$base" PGD_PHASES=put-get KEEP=1 || rc=$?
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
          MATRIX_SEQ="$base" PGD_PHASES=delete KEEP=1 || rc=$?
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
fi
: "${DURATION:=300}"           # seconds per timed phase (5 min: past write caches, steadier numbers)
[[ $TEST == 18 || $TEST == pgd ]] && : "${WARMUP:=0}"
: "${WARMUP:=30}"
case "$WRITE_MODE" in overwrite|fresh) ;; *) die "WRITE_MODE must be overwrite or fresh, got '$WRITE_MODE'" ;; esac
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
if [ -z "$LIVE_INT" ]; then
  LIVE_INT=$(( DURATION * 1000 / 30 )); [ "$LIVE_INT" -ge 1000 ] || LIVE_INT=1000; [ "$LIVE_INT" -le 5000 ] || LIVE_INT=5000
fi

# ------------------------------------------------------------- repeats ---
# REPEATS=N (tests 01-11, 16): the whole test runs N times (the dataset is prepared once, the markers skip it
# afterwards). Every run is a normal run with its own folder; they share REPEAT_ID. The spread between the runs
# (CoV) says how far a single number can be trusted. Sweeps (12/17) pass REPEATS to every step.
if [ "$REPEATS" -gt 1 ] && [ -z "${REPEAT_IDX:-}" ] && ! [[ $TEST =~ ^(0[1-9]|1[0-27]|16)$ ]]; then
  warn "REPEATS=$REPEATS applies to tests 01-11, 16 and the sweeps 12/17 (test 19: one run per load) - test $TEST runs once"
fi
if [ "$REPEATS" -gt 1 ] && [ -z "${REPEAT_IDX:-}" ] && [[ $TEST =~ ^(0[1-9]|1[0-16])$ ]]; then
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
fi

# ------------------------------------------------------- sweeps (12, 17) ---
# 12: sweep over pods / threads / iodepth / nconnect / dataset size (any combination, every step runs),
# 17: find-max = load ladder (S3: THREADS, files/block: IODEPTH) that stops at the latency target,
#     when the result stops growing, or when the load generators themselves are the limit.
if [ "$TEST" = 12 ] || [ "$TEST" = 17 ]; then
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
fi

# ------------------------------------------------- latency curve (19) ---
# elbencho is a closed loop: every thread sends the next request when the last one is answered. At full load that
# measures the maximum, but the latency it reports is the latency AT that maximum, with every request queued behind
# the others - and a storage system runs far below it. Test 19 measures the latency at fixed shares of the maximum:
# first the unlimited run (100 %), then the same pods / threads / iodepth with every thread rate-limited
# (--limitread / --limitwrite, bytes/s per thread) to CURVE_PCTS % of the measured rate. Below saturation the
# requests no longer queue behind each other: the result is the service latency vs. utilisation curve - flat at low
# load, then the "knee" where it climbs. Limits of the method: every thread is still a closed loop (one request in
# flight at IODEPTH=1), so during a storage stall it waits and sends nothing - the requests that would have arrived
# meanwhile are not measured (coordinated omission is reduced at low load, not removed), and the paced, even
# arrivals queue less than real bursty traffic. Read it as a lower bound of the latency at that load.
if [ "$TEST" = 19 ]; then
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
fi

# --------------------------------------------------------------- run setup ---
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

# ------------------------------------------- PODS=auto / CPU=auto (per node) ---
# PODS=auto: PODS_PER_NODE daemons on every Ready, schedulable node (NODE_SELECTOR narrows the set).
# CPU=auto : CPU_SHARE % of the free CPU (allocatable - requests of the other pods) of the weakest of
#            these nodes, divided between the daemons of a node, in whole cores.
ONE_NODE=0   # all daemons share one RWO volume -> one node
[ "$FAMILY" != s3 ] && [ "$LAYOUT" = single ] && [ "${ACCESS_MODE:-ReadWriteOnce}" = ReadWriteOnce ] && [ "$PROTO" != nfs ] && ONE_NODE=1
resolve_auto() {
  [ -n "$TOLERATE_ALL" ] || { [ "$PODS" = auto ] && TOLERATE_ALL=1 || TOLERATE_ALL=0; }
  [ "$PODS" = auto ] && [ -z "$CPU" ] && CPU=auto
  [ "$CPU" = none ] && CPU=""
  if [ "$PODS" != auto ] && [ "$CPU" != auto ]; then
    [ "$PODS" -ge 1 ] 2>/dev/null || die "PODS must be a number or 'auto', got '$PODS'"
    return 0
  fi
  local sel=() nodes count
  command -v kubectl >/dev/null || die "PODS=auto / CPU=auto need kubectl (kubectl get nodes) - set PODS and CPU by hand"
  [ -n "$NODE_SELECTOR" ] && sel=(-l "$NODE_SELECTOR")
  local rtmo=()
  if [ "${PLAN:-0}" = 1 ]; then rtmo=(--request-timeout=15s); fi
  # name, unschedulable, taint effects, allocatable cpu, Ready
  nodes=$(kubectl get nodes ${rtmo[@]+"${rtmo[@]}"} ${sel[@]+"${sel[@]}"} --no-headers -o 'custom-columns=N:.metadata.name,U:.spec.unschedulable,T:.spec.taints[*].effect,C:.status.allocatable.cpu,R:.status.conditions[?(@.type=="Ready")].status') \
    || die "PODS=auto / CPU=auto need permission to list nodes (kubectl get nodes) - set PODS and CPU by hand"
  nodes=$(printf '%s\n' "$nodes" | awk -v tol="$TOLERATE_ALL" '$2!="true" && $5=="True" && (tol==1 || $3 !~ /NoSchedule|NoExecute/) { print $1, $4 }')
  count=$(printf '%s\n' "$nodes" | grep -c . || true)
  [ "$count" -ge 1 ] || die "no Ready, schedulable node found${NODE_SELECTOR:+ for NODE_SELECTOR=$NODE_SELECTOR}$([ "$TOLERATE_ALL" = 1 ] || echo ' (tainted nodes are skipped: TOLERATE_ALL=1 includes them)')"
  local per_node=$PODS_PER_NODE
  if [ "$PODS" = auto ]; then
    if [ "$ONE_NODE" = 1 ]; then
      PODS=2; per_node=2
      warn "PODS=auto: test $TEST shares one ReadWriteOnce volume, so all daemons run on ONE node - using PODS=2"
    else
      PODS=$(( count * PODS_PER_NODE ))
      if [ "$PODS_PER_NODE" = 1 ]; then SPREAD=required; else SPREAD=even; fi
      log "PODS=auto: $count nodes x $PODS_PER_NODE = $PODS daemons (spread: $SPREAD$([ "$TOLERATE_ALL" = 1 ] && echo ', all taints tolerated'))"
    fi
  else
    [ "$PODS" -ge 1 ] 2>/dev/null || die "PODS must be a number or 'auto', got '$PODS'"
    if [ "$ONE_NODE" = 1 ]; then per_node=$PODS; else per_node=$(( (PODS + count - 1) / count )); fi
  fi
  if [ "$CPU" = auto ]; then
    local used milli
    # node, namespace, release, cpu requests of the containers; finished pods do not count
    used=$(kubectl get pods -A ${rtmo[@]+"${rtmo[@]}"} --no-headers --field-selector=status.phase!=Succeeded,status.phase!=Failed \
             -o 'custom-columns=N:.spec.nodeName,NS:.metadata.namespace,I:.metadata.labels.app\.kubernetes\.io/instance,C:.spec.containers[*].resources.requests.cpu' 2>/dev/null) \
      || { used=""; warn "CPU=auto: cannot list the pods of all namespaces - using the allocatable CPU of the nodes (other workloads are not subtracted)"; }
    milli=$(printf '%s\n' "$used" | awk -v nodes="$nodes" -v ns="$NAMESPACE" -v rel="$REL" -v share="$CPU_SHARE" -v ppn="$per_node" '
      function m(v) { if (v=="" || v ~ /none/) return 0; return (v ~ /m$/) ? v+0 : v*1000 }
      BEGIN { n=split(nodes, l, "\n"); for (i=1;i<=n;i++) { split(l[i], f, " "); if (f[1]!="") free[f[1]]=m(f[2]) } }
      ($1 in free) && !($2==ns && $3==rel) { k=split($4, c, ","); for (i=1;i<=k;i++) free[$1]-=m(c[i]) }
      END { min=-1; for (x in free) if (min<0 || free[x]<min) min=free[x]; if (min<0) min=0
            printf "%d\n", min*share/100/ppn }')
    if [ "$milli" -ge 1000 ]; then CPU=$(( milli / 1000 ))
    elif [ "$milli" -ge 100 ]; then CPU="${milli}m"
    else die "CPU=auto: the weakest node has no free CPU for $per_node daemon(s) - free some CPU, use NODE_SELECTOR, or set CPU by hand"; fi
    log "CPU=auto: $CPU per daemon (${CPU_SHARE}% of the free CPU of the weakest node, $per_node daemon(s) per node)"
  fi
}
resolve_auto
if [ "$LAT_PODS" = all ]; then
  LAT_EFF_PODS=$PODS
elif [ "$LAT_PODS" -gt "$PODS" ]; then
  if [ "$TEST" = 10 ]; then
    warn "LAT_PODS=$LAT_PODS exceeds PODS=$PODS - using all $PODS daemon(s)"
  fi
  LAT_EFF_PODS=$PODS
else
  LAT_EFF_PODS=$LAT_PODS
fi
if [ "$LAT_EFF_PODS" -lt "$PODS" ]; then
  LAT_HOSTS="ELBENCHO_HOSTS:$LAT_EFF_PODS"
else
  LAT_HOSTS="ELBENCHO_HOSTS"
fi
lat_log() {
  if [ "$LAT_PODS" = all ]; then
    log "test 10 (latency): using all $PODS daemon(s) (LAT_PODS=all)"
  elif [ "$LAT_EFF_PODS" -lt "$PODS" ]; then
    log "test 10 (latency): using the first $LAT_EFF_PODS of $PODS daemon(s) (LAT_PODS=$LAT_PODS; set LAT_PODS=all for all daemons)"
  else
    log "test 10 (latency): using $LAT_EFF_PODS daemon(s) (LAT_PODS=$LAT_PODS)"
  fi
}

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
size_dataset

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
case "$SPREAD" in preferred|required|even|none) ;; *) die "SPREAD must be preferred | required | even | none" ;; esac

# Record all parameters of this run (shared list also used by env.json; never includes literal secrets)
PARAM_KEYS=(
  PROTO TEST TNAME LAYOUT PROFILE NAMESPACE REL PODS THREADS IODEPTH BS BS_MIX READ_PCT DURATION
  FILES FILE_SIZE PVC_SIZE STORAGE_CLASS NFS_SERVER NFS_PATH NFS_STORAGE_CLASS NFS_VERS NCONNECT
  RSIZE WSIZE NFS_EXTRA_OPTS S3_ENDPOINT S3_REGION BUCKET_PREFIX BUCKETS OBJ_SIZE OBJECTS
  MIX_OBJECTS META_DIRS META_FILES EXTRA_ARGS SPREAD CPU CPU_LIMIT MEMORY
  PODS_PER_NODE TOLERATE_ALL NODE_SELECTOR LAT_READ LAT_WRITE TPUT_LAT_FACTOR DATASET_SIZE IOPS_COVER_MIN
  DATASET_PODS DEV_SIZE STORAGE_CACHE CACHE_FACTOR BLOCKVARPCT DETACH AIO RANGE_BS START_DELAY
  OBJ_CLASS PGD_OBJECTS PGD_PHASES MATRIX_ID MATRIX_SEQ MATRIX_MODE MATRIX_DELETE MATRIX_SEED MATRIX_LARGE MATRIX_SMALL
  WARMUP COOLDOWN COOLDOWN_CMD PRECOND PRECOND_BS PRECOND_ROUND_S PRECOND_MAX_ROUNDS
  REPEATS REPEAT_ID REPEAT_IDX STEADY_COV STEADY_DRIFT SKEW_MAX_PCT LIVE_INT WRITE_MODE
  NET_GBPS NET_MAX_PCT NET_IFACE FIND_REFINE SWEEP_PODS_PER_NODE CURVE_PCTS LAT_PODS
)
if [ "$PLAN" != 1 ]; then
  {
    echo "# $PROTO $TEST-$TNAME  ($RUN_ID)"
    for v in "${PARAM_KEYS[@]}"; do
      if [ -n "${!v:-}" ]; then printf '%s=%q\n' "$v" "${!v}"; fi
    done
  } > "$RUN_DIR/params.env"
fi

# ------------------------------------------------------------ helm values ----
VALUES="$RUN_DIR/values.yaml"
res_yaml() {   # res_yaml <indent> <cpu> <memory>: cpu limit only with CPU_LIMIT=1, memory always request = limit
  local in=$1 c=$2 m=$3
  [ -n "$c$m" ] || { echo "$in{}"; return; }
  echo "${in}requests:"; [ -n "$c" ] && echo "$in  cpu: \"$c\""; [ -n "$m" ] && echo "$in  memory: \"$m\""
  if [ -n "$m" ] || { [ "$CPU_LIMIT" = 1 ] && [ -n "$c" ]; }; then
    echo "${in}limits:"; [ "$CPU_LIMIT" = 1 ] && [ -n "$c" ] && echo "$in  cpu: \"$c\""; [ -n "$m" ] && echo "$in  memory: \"$m\""
  fi
  return 0
}
render_values() {
  {
    echo "mode: service"
    echo "replicaCount: $PODS"
    echo "terminationGracePeriodSeconds: 5"
    [ -n "$IMAGE_REPO$IMAGE_TAG" ] && { echo "image:"; [ -n "$IMAGE_REPO" ] && echo "  repository: $IMAGE_REPO"; [ -n "$IMAGE_TAG" ] && echo "  tag: \"$IMAGE_TAG\""; }
    echo "serviceMode:"
    # 2 service instances: S3 mixes and async checkpoints run two coordinated elbencho runs at once
    echo "  instancesPerPod: $INSTANCES"
    echo "  controller: {enabled: true}"
    if [ -n "$CPU$MEMORY" ]; then
      # CPU is the request of the whole pod. The 2nd service instance is idle in most tests and then gets
      # nothing; in tests that load both instances the CPU is split between them.
      local c1=$CPU c2=""
      if [ "$INSTANCES" = 2 ]; then
        if [ "$BOTH_ACTIVE" = 1 ] && [ -n "$CPU" ]; then c1="$(( $(to_milli "$CPU") / 2 ))m"; c2=$c1
        elif [ "$CPU_LIMIT" = 1 ] && [ -n "$CPU" ]; then c2=100m; fi   # a Guaranteed pod needs limits on every container
        echo "  extraInstanceResources:"
        if [ -n "$c2" ] || [ "$BOTH_ACTIVE" = 1 ]; then res_yaml "    " "$c2" "$MEMORY"; else echo "    {}"; fi
      fi
      echo "resources:"
      res_yaml "  " "$c1" "$MEMORY"
    fi
    [ "$TOLERATE_ALL" = 1 ] && echo "tolerations: [{operator: Exists}]"
    [ -n "$NODE_SELECTOR" ] && { echo "nodeSelector:"; echo "  \"${NODE_SELECTOR%%=*}\": \"${NODE_SELECTOR#*=}\""; }
    local sel="{matchLabels: {app.kubernetes.io/name: elbencho, app.kubernetes.io/instance: $REL}}"
    if [ "$SPREAD" = even ] && [ "$ONE_NODE" != 1 ]; then
      # the same number of daemons on every node (taints are honored unless all are tolerated anyway)
      echo "topologySpreadConstraints:"
      echo "  - maxSkew: 1"
      echo "    topologyKey: kubernetes.io/hostname"
      echo "    whenUnsatisfiable: DoNotSchedule"
      [ "$TOLERATE_ALL" = 1 ] || echo "    nodeTaintsPolicy: Honor"
      echo "    labelSelector: $sel"
    fi
    echo "affinity:"
    if [ "$ONE_NODE" = 1 ]; then
      # one RWO volume shared by all daemons -> they must run on the same node
      echo "  podAffinity:"
      echo "    requiredDuringSchedulingIgnoredDuringExecution:"
      echo "      - {topologyKey: kubernetes.io/hostname, labelSelector: $sel}"
    elif [ "$SPREAD" = preferred ]; then
      echo "  podAntiAffinity:"
      echo "    preferredDuringSchedulingIgnoredDuringExecution:"
      echo "      - weight: 100"
      echo "        podAffinityTerm: {topologyKey: kubernetes.io/hostname, labelSelector: $sel}"
    elif [ "$SPREAD" = required ]; then
      echo "  podAntiAffinity:"
      echo "    requiredDuringSchedulingIgnoredDuringExecution:"
      echo "      - {topologyKey: kubernetes.io/hostname, labelSelector: $sel}"
    else
      echo "  {}"
    fi
    profile_values      # protocol specific part (profile.env)
  } > "$VALUES"
}

# ------------------------------------------------------------- deployment ---
# Why pods do not come up: pod states and the latest warning events (SCC/PodSecurity "forbidden" errors are
# events of the StatefulSet, scheduling and image problems are events of the pods).
deploy_diag() {
  echo "--- pods of $REL:" >&2
  $K get pods -l app.kubernetes.io/instance="$REL" >&2 || true
  echo "--- latest warning events of $REL:" >&2
  $K get events --field-selector type=Warning --sort-by=.lastTimestamp -o go-template='{{range .items}}{{.involvedObject.kind}}/{{.involvedObject.name}} {{.reason}}: {{.message}}{{"\n"}}{{end}}' 2>/dev/null \
    | grep -F "$FULL" | tail -6 >&2 || true
}

# A StatefulSet replaces its pods ONE AT A TIME after a pod-template change (new HELM_ARGS, CPU, NCONNECT...),
# even with podManagementPolicy Parallel, and stops at the first pod that does not become ready. Here all daemons
# are restarted at once instead (they hold no state), so a change costs seconds, not minutes.
restart_daemons_at_once() {
  local i gen obs cur upd
  for i in $(seq 1 30); do   # wait until the controller has seen the new spec
    gen=$($K get "statefulset/$FULL" -o jsonpath='{.metadata.generation}' 2>/dev/null || true)
    obs=$($K get "statefulset/$FULL" -o jsonpath='{.status.observedGeneration}' 2>/dev/null || true)
    [ -n "$gen" ] && [ "$gen" = "$obs" ] && break; sleep 1
  done
  cur=$($K get "statefulset/$FULL" -o jsonpath='{.status.currentRevision}' 2>/dev/null || true)
  upd=$($K get "statefulset/$FULL" -o jsonpath='{.status.updateRevision}' 2>/dev/null || true)
  if [ -n "$cur" ] && [ "$cur" != "$upd" ]; then
    log "pod settings changed: restarting all $PODS daemons at once"
    $K delete pod -l "app.kubernetes.io/name=elbencho,app.kubernetes.io/instance=$REL" --wait=false >/dev/null
  fi
}

# Every elbencho service must answer the controller pod, which runs all elbencho commands. elbencho itself waits
# only 5 s and names just the first host it cannot reach. This probe asks every daemon port (1611, and 1612 for
# a second instance) for "GET /status" from the controller pod, all in parallel, and sorts the failures by
# cause. A pod is "Ready" when the kubelet on its OWN node reaches the port, so ready-but-unreachable means
# the network between the controller and that pod blocks it.
HOST_PROBE='k=0; for h in ${ELBENCHO_HOSTS//,/ } ${ELBENCHO_HOSTS_2//,/ }; do
  k=$((k + 1)); [ $((k % 128)) = 0 ] && wait   # at most 128 probes at once (process limit of the pod)
  ( n=${h%:*}; p=${h##*:}
    r=$(timeout 5 bash -c "exec 3<>/dev/tcp/$n/$p && printf \"GET /status HTTP/1.0\r\n\r\n\" >&3 && head -c 12 <&3" 2>&1); rc=$?
    case "$r" in
      "HTTP/1."?" 200") s=ok ;;
      *"not known"*|*"name resolution"*|*"Unknown host"*) s=dns ;;
      *refused*) s=refused ;;
      *"No route"*|*unreachable*) s=noroute ;;
      *) if [ $rc = 124 ]; then s=timeout; else s=other; fi ;;
    esac
    echo "$h $s $(echo $r | tr -d "\r" | head -c 120)" ) &
done; wait'
check_hosts() {
  local out bad n nbad pod port base c info ctl_node
  out=$(ctl "$HOST_PROBE" 2>/dev/null | sort) || true
  [ -n "$out" ] || { warn "could not run the reachability check in the controller pod"; return 0; }
  n=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  bad=$(printf '%s\n' "$out" | awk '$2 != "ok"')
  if [ -z "$bad" ]; then log "all $n elbencho services answer the controller pod"; return 0; fi
  nbad=$(printf '%s\n' "$bad" | wc -l | tr -d ' ')
  base=$(printf '%s\n' "$out" | awk '{p=$1; sub(/.*:/,"",p); if (m=="" || p+0<m) m=p+0} END{print m}')   # 1st instance
  ctl_node=$($K get pod -l "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=controller" \
    -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)
  {
    echo "--- $nbad of $n elbencho services do not answer the controller pod (node ${ctl_node:-?}):"
    printf '%-46s %-9s %-24s %-16s %s\n' SERVICE PROBLEM NODE POD-IP "CONTAINER (ready, restarts, last exit)"
    while read -r h s _; do
      pod=${h%%.*}; port=${h##*:}; c=elbencho   # containers: elbencho, elbencho-2 (port + 1)
      [ "$port" != "$base" ] && c="elbencho-$((port - base + 1))"
      info=$($K get pod "$pod" -o jsonpath="{.spec.nodeName} {.status.podIP} {range .status.containerStatuses[?(@.name=='$c')]}$c ready={.ready} restarts={.restartCount} {.lastState.terminated.reason}{end}" 2>/dev/null) \
        || info="- - (pod $pod does not exist)"
      # shellcheck disable=SC2086
      set -- $info
      printf '%-46s %-9s %-24s %-16s %s\n' "$h" "$s" "${1:--}" "${2:--}" "${*:3}"
    done <<< "$bad"
    echo "--- what the PROBLEM means:"
    printf '%s\n' "$bad" | awk '{print $2}' | sort -u | while read -r s; do case $s in
      dns)     echo "  dns      the name does not resolve: the pod does not exist (PODS changed, a stale controller pod) or cluster DNS fails" ;;
      refused) echo "  refused  the pod is reachable, but nothing listens on the port: the elbencho container is (re)starting or crashed - see restarts / last exit (OOMKilled: raise MEMORY)" ;;
      timeout) echo "  timeout  no answer within 5 s: packets are dropped - a NetworkPolicy in namespace $NAMESPACE, or a firewall between the controller's node and that node (compare the NODE column)" ;;
      noroute) echo "  noroute  no route to the pod IP: the pod network between the nodes is broken for that node" ;;
      *)       echo "  other    see the message: $(printf '%s\n' "$bad" | awk '$2=="other"{$1=$2="";print;exit}')" ;;
    esac; done
    echo "  By hand: $K get networkpolicy ; $K get pods -o wide ; and in the controller pod:"
    echo "           timeout 5 bash -c 'exec 3<>/dev/tcp/<service>/1611' && echo open"
  } >&2
  die "$nbad of $n elbencho services are not reachable from the controller pod (see above)"
}

# xfs / raw-block: the volume size of a StatefulSet (volumeClaimTemplates) and of a PVC cannot shrink and in most
# cases not grow in place. Existing volumes of the same StorageClass that are large enough are reused as they are;
# otherwise the release and its volumes are removed and created again (the dataset is then prepared again).
pvc_reconcile() {
  [ "$FAMILY" != s3 ] && [ "$PROTO" != nfs ] || return 0
  if [ "${PLAN:-0}" = 1 ] && ! command -v kubectl >/dev/null 2>&1; then
    PLAN_PVC_NOTE="kubectl unavailable; not checked"
    return 0
  fi
  local cur sc tmo=()
  if [ "${PLAN:-0}" = 1 ]; then tmo=(--request-timeout=10s); fi
  if [ "$LAYOUT" = multi ]; then
    cur=$($K get "statefulset/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}' 2>/dev/null || true)
    sc=$($K get "statefulset/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.volumeClaimTemplates[0].spec.storageClassName}' 2>/dev/null || true)
  else
    cur=$($K get "pvc/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
    sc=$($K get "pvc/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
  fi
  if [ -z "$cur" ]; then
    if [ "${PLAN:-0}" = 1 ]; then
      PLAN_PVC_NOTE="new (no existing $([ "$LAYOUT" = multi ] && echo StatefulSet || echo PVC))"
    fi
    return 0
  fi
  if [ "$sc" = "$STORAGE_CLASS" ] && [ "$(to_bytes "$cur")" -ge "$(to_bytes "$PVC_SIZE")" ]; then
    if [ "${PLAN:-0}" = 1 ]; then
      if [ "$(to_bytes "$cur")" = "$(to_bytes "$PVC_SIZE")" ]; then
        PLAN_PVC_NOTE="reuse existing $cur on '$sc'"
      else
        PLAN_PVC_NOTE="reuse existing $cur on '$sc' (>= $PVC_SIZE)"
      fi
    else
      [ "$(to_bytes "$cur")" = "$(to_bytes "$PVC_SIZE")" ] || log "reusing the existing volumes of $cur (>= $PVC_SIZE)"
    fi
    PVC_SIZE=$cur; return 0
  fi
  if [ "${PLAN:-0}" = 1 ]; then
    PLAN_PVC_NOTE="WOULD RECREATE ($cur on '$sc' -> $PVC_SIZE on '$STORAGE_CLASS'; would remove $REL and its volumes)"
    PLAN_PVC_RECREATE=1
    return 0
  fi
  warn "the volumes change ($cur on '$sc' -> $PVC_SIZE on '$STORAGE_CLASS'): removing $REL and its volumes; the dataset is prepared again"
  "$BENCH_DIR/cleanup.sh" "$PROTO" "RELEASES=$REL" "NAMESPACE=$NAMESPACE" >/dev/null
}

deploy() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: deploy called during PLAN=1"; fi
  kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE" >/dev/null
  pvc_reconcile
  if declare -F profile_predeploy >/dev/null; then profile_predeploy; fi
  render_values
  log "deploying $REL ($PODS daemons, layout=$LAYOUT) in namespace $NAMESPACE"
  # no --wait: the readiness wait is done below, after the daemons have been restarted at once
  # shellcheck disable=SC2086
  helm upgrade --install "$REL" "$CHART" -n "$NAMESPACE" --create-namespace -f "$VALUES" \
       --timeout "$WAIT_TIMEOUT" $HELM_ARGS >> "$RUN_DIR/console.log" 2>&1 \
    || { tail -5 "$RUN_DIR/console.log" >&2; deploy_diag; die "helm deploy failed (see above)"; }
  restart_daemons_at_once
  $K rollout status "statefulset/$FULL" --timeout "$WAIT_TIMEOUT" >/dev/null 2>&1 \
    || { deploy_diag; die "the $PODS daemons did not become ready within $WAIT_TIMEOUT (see above)"; }
  $K rollout status "$CTL" --timeout "$WAIT_TIMEOUT" >/dev/null 2>&1 \
    || { deploy_diag; die "the controller pod did not become ready within $WAIT_TIMEOUT (see above)"; }
  check_hosts
  if [ "$FAMILY" = file ] && [ -n "${EXPECT_FS:-}" ]; then
    local fs; fs=$($K exec "$FULL-0" -c elbencho -- stat -f -c %T /data 2>/dev/null || true)
    [ "$fs" = "$EXPECT_FS" ] || warn "/data in the pods is '$fs', expected '$EXPECT_FS' - check the StorageClass!"
    log "filesystem under test: $fs"
  fi
  $K get pods -l "app.kubernetes.io/instance=$REL" -o wide >> "$RUN_DIR/console.log"
}

# ------------------------------------------------------- remote execution ---
ctl() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: ctl called during PLAN=1"; fi
  $K exec -i "$CTL" -- bash -c "$1"
}

S3_AUTH=""
if [ "$FAMILY" = s3 ]; then
  S3_AUTH='--s3endpoints "$AWS_ENDPOINT_URL" --s3key "$AWS_ACCESS_KEY_ID" --s3secret "$AWS_SECRET_ACCESS_KEY"'
  [ -n "${S3_REGION:-}" ] && S3_AUTH="$S3_AUTH --s3region \"\$AWS_REGION\""
fi
LIVE_FLAGS="--nolive"; [ "$LIVE" = 1 ] && LIVE_FLAGS="--live1n"
LAT_FLAGS=""; [ "$LAT" = 1 ] && LAT_FLAGS="--lat --latpercent --latpercent9s 2"

# eb <phase-name> <measured:0|1> <hosts-var> <elbencho args...>
# Measured phases also write a time series (<phase>.live: one aggregate row per LIVE_INT ms) for the steady-state
# check, and with several daemons the slowest / fastest daemon (--svcminmax) to make stragglers visible.
# Hosts specifier: VAR (all entries of $VAR in the controller) or VAR:N (first N comma-separated entries).
eb_hosts_arg() {
  case "$1" in
    *:*) printf '"$(printf '\''%%s\\n'\'' "$%s" | cut -d, -f1-%s)"' "${1%:*}" "${1##*:}" ;;
    *)   printf '"$%s"' "$1" ;;
  esac
}
eb_hosts_count() {
  case "$1" in
    *:*) echo "${1##*:}" ;;
    *)   echo "$PODS" ;;
  esac
}
eb_cmd() {
  local name=$1 measured=$2 hv=$3; shift 3
  local extra="--liveint $LIVE_INT"
  if [ "$measured" = 1 ]; then
    extra="$extra $LAT_FLAGS --livecsv $REMOTE_DIR/$name.live $EXTRA_ARGS"
    if [ "$(eb_hosts_count "$hv")" -gt 1 ] 2>/dev/null; then extra="$extra --svcminmax"; fi
  fi
  # data content of every write (prepare included): compressible/dedupable when BLOCKVARPCT < 100
  if [ -n "$BLOCKVARPCT" ] && [[ " $* " == *" -w "* ]]; then extra="$extra --blockvarpct $BLOCKVARPCT"; fi
  printf 'elbencho %s --hosts %s %s --label %q --csvfile %s/%s.csv --resfile %s/%s.txt %s %s' \
    "$S3_AUTH" "$(eb_hosts_arg "$hv")" "$LIVE_FLAGS" "$PROTO/$TEST-$TNAME/$name" "$REMOTE_DIR" "$name" "$REMOTE_DIR" "$name" \
    "$extra" "$(printf '%q ' "$@")"
}
# The command as it runs (LAT flags, EXTRA_ARGS, BLOCKVARPCT included), without the bookkeeping options
# (label, result files, live output). The S3 keys show as $ELBENCHO_S3 (names only, never values), so the
# line can be pasted as it is into the controller pod.
eb_show() {
  local c=$1 s3='$ELBENCHO_S3' sv val
  [ -n "$S3_AUTH" ] && c=${c/"$S3_AUTH"/$s3}
  c=${c/" $LIVE_FLAGS "/ }
  c=$(printf '%s\n' "$c" | sed -E 's/ --(label|csvfile|resfile|livecsv|liveint) [^ ]+//g; s/ --svcminmax//; s/(--s3secret)([ =])("[^"]*"|'\''[^'\'']*'\''|[^ ]+)/\1\2<REDACTED>/g; s/ +/ /g; s/ $//')
  for sv in S3_SECRET_KEY AWS_SECRET_ACCESS_KEY PROM_TOKEN; do
    val=${!sv:-}
    if [ "${#val}" -ge 4 ]; then c=${c//"$val"/<REDACTED>}; fi
  done
  printf '%s\n' "$c"
}
eb_record() {   # eb_record <phase-name> <shown-cmd>
  local name=$1 cmd=$2 cf="$RUN_DIR/commands.sh"
  if [ ! -f "$cf" ]; then
    {
      echo "#!/usr/bin/env bash"
      echo "# elbencho commands shown for $PROTO $TEST-$TNAME ($RUN_ID)"
      echo "# Run inside controller pod $CTL (with ELBENCHO_HOSTS and, for S3, ELBENCHO_S3 set)."
    } > "$cf"
    chmod +x "$cf" 2>/dev/null || true
  fi
  printf '# phase: %s (%s)\n%s\n' "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$cmd" >> "$cf"
}
# WARMUP: before a timed measured phase (--timelimit + --infloop), the same command runs WARMUP s unmeasured.
# The storage leaves its idle state (empty write cache, cold read cache, sleeping CPUs, a cold S3 connection pool)
# and the measured phase starts at full load. Its results are discarded.
eb_warmup() {
  local name=$1 hv=$3 x skip=0 rc=0; shift 3
  local a=()
  for x in "$@"; do
    if [ $skip = 1 ]; then a+=("$WARMUP"); skip=0; continue; fi
    [ "$x" = --timelimit ] && skip=1
    a+=("$x")
  done
  log "phase '$name': ${WARMUP}s warmup with the same load (not measured)"
  # EXTRA_ARGS too: a rate limit (test 19) or another option of the measured phase applies to its warmup as well
  ctl_run "$(eb_cmd "$name-warmup" 0 "$hv" "${a[@]}") $EXTRA_ARGS" >> "$RUN_DIR/console.log" 2>&1 || rc=$?
  ctl "rm -f $REMOTE_DIR/$name-warmup.csv $REMOTE_DIR/$name-warmup.txt" || true
  [ $rc = 0 ] || { warn "warmup of '$name' failed (exit $rc) - see $RUN_DIR/console.log"; tail -5 "$RUN_DIR/console.log" >&2; }
  [ $rc = 0 ] && : > "$RUN_DIR/.warm-$name"   # summary.csv warmup_s: only phases that really had a warmup
  return $rc
}
# COOLDOWN: wait between a write phase (or prepare) and a following read phase so write caches / SCM tiers can drain.
case "${PREV_PHASE_WROTE:-0}" in 0|1) LAST_PHASE_WROTE=${PREV_PHASE_WROTE:-0} ;; *) LAST_PHASE_WROTE=0 ;; esac
LAST_PHASE_NAME=${PREV_PHASE_NAME:-previous-test}
phase_args_has() {   # phase_args_has <read|write> <args...>
  local kind=$1 a; shift
  for a in "$@"; do
    case "$kind:$a" in
      write:-w|write:--write) return 0 ;;
      read:-r|read:--read|read:--rwmixpct) return 0 ;;
    esac
  done
  return 1
}
run_cooldown() {   # run_cooldown <next-phase-name>
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: run_cooldown called during PLAN=1"; fi
  local next=$1 prev=${LAST_PHASE_NAME:-write} elapsed=0 status=sleep
  [ "$COOLDOWN" -gt 0 ] || return 0
  if [ -z "$COOLDOWN_CMD" ]; then
    log "cooldown: waiting ${COOLDOWN}s after '$prev' before '$next'"
    sleep "$COOLDOWN"
    elapsed=$COOLDOWN
  else
    log "cooldown: polling COOLDOWN_CMD after '$prev' before '$next' (timeout ${COOLDOWN}s)"
    local t0 now rem poll=5
    if [ "$COOLDOWN" -le 10 ]; then poll=1; fi
    status=timeout
    t0=$(date +%s)
    while :; do
      if PROTO="$PROTO" TEST="$TEST" PREV_PHASE="$prev" NEXT_PHASE="$next" \
         PODS="$PODS" NAMESPACE="$NAMESPACE" REL="$REL" \
         STORAGE_CLASS="${STORAGE_CLASS:-}" NFS_SERVER="${NFS_SERVER:-}" S3_ENDPOINT="${S3_ENDPOINT:-}" \
         bash -c "$COOLDOWN_CMD" </dev/null >> "$RUN_DIR/console.log" 2>&1; then
        now=$(date +%s); elapsed=$(( now - t0 ))
        status=ready
        log "cooldown: COOLDOWN_CMD exited 0 after ${elapsed}s (before '$next')"
        break
      fi
      now=$(date +%s); elapsed=$(( now - t0 ))
      if [ "$elapsed" -ge "$COOLDOWN" ]; then
        warn "cooldown: COOLDOWN_CMD did not exit 0 within ${COOLDOWN}s (before '$next') - continuing"
        break
      fi
      rem=$(( COOLDOWN - elapsed ))
      if [ "$rem" -lt "$poll" ]; then poll=$rem; fi
      sleep "$poll"
    done
  fi
  echo "$elapsed" > "$RUN_DIR/.cool-$next"
  printf '%s\t%s\t%s\t%s\n' "$prev" "$next" "$elapsed" "$status" >> "$RUN_DIR/.cooldowns"
}
eb() {
  local name=$1 measured=$2 hv=$3 rc=0 hcnt is_rd=0 is_wr=0 cmd
  shift 3
  if phase_args_has read "$@"; then is_rd=1; fi
  if phase_args_has write "$@"; then is_wr=1; fi
  if [ "${PLAN:-0}" = 1 ]; then
    local bucket
    bucket=$([ "$measured" = 1 ] && echo meas || echo prep)
    if [ "$is_rd" = 1 ] && [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ]; then
      local cmin=$COOLDOWN cnote="wait ${COOLDOWN}s after '${LAST_PHASE_NAME:-write}' before '$name'"
      local clab="${COOLDOWN}s" cbkt=meas
      if [ "${LAST_PHASE_NAME:-}" = prepare ] || [[ ${LAST_PHASE_NAME:-} == precond* ]]; then cbkt=prep; fi
      if [ -n "$COOLDOWN_CMD" ]; then cmin=0; clab="up to ${COOLDOWN}s"; cnote="poll COOLDOWN_CMD after '${LAST_PHASE_NAME:-write}' before '$name' (timeout ${COOLDOWN}s)"; fi
      plan_record_step cooldown cooldown "$cmin" "$COOLDOWN" "$clab" "$cnote" "$cbkt"
      LAST_PHASE_WROTE=0
    fi
    if [ "$measured" = 1 ] && [ "$WARMUP" -gt 0 ] && [[ " $* " == *" --timelimit "* && " $* " == *" --infloop "* ]]; then
      local x skip=0 wa=() wshown
      for x in "$@"; do
        if [ "$skip" = 1 ]; then wa+=("$WARMUP"); skip=0; continue; fi
        if [ "$x" = --timelimit ]; then skip=1; fi
        wa+=("$x")
      done
      wshown=$(eb_show "$(eb_cmd "$name-warmup" 0 "$hv" "${wa[@]}") $EXTRA_ARGS")
      plan_record_step "$name-warmup" warmup "$WARMUP" "$WARMUP" "${WARMUP}s" "$wshown" meas
    fi
    local tl loop dmin=0 dmax=0 dlabel kind
    IFS='|' read -r tl loop <<< "$(plan_parse_timing "$@")"
    if [ -n "$tl" ] && [ "$loop" = 1 ]; then
      dmin=$tl; dmax=$tl; dlabel="${tl}s"
    elif [ -n "$tl" ]; then
      dmin=0; dmax=$tl; dlabel="up to ${tl}s"
    else
      dlabel="untimed"
      plan_add_untimed "$bucket" "$name"
    fi
    kind=$([ "$measured" = 1 ] && echo measured || echo unmeasured)
    cmd=$(eb_cmd "$name" "$measured" "$hv" "$@")
    plan_record_step "$name" "$kind" "$dmin" "$dmax" "$dlabel" "$(eb_show "$cmd")" "$bucket"
    if [ "$is_wr" = 1 ]; then
      LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$name
    elif [ "$is_rd" = 1 ]; then
      LAST_PHASE_WROTE=0; LAST_PHASE_NAME=$name
    fi
    return 0
  fi
  if [ "$is_rd" = 1 ] && [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ]; then
    run_cooldown "$name"
    LAST_PHASE_WROTE=0
  fi
  hcnt=$(eb_hosts_count "$hv")
  if [ "$measured" = 1 ] && [ "$WARMUP" -gt 0 ] && [[ " $* " == *" --timelimit "* && " $* " == *" --infloop "* ]]; then
    eb_warmup "$name" "$measured" "$hv" "$@" || return $?
  fi
  local shown
  cmd=$(eb_cmd "$name" "$measured" "$hv" "$@")
  shown=$(eb_show "$cmd")
  log "phase '$name': $shown"
  eb_record "$name" "$shown"
  if [ "$measured" = 1 ]; then CPU_POD_LIMIT=$hcnt cpu_begin elbencho; fi
  ctl_run "$cmd" 2>&1 | tee -a "$RUN_DIR/console.log" || rc=$?
  if [ "$measured" = 1 ]; then CPU_POD_LIMIT=$hcnt cpu_end "$name"; fi
  if [ "$rc" = 0 ]; then
    if [ "$is_wr" = 1 ]; then
      LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$name
    elif [ "$is_rd" = 1 ]; then
      LAST_PHASE_WROTE=0; LAST_PHASE_NAME=$name
    fi
  fi
  return $rc
}

# Two elbencho runs that start in the same second, each on its own service instance of every daemon
# (S3 mixes: readers + writers; test 14: epoch reads + async checkpoint). Commands: eb_cmd ... --start '$S'.
# elbencho checks --start only AFTER its setup: connecting to every daemon and, with --treefile, uploading the
# treefile to every daemon, which parses it. With millions of objects in the treefile this takes longer than
# any fixed lead time -> "Defined start time has already passed. Aborting." So a dry run of both commands (the
# same setup, no I/O) times the setup first, and the common start is 2 x that + 10 s ahead (START_DELAY=<s>
# skips the dry run). When one run fails (or misses the start), its partner is stopped: it must not run alone.
# A missed start is retried with a longer lead time.
PAIR_SH='la=$D/.$NA.log lb=$D/.$NB.log
late() { grep -qs "start time has already passed" "$la" "$lb"; }
both() {   # both <start time, 0 = none> [extra elbencho args]
  S=$1; shift
  ra "$@" > "$la" 2>&1 & pa=$!
  rb "$@" > "$lb" 2>&1 & pb=$!
  while kill -0 $pa 2>/dev/null && kill -0 $pb 2>/dev/null; do sleep 1; done
  if kill -0 $pa 2>/dev/null; then p1=$pb p2=$pa; else p1=$pa p2=$pb; fi   # p1 ended first
  st=0; wait $p1 || { st=1; kill -INT $p2 2>/dev/null; }   # elbencho then interrupts its services
  wait $p2 || st=1
  return $st
}'
PAIR_DRY='t0=$(date +%s); both 0 --dryrun; st=$?; [ $st = 0 ] || cat "$la" "$lb"
echo "setup-seconds $(( $(date +%s) - t0 ))"; rm -f "$la" "$lb"; exit $st'
PAIR_RUN='both $(( $(date +%s) + DELAY )); st=$?; cat "$la" "$lb"; late && st=75; rm -f "$la" "$lb"; exit $st'
eb_pair() {   # eb_pair <name-a> <cmd-a> <name-b> <cmd-b>   (names: the eb_cmd phase names)
  local na=$1 a=$2 nb=$3 b=$4 delay=$START_DELAY pre out setup what=connect try rc=0
  a=${a//\\\$S/\$S}; b=${b//\\\$S/\$S}   # let the remote shell expand the common start time
  if [ "${PLAN:-0}" = 1 ]; then
    local sa sb
    sa=$(eb_show "$a"); sb=$(eb_show "$b")
    if [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ] && [[ " $a $b " == *" -r "* || " $a $b " == *" --read "* || " $a $b " == *" --rwmixpct "* ]]; then
      local cmin=$COOLDOWN clab="${COOLDOWN}s" cbkt=meas cnote="wait ${COOLDOWN}s after '${LAST_PHASE_NAME:-write}' before '$na'"
      if [ "${LAST_PHASE_NAME:-}" = prepare ] || [[ ${LAST_PHASE_NAME:-} == precond* ]]; then cbkt=prep; fi
      if [ -n "$COOLDOWN_CMD" ]; then cmin=0; clab="up to ${COOLDOWN}s"; cnote="poll COOLDOWN_CMD after '${LAST_PHASE_NAME:-write}' before '$na' (timeout ${COOLDOWN}s)"; fi
      plan_record_step cooldown cooldown "$cmin" "$COOLDOWN" "$clab" "$cnote" "$cbkt"
      LAST_PHASE_WROTE=0
    fi
    if [ "$WARMUP" -gt 0 ] && [[ $a == *" --timelimit "* ]]; then
      local wa wb
      wa=$(printf '%s' "$sa" | sed -E "s/--timelimit [0-9]+/--timelimit $WARMUP/")
      wb=$(printf '%s' "$sb" | sed -E "s/--timelimit [0-9]+/--timelimit $WARMUP/")
      plan_record_pair "$na-warmup" "$wa" "$nb-warmup" "$wb" warmup "$WARMUP" "$WARMUP" "${WARMUP}s" meas
    fi
    local tla loopa tlb loopb dmin=0 dmax=0 dlabel
    IFS='|' read -r tla loopa <<< "$(plan_parse_timing "$a")"
    IFS='|' read -r tlb loopb <<< "$(plan_parse_timing "$b")"
    if [ -n "$tla" ] && [ "$loopa" = 1 ]; then
      dmin=$tla; dmax=$tla
      if [ -n "$tlb" ] && [ "$tlb" -gt "$dmax" ]; then dmax=$tlb; if [ "$loopb" = 1 ]; then dmin=$tlb; fi; fi
      dlabel=$([ "$dmin" = "$dmax" ] && echo "${dmin}s" || echo "${dmin}s..${dmax}s")
    elif [ -n "$tla" ]; then
      dmin=0; dmax=$tla; dlabel="up to ${tla}s"
    else
      dlabel="untimed"
      plan_add_untimed meas "$na+$nb"
    fi
    plan_record_pair "$na" "$sa" "$nb" "$sb" measured "$dmin" "$dmax" "$dlabel" meas
    if [[ " $a $b " == *" -w "* || " $a $b " == *" --write "* ]]; then
      LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$nb
    fi
    return 0
  fi
  if [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ] && [[ " $a $b " == *" -r "* || " $a $b " == *" --read "* || " $a $b " == *" --rwmixpct "* ]]; then
    run_cooldown "$na"
    LAST_PHASE_WROTE=0
  fi
  local sa sb
  sa=$(eb_show "$a"); sb=$(eb_show "$b")
  log "phase '$na': $sa"
  eb_record "$na" "$sa"
  log "phase '$nb': $sb"
  eb_record "$nb" "$sb"
  pre=$(printf 'D=%q NA=%q NB=%q\nra() { exec %s "$@"; }\nrb() { exec %s "$@"; }\n%s' \
        "$REMOTE_DIR" "$na" "$nb" "$a" "$b" "$PAIR_SH")
  if [ "$delay" = auto ]; then
    out=$(ctl_run "$pre"$'\n'"$PAIR_DRY") || { printf '%s\n' "$out" | tee -a "$RUN_DIR/console.log"; warn "dry run of '$na' + '$nb' failed"; return 1; }
    setup=$(printf '%s\n' "$out" | awk '/^setup-seconds /{print $2}')
    delay=$(( 2 * ${setup:-5} + 10 ))
    [[ "$a$b" == *--treefile* ]] && what="connect + treefile upload to every daemon"
    log "setup of both runs ($what) takes ${setup:-?}s -> common start in ${delay}s"
  fi
  case "$delay" in ''|*[!0-9]*) die "START_DELAY must be auto or a number of seconds" ;; esac
  if [ "$WARMUP" -gt 0 ] && [[ $a == *" --timelimit "* ]]; then   # both runs together, WARMUP s, results discarded
    local wa wb wpre
    wa=$(printf '%s' "$a" | sed -E "s/--timelimit [0-9]+/--timelimit $WARMUP/; s#$REMOTE_DIR/$na\.#$REMOTE_DIR/$na-warmup.#g; s# --livecsv [^ ]+##")
    wb=$(printf '%s' "$b" | sed -E "s/--timelimit [0-9]+/--timelimit $WARMUP/; s#$REMOTE_DIR/$nb\.#$REMOTE_DIR/$nb-warmup.#g; s# --livecsv [^ ]+##")
    wpre=$(printf 'D=%q NA=%q NB=%q\nra() { exec %s "$@"; }\nrb() { exec %s "$@"; }\n%s' "$REMOTE_DIR" "$na-warmup" "$nb-warmup" "$wa" "$wb" "$PAIR_SH")
    log "phases '$na' + '$nb': ${WARMUP}s warmup with the same load (not measured)"
    if ctl_run "$wpre"$'\n'"DELAY=$delay"$'\n'"$PAIR_RUN" >> "$RUN_DIR/console.log" 2>&1; then : > "$RUN_DIR/.warm-$na"; : > "$RUN_DIR/.warm-$nb"
    else warn "warmup of '$na' + '$nb' failed - measuring anyway"; fi
    ctl "rm -f $REMOTE_DIR/$na-warmup.* $REMOTE_DIR/$nb-warmup.*" || true
  fi
  for try in 1 2 3; do
    rc=0
    cpu_begin elbencho elbencho-2
    ctl_run "$pre"$'\n'"DELAY=$delay"$'\n'"$PAIR_RUN" 2>&1 | tee -a "$RUN_DIR/console.log" || rc=$?
    if [ "$rc" != 75 ]; then
      CPU_SKIP_S=$delay cpu_end "$na" "$nb"
      if [ "$rc" = 0 ] && [[ " $a $b " == *" -w "* || " $a $b " == *" --write "* ]]; then
        LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$nb
      fi
      return $rc
    fi
    [ "$try" = 3 ] && break
    delay=$(( 2 * delay + 10 ))
    warn "a run was not ready at the common start (its setup took longer) - both again with ${delay}s lead time"
    ctl "rm -f $REMOTE_DIR/$na.csv $REMOTE_DIR/$na.txt $REMOTE_DIR/$na.live $REMOTE_DIR/$nb.csv $REMOTE_DIR/$nb.txt $REMOTE_DIR/$nb.live"
  done
  warn "the runs missed their common start 3 times - set START_DELAY=<seconds> (last lead time: ${delay}s)"
  return $rc
}

# ------------------------------------------------ CPU used by the daemons ----
# A saturated load generator looks exactly like slow storage: the result stops growing and the measured
# latency rises. So the CPU time every daemon container used during a measured phase is read from its cgroup
# counters (v2: cpu.stat, v1: cpuacct.usage) and compared with what the pod may use (CPU request, else the
# cores of its node). The same holds for the network: the bytes every pod sent and received (/proc/net/dev of
# the pod, all interfaces but lo) are summed per node and compared with NET_GBPS (the node NIC).
# Output per sample: usage_usec throttled_usec now_ns cores rx_bytes tx_bytes
CPU_PROBE='u=; t=0; s=/sys/fs/cgroup/cpu.stat
if grep -q usage_usec $s 2>/dev/null; then u=$(awk "/^usage_usec/{print \$2}" $s); t=$(awk "/^throttled_usec/{print \$2}" $s)
else for f in /sys/fs/cgroup/cpuacct/cpuacct.usage /sys/fs/cgroup/cpu,cpuacct/cpuacct.usage; do [ -r $f ] && { u=$(($(cat $f)/1000)); break; }; done; fi
n=$(awk "NR > 2 { sub(/^ */, \"\"); split(\$0, a, /[: ]+/); if (a[1] != \"lo\") { r += a[2]; x += a[10] } } END { printf \"%.0f %.0f\", r, x }" /proc/net/dev 2>/dev/null)
[ -n "$u" ] && echo "$u ${t:-0} $(date +%s%N) $(nproc) ${n:-- -}"'
: "${CPU_SAMPLE_PODS:=64}"   # with more pods, the CPU of this many pods (evenly spread) is sampled
cpu_sample() {   # cpu_sample <outfile> <container>...   (waits only for its own kubectl calls, 16 at a time)
  local out=$1 i c idx pids=() p npods=${CPU_POD_LIMIT:-$PODS}; shift
  : > "$out"
  idx=$(seq 0 $((npods - 1)))
  if [ "$npods" -gt "$CPU_SAMPLE_PODS" ]; then idx=$(awk -v p="$npods" -v k="$CPU_SAMPLE_PODS" 'BEGIN { for (j = 0; j < k; j++) print int(j * p / k) }'); fi
  for i in $idx; do
    for c in "$@"; do
      { r=$($K exec "$FULL-$i" -c "$c" -- sh -c "$CPU_PROBE" 2>/dev/null) && [ -n "$r" ] && echo "$i $c $r" >> "$out"; } &
      pids+=($!)
      if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
    done
  done
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  return 0
}
# Node network, from the kubelet stats API (kubectl get --raw, needs get on nodes/proxy). The pod counters above do
# not see traffic the node kernel makes for the pod: NFS mounts, iSCSI / NVMe-oF / Ceph RBD volumes. The node
# counters see every interface of the node (also traffic of other workloads); NET_IFACE picks one (e.g. the storage
# NIC), otherwise the busiest interface of every node counts. No access / no stats: no lines -> pod counters.
# Output, one line per node and interface: node epoch_s interface rx_bytes tx_bytes
: "${NET_IFACE:=}"
node_net_sample() {   # node_net_sample <outfile> <node>...
  local out=$1 n pids=() p; shift
  : > "$out"
  for n in "$@"; do
    { $K get --request-timeout=15s --raw "/api/v1/nodes/$n/proxy/stats/summary" 2>/dev/null | tr -d ' \t\r\n' \
        | awk -v n="$n" '
          function val(o, key,   r) { if (!match(o, "\"" key "\":(\"[^\"]*\"|[0-9]+)")) return ""
            r=substr(o, RSTART + length(key) + 3, RLENGTH - length(key) - 3); gsub(/"/, "", r); return r }
          { i=index($0, "\"pods\":["); if (i) $0=substr($0, 1, i)            # the node part only
            j=index($0, "\"network\":{"); if (!j) exit; s=substr($0, j + 11)
            k=index(s, "]}"); if (k) s=substr(s, 1, k)
            ts=val(s, "time"); if (ts=="") exit
            if (match(s, /"interfaces":\[/)) { rest=substr(s, RSTART + RLENGTH)
              while (match(rest, /\{[^}]*\}/)) { o=substr(rest, RSTART, RLENGTH); rest=substr(rest, RSTART + RLENGTH)
                nm=val(o, "name"); rx=val(o, "rxBytes"); tx=val(o, "txBytes")
                if (nm != "" && rx != "" && tx != "") { print n, ts, nm, rx, tx; c++ } } }
            if (!c) { rx=val(s, "rxBytes"); tx=val(s, "txBytes"); nm=val(s, "name"); if (rx != "" && tx != "") print n, ts, (nm=="" ? "default" : nm), rx, tx } }' \
        | while read -r node ts nm rx tx; do e=$(date -u -d "$ts" +%s 2>/dev/null) || continue; echo "$node $e $nm $rx $tx"; done >> "$out"; } &
    pids+=($!)
    if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
  done
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  return 0
}
daemon_nodes() { { $K get pods -l "app.kubernetes.io/instance=$REL" --no-headers -o 'custom-columns=N:.metadata.name,H:.spec.nodeName' 2>/dev/null \
                   | awk -v f="$FULL-" 'index($1, f) == 1 && substr($1, length(f) + 1) ~ /^[0-9]+$/ { print $2 }' | sort -u; } || true; }
CPU_CONTAINERS=""
cpu_begin() {   # cpu_begin <container>...
  [ "$CLIENT_CPU" = 1 ] || return 0
  CPU_CONTAINERS="$*"
  local np
  # shellcheck disable=SC2046
  node_net_sample "$RUN_DIR/.net0" $(daemon_nodes) & np=$!
  # shellcheck disable=SC2086
  cpu_sample "$RUN_DIR/.cpu0" $CPU_CONTAINERS
  wait "$np" || true
}
# cpu_end <phase>... -> <phase>.cpu:
#   avg_cores busiest_cores busiest_pct throttled_pct available_cores net_node_gbps net_total_gbps net_pct
#   net_node_gbps = the busiest node (both directions counted separately: the larger one),
#   net_pct = that in % of NET_GBPS ("-" without NET_GBPS)
cpu_end() {
  [ "$CLIENT_CPU" = 1 ] && [ -s "$RUN_DIR/.cpu0" ] || return 0
  local st ph map nn netsrc=pods np=""
  if [ -s "$RUN_DIR/.net0" ]; then
    # shellcheck disable=SC2046
    node_net_sample "$RUN_DIR/.net1" $(awk '{ print $1 }' "$RUN_DIR/.net0" | sort -u) & np=$!
  fi
  # shellcheck disable=SC2086
  cpu_sample "$RUN_DIR/.cpu1" $CPU_CONTAINERS
  [ -z "$np" ] || wait "$np" || true
  map=$({ $K get pods -l "app.kubernetes.io/instance=$REL" --no-headers -o 'custom-columns=N:.metadata.name,H:.spec.nodeName' 2>/dev/null \
        | awk -v f="$FULL-" 'index($1, f) == 1 { i = substr($1, length(f) + 1); if (i ~ /^[0-9]+$/) printf "%s=%s ", i, $2 }'; } || true)
  # CPU_SKIP_S: seconds of the window in which the daemons only waited (common start of eb_pair)
  st=$(awk -v req="$([ -n "$CPU" ] && to_milli "$CPU" || echo 0)" -v skip="${CPU_SKIP_S:-0}" -v map="$map" -v nic="${NET_GBPS:-}" '
    BEGIN { n=split(map, m, " "); for (i=1;i<=n;i++) { split(m[i], kv, "="); node[kv[1]]=kv[2] } }
    FNR==NR { k=$1" "$2; u[k]=$3; t[k]=$4; ns[k]=$5; rx[k]=$7; tx[k]=$8; next }
    ($1" "$2) in u { k=$1" "$2; dt=($5-ns[k])/1e9-skip; if (dt<=0) next
      cores[$1]+=($3-u[k])/1e6/dt; thr+=($4-t[k])/1e6; wall+=dt; np[$1]=$6; seen=1
      # the network belongs to the pod (all its containers share it): count it once per pod
      if (!($1 in netdone) && $7 != "-" && rx[k] != "-") { netdone[$1]=1; w=dt; if (w>0) {
        r=$7-rx[k]; x=$8-tx[k]; if (r<0) r=0; if (x<0) x=0
        h=(($1 in node) ? node[$1] : "pod" $1); nrx[h]+=r*8/w/1e9; ntx[h]+=x*8/w/1e9; netseen=1 } } }
    END { if (!seen) exit
      for (p in cores) { n++; sum+=cores[p]; if (cores[p]>=max) { max=cores[p]; av=(req>0 ? req/1000 : np[p]) } }
      nm="-"; ntot="-"; npct="-"
      if (netseen) { nm=0; ntot=0; for (h in nrx) { v=(nrx[h]>ntx[h] ? nrx[h] : ntx[h]); if (v>nm) nm=v; ntot+=nrx[h]+ntx[h] }
        if (nic+0 > 0) npct=sprintf("%.0f", 100*nm/nic); nm=sprintf("%.2f", nm); ntot=sprintf("%.2f", ntot) }
      printf "%.1f %.1f %.0f %.0f %.1f %s %s %s\n", sum/n, max, (av>0 ? 100*max/av : 0), (wall>0 ? 100*thr/wall : 0), av, nm, ntot, npct }' "$RUN_DIR/.cpu0" "$RUN_DIR/.cpu1")
  # Node counters (kubelet stats, refreshed every ~10-15 s: the window is that of the two stats samples) are used
  # only when EVERY node has a newer second sample; otherwise (a short phase) the pod counters stay. Per node: the
  # busiest interface (or NET_IFACE). The larger of node and pod numbers is kept (a node NIC can not move less
  # than its pods did - a smaller number means the wrong interface was picked).
  if [ -s "$RUN_DIR/.net0" ] && [ -s "$RUN_DIR/.net1" ] && [ -n "$st" ]; then
    nn=$(awk -v nic="${NET_GBPS:-}" -v ifc="$NET_IFACE" -v skip="${CPU_SKIP_S:-0}" '
      FNR==NR { if (ifc != "" && $3 != ifc) next; k=$1" "$3; e[k]=$2; rx[k]=$4; tx[k]=$5; want[$1]=1; next }
      { k=$1" "$3; if (!(k in e) || $2 <= e[k]) next
        w=$2-e[k]-skip; if (w<=0) w=$2-e[k]
        r=$4-rx[k]; x=$5-tx[k]; if (r<0) r=0; if (x<0) x=0; r=r*8/w/1e9; x=x*8/w/1e9; v=(r>x ? r : x)
        if (!($1 in best) || v>best[$1]) { best[$1]=v; tt[$1]=r+x; nmi[$1]=$3 } }
      END { for (h in want) { if (!(h in best)) exit; c++ }
            if (!c) exit
            for (h in best) { tot+=tt[h]; if (best[h]>=m) { m=best[h]; mi=nmi[h] } }
            printf "%.2f %.2f %s %s\n", m, tot, (nic+0 > 0 ? sprintf("%.0f", 100*m/nic) : "-"), mi }' "$RUN_DIR/.net0" "$RUN_DIR/.net1")
    if [ -n "$nn" ]; then
      st=$(awk -v nn="$nn" -v nic="${NET_GBPS:-}" '{ split(nn, a, " "); if ($6=="-" || a[1]+0 >= $6+0) { $6=a[1]; $8=a[3] }
             if ($7=="-" || a[2]+0 >= $7+0) $7=a[2]; print }' <<< "$st")
      netsrc="nodes, busiest interface ${nn##* }"
    fi
  fi
  rm -f "$RUN_DIR/.cpu0" "$RUN_DIR/.cpu1" "$RUN_DIR/.net0" "$RUN_DIR/.net1"
  [ -n "$st" ] || return 0
  for ph in "$@"; do echo "$st" > "$RUN_DIR/$ph.cpu"; done
  # shellcheck disable=SC2086
  set -- $st
  local npods=${CPU_POD_LIMIT:-$PODS}
  log "daemon CPU: average $1 cores per pod, busiest pod $2 of $5 cores ($3%)$([ "$4" -gt 0 ] && echo ", throttled $4% of the time")$(
    [ "$npods" -gt "$CPU_SAMPLE_PODS" ] && echo " ($CPU_SAMPLE_PODS of $npods pods sampled)")"
  [ "$6" != - ] && log "network ($([ "$netsrc" != pods ] && echo "$netsrc, all traffic of the nodes" || echo "daemon pods only - NFS / block volume traffic of the node is not included")): busiest node $6 Gbit/s$([ "$8" != - ] && echo " ($8% of NET_GBPS=$NET_GBPS)"), all $7 Gbit/s$(
    [ -z "${NET_GBPS:-}" ] && echo " (set NET_GBPS=<node NIC speed> to check the network limit)")"
  if [ "$3" -ge "$CLIENT_CPU_MAX" ]; then
    warn "CLIENT-LIMITED: the busiest daemon used $3% of its CPU. This result measures the load generators, not the storage - add PODS or CPU instead of threads"
  elif [ "$8" != - ] && [ "$8" -ge "$NET_MAX_PCT" ]; then
    warn "NET-LIMITED: the busiest node moved $6 Gbit/s = $8% of its NIC (NET_GBPS=$NET_GBPS). This result measures the client network, not the storage - spread the load over more nodes (PODS=auto, SPREAD=required)"
  elif [ "$4" -ge 5 ]; then
    warn "the daemons were CPU-throttled $4% of the time (cpu limit): latencies are inflated - raise CPU or run with CPU_LIMIT=0"
  fi
  return 0
}

# Run a shell script in the controller pod and stream its output; returns its exit code.
# DETACH=1: the script runs detached (setsid/nohup) and its output is polled, so a dropped
# kubectl connection (VPN, SSH, laptop sleep) does not stop the benchmark - we just reconnect.
ctl_run() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: ctl_run called during PLAN=1"; fi
  if [ "$DETACH" != 1 ]; then ctl "mkdir -p $REMOTE_DIR && $1"; return; fi
  # unique id per call (ctl_run usually runs in a "| tee" subshell, so no shared counter)
  local d=$REMOTE_DIR id="job-$(date +%s)-$RANDOM$RANDOM" off=0 size rc meta down=0 lost=0
  # (only the nohup part goes to the background: a backgrounded "cat" would read /dev/null)
  printf '%s\n' "$1" | $K exec -i "$CTL" -- bash -c "mkdir -p $d && cat > $d/$id.sh && \
    { nohup setsid bash -c 'echo \$\$ > $d/$id.pid; bash $d/$id.sh > $d/$id.out 2>&1; echo \$? > $d/$id.rc' >/dev/null 2>&1 < /dev/null & }" \
    || die "could not start the benchmark in the controller pod"
  [ "$($K exec "$CTL" -- bash -c "wc -c < $d/$id.sh" 2>/dev/null)" -gt 1 ] 2>/dev/null || die "the benchmark script did not reach the controller pod"
  # Ctrl+C here stops the benchmark in the cluster as well (elbencho interrupts its services)
  trap "$K exec $CTL -- bash -c 'kill -INT -- -\$(cat $d/$id.pid) 2>/dev/null' >/dev/null 2>&1; exit 130" INT TERM
  while :; do
    if meta=$($K exec "$CTL" -- bash -c "echo \$(stat -c %s $d/$id.out 2>/dev/null || echo 0) \$(cat $d/$id.rc 2>/dev/null || echo -)" 2>/dev/null); then
      [ $lost = 1 ] && log "connection restored - the benchmark kept running in the cluster"
      lost=0; down=0
      size=${meta% *}; rc=${meta#* }
      if [ "$size" -gt "$off" ]; then
        $K exec "$CTL" -- bash -c "tail -c +$((off + 1)) $d/$id.out | head -c $((size - off))" 2>/dev/null && off=$size
      fi
      if [ "$rc" != "-" ] && [ "$off" -ge "$size" ]; then trap - INT TERM; return "$rc"; fi
    else
      [ $lost = 0 ] && warn "lost the connection to the cluster - the benchmark keeps running there; retrying every ${POLL}s"
      lost=1; down=$((down + POLL))
      [ $down -lt "$RECONNECT_TIMEOUT" ] || die "no connection for ${RECONNECT_TIMEOUT}s - results stay in $CTL:$d"
    fi
    sleep "$POLL"
  done
}
fetch() { # copy result files of this run from the controller
  local f
  for f in $(ctl "ls -tr $REMOTE_DIR 2>/dev/null | grep -v '^job-'" || true); do   # oldest first -> phase order kept; job-* = ctl_run bookkeeping
    ctl "cat $REMOTE_DIR/$f" > "$RUN_DIR/$f"; sleep 0.01
  done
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
    cmd=$(printf 'stat -c %%s -- %q 2>/dev/null' "$f1")
  else
    cmd=$(printf 'stat -c %%s -- %q %q 2>/dev/null' "$f1" "$f2")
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

# ---------------------------------------------------------------- summary ---
# steady <phase>: from the live time series (<phase>.live, one aggregate row per LIVE_INT): "cov drift samples state"
#   cov   = standard deviation / mean of the per-interval rate (IOPS, or entries/s for metadata), in %
#   drift = (mean of the last third - mean of the first third) / mean, in % (negative = the rate fell)
#   state = ok | unsteady (cov > STEADY_COV or |drift| > STEADY_DRIFT) | - (fewer than 6 samples)
# The first and the last sample are partial intervals and left out.
steady() {
  local f="$RUN_DIR/$1.live"
  [ -s "$f" ] || { echo "- - 0 -"; return 0; }
  awk -F, -v cl="$STEADY_COV" -v dl="$STEADY_DRIFT" '
    NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
    $(h["Rank"])=="Total" { v=$(h["IOPS"])+0; if (v==0) v=$(h["Entries/s"])+0
      k=$(h["Phase"]) SUBSEP $(h["RuntimeMS"]); if (k!=pk) { pk=k; n++ } x[n]+=v   # rwmix: Write + Read rows of one interval = one sample
      if (!($(h["Phase"]) in ph)) { ph[$(h["Phase"])]=1; np++ } }
    END { if (np>1) { print "- - " n " -"; exit }   # several operations in one phase (metadata): no single rate
      if (n<8) { printf "- - %d -\n", (n>2?n-2:0); exit }
      m=0; for (i=2;i<n;i++) { y[++m]=x[i]; s+=x[i] } av=s/m
      if (av<=0) { print "- - " m " -"; exit }
      for (i=1;i<=m;i++) q+=(y[i]-av)^2; cv=100*sqrt(q/(m-1))/av
      t=int(m/3); for (i=1;i<=t;i++) { a+=y[i]; b+=y[m-t+i] } dr=100*(b-a)/t/av
      printf "%.1f %.1f %d %s\n", cv, dr, m, ((cv>cl || dr>dl || -dr>dl) ? "unsteady" : "ok") }' "$f"
}

# latency percentiles per operation from the human readable result file (<phase>.txt):
#   "OP=w50:w99:w999:r50:r99:r999;" - IO latency (per block / S3 request); operations without IO (metadata:
#   mkdir, stat, delete...) get their entry latency (per file / dir / object) instead
lat_pcts() {
  awk 'function p(s, q,   r) { r=" " q "%(<=|>)[0-9]+"; if (!match(s, r)) return ""; s=substr(s, RSTART, RLENGTH); sub(/.*(<=|>)/, "", s); return s }
    function put(k, s) { v[k]=p(s, "50") ":" p(s, "99") ":" p(s, "99.9") }
    /^[A-Z]/ { op=$1; if (!(op in seen)) { seen[op]=1; ops[++n]=op } }
    /lat % us/ { io=($0 ~ /IO /); rd=($0 ~ / rd /); k=op SUBSEP (io ? "io" : "ent") SUBSEP (rd ? "r" : "w"); put(k, $0) }
    END { for (i=1;i<=n;i++) { o=ops[i]; t=((o SUBSEP "io" SUBSEP "w") in v || (o SUBSEP "io" SUBSEP "r") in v) ? "io" : "ent"
      w=v[o SUBSEP t SUBSEP "w"]; r=v[o SUBSEP t SUBSEP "r"]; if (w=="") w="::"; if (r=="") r="::"
      printf "%s=%s:%s;", o, w, r } }' "$1" 2>/dev/null || true
}

net_of() { [ -s "$1" ] && awk '{ printf "%s,%s", (($6=="" || $6=="-") ? "" : $6), (($8=="" || $8=="-") ? "" : $8) }' "$1" || printf ","; }   # <phase>.cpu -> "net_gbps_node,net_pct"
cool_of() {
  if [ -s "$1" ]; then
    local v; v=$(tr -d '\r\n' < "$1")
    if [[ $v =~ ^[0-9]+$ ]]; then printf '%s' "$v"; return 0; fi
  fi
  printf '0'
}

# Per-operation min/max daemon IOPS from --svcminmax in <phase>.txt:
#   "OP=min:max:min_pod:max_pod;" (empty when absent, e.g. 1 daemon or metadata phases)
svc_minmax() {
  [ -s "$1" ] || return 0
  awk '
    function num(s, key) {
      if (!match(s, key "=[0-9]+([.][0-9]+)?")) return ""
      return substr(s, RSTART + length(key) + 1, RLENGTH - length(key) - 1)
    }
    function host(s, key,   r) {
      if (!match(s, key "=[0-9]+([.][0-9]+)? \\([^)]+\\)")) return ""
      r = substr(s, RSTART, RLENGTH)
      sub(/^[^(]*\(/, "", r); sub(/\)$/, "", r)
      sub(/:[0-9]+$/, "", r); sub(/\..*$/, "", r)
      return r
    }
    /^[A-Z]/ && $1 != "OPERATION" && $1 != "ISO" && $1 != "LABEL:" && $1 != "COMMAND" { op = $1 }
    /^[ \t]+Svc IOPS[ \t]*:/ {
      mn = num($0, "min"); mx = num($0, "max")
      if (op != "" && mn != "" && mx != "") {
        if (!(op in seen)) { seen[op] = 1; ops[++n] = op }
        v[op] = mn ":" mx ":" host($0, "min") ":" host($0, "max")
      }
    }
    END { for (i = 1; i <= n; i++) printf "%s=%s;", ops[i], v[ops[i]] }' "$1" 2>/dev/null || true
}

summarize() {
  local f out="$RUN_DIR/summary.txt" swarn="$RUN_DIR/.skew-warn"
  : > "$swarn"
  local hdr="date,protocol,test,layout,pods,nconnect,threads,iodepth,block,phase,operation,iops,read_iops,total_iops,mib_s,read_mib_s,lat_avg_us,read_lat_avg_us,p99_us,read_p99_us,elapsed_ms_last,dataset_gib,run_dir,sweep_id,client_cpu_pct,p50_us,read_p50_us,p999_us,read_p999_us,steady_cov_pct,steady_drift_pct,steady,repeat_id,warmup_s,write_mode,net_gbps_node,net_pct,cooldown_s,svc_iops_min,svc_iops_max,svc_skew_pct"
  if [ -f "$RESULTS_DIR/summary.csv" ] && [ "$(head -1 "$RESULTS_DIR/summary.csv")" != "$hdr" ]; then
    mv "$RESULTS_DIR/summary.csv" "$RESULTS_DIR/summary-old-$RUN_ID.csv"   # older column layout
  fi
  [ -f "$RESULTS_DIR/summary.csv" ] || echo "$hdr" > "$RESULTS_DIR/summary.csv"
  {
    printf '%-14s %-10s %12s %12s %12s %10s %10s %11s %11s %5s %7s %7s %6s\n' PHASE OP IOPS RD-IOPS TOTAL-IOPS MiB/s RD-MiB/s LAT-us RD-LAT-us CPU% COV% DRIFT% SKEW%
    for f in $(ls -tr "$RUN_DIR"/*.csv 2>/dev/null); do
      [ -e "$f" ] || continue
      local ph pcts st sm
      ph=$(basename "$f" .csv); pcts=$(lat_pcts "${f%.csv}.txt"); st=$(steady "$ph"); sm=$(svc_minmax "${f%.csv}.txt")
      awk -F, -v phase="$ph" -v sum="$RESULTS_DIR/summary.csv" -v swarn="$swarn" -v smax="$SKEW_MAX_PCT" -v sm="$sm" -v meta1="$RUN_ID,$PROTO,$TEST-$TNAME,$LAYOUT" -v def_pods="$PODS" -v meta2="${NCONNECT:-}" -v dir="$RUN_DIR" -v sw="${SWEEP_ID:-}" -v pcts="$pcts" -v st="$st" \
          -v tail="${REPEAT_ID:-},$([ -e "$RUN_DIR/.warm-$ph" ] && echo "$WARMUP" || echo 0),$WRITE_MODE,$(net_of "${f%.csv}.cpu"),$(cool_of "$RUN_DIR/.cool-$ph")" -v cpu="$(cut -d' ' -f3 "${f%.csv}.cpu" 2>/dev/null || true)" -v dsg="$(awk -v b="${DATASET_BYTES:-0}" 'BEGIN{ if (b>0) printf "%.1f", b/1073741824 }')" '
        BEGIN { n=split(pcts, a, ";"); for (i=1;i<=n;i++) if (split(a[i], kv, "=")==2) pc[kv[1]]=kv[2]
                m=split(sm, b, ";"); for (i=1;i<=m;i++) if (split(b[i], kv, "=")==2) sv[kv[1]]=kv[2]
                split(st, s, " "); if (s[1]=="-") s[1]=""; if (s[2]=="-") s[2]=""; if (s[4]=="-") s[4]="" }
        NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
        # [first] = all workers still running (stonewall). If that phase was too short to measure
        # (0 ms, elbencho prints a 1234567 placeholder) fall back to the [last] values.
        function g(k,  kk) { kk=k; if (fb && kk ~ /\[first\]$/) sub(/\[first\]$/,"[last]",kk); return (kk in h) ? $(h[kk]) : "" }
        $0 ~ /^[0-9]/ {
          fb=0; if ($(h["time ms [first]"])+0 == 0) fb=1
          op=g("operation"); iops=g("IOPS [first]"); if (iops=="") iops=g("entries/s [first]")
          if (op ~ /MKDIRS|DELDIRS|RMDIRS|STAT|DELFILES|RMFILES|LISTOBJ|MKBUCKETS/ || iops=="0") iops=g("entries/s [first]")
          r=g("rwmix read IOPS [first]"); if (r=="") r=g("rwmix read entries/s [first]")
          tot=iops+r
          la=g("IO lat us [avg]"); if (la=="") la=g("Ent lat us [avg]")
          lr=g("rwmix read IO lat us [avg]"); if (lr=="") lr=g("rwmix read Ent lat us [avg]")
          split(pc[op], q, ":")   # w50 w99 w999 r50 r99 r999
          smn=""; smx=""; spct=""; sdisp="-"
          if (op in sv) {
            split(sv[op], svf, ":")
            smn=svf[1]; smx=svf[2]; smnh=svf[3]; smxh=svf[4]
            if (smn+0 > 0) {
              ratio = 100 * (smx+0) / (smn+0)
              spct = sprintf("%.1f", ratio); sdisp = spct
              if (phase !~ /^(prepare|precond|mkbucket)/ && ratio > smax+0) {
                printf "daemon skew in %s (%s): min=%s (%s) max=%s (%s) IOPS, max/min=%s%% (limit SKEW_MAX_PCT=%s%%)\n", phase, op, smn, smnh, smx, smxh, spct, smax >> swarn
              }
            } else if (smx+0 > 0) {
              sdisp = "inf"
              if (phase !~ /^(prepare|precond|mkbucket)/) {
                printf "daemon skew in %s (%s): min=%s (%s) max=%s (%s) IOPS, max/min=inf (limit SKEW_MAX_PCT=%s%%)\n", phase, op, smn, smnh, smx, smxh, smax >> swarn
              }
            }
          }
          printf "%-14s %-10s %12s %12s %12s %10s %10s %11s %11s %5s %7s %7s %6s\n", phase, op, iops, (r==""?"-":r), tot, g("MiB/s [first]"), (r==""?"-":g("rwmix read MiB/s [first]")), la, lr, (cpu==""?"-":cpu), (s[1]==""?"-":s[1]), (s[2]==""?"-":s[2]), sdisp
          hp=g("hosts"); if (hp !~ /^[1-9][0-9]*$/) hp=def_pods
          printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n", meta1, hp, meta2, g("threads"), g("IO depth"), g("block size"), phase, op, iops, r, tot, g("MiB/s [first]"), (r==""?"":g("rwmix read MiB/s [first]")), la, lr, q[2], q[5], $(h["time ms [last]"]), dsg, dir, sw, cpu, q[1], q[4], q[3], q[6], s[1], s[2], s[4], tail, smn, smx, spct >> sum
        }' "$f"
    done
  } | tee "$out"
  local f2 pct=""
  for f2 in "$RUN_DIR"/*.txt; do
    [ -e "$f2" ] || continue
    case "$(basename "$f2")" in summary.txt|precond.txt) continue ;; esac
    pct+=$(awk -v p="$(basename "$f2" .txt)" '/^[A-Z]/{op=$1} /lat % us/{sub(/^ +/,""); printf "%-14s %-8s %s\n", p, op, $0}' "$f2")$'\n'
  done
  [ -n "${pct//[$'\n']/}" ] && { echo "--- latency percentiles (us) ---"; printf '%s' "$pct" | grep -v '^$'; } | tee -a "$out"
  if [ "$WRITE_MODE" = fresh ] && [ -f "$RUN_DIR/$TNAME.csv" ]; then   # a fresh write runs once, not in a loop
    awk -F, -v d="$DURATION" 'NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next } /^[0-9]/ { t=$(h["time ms [last]"])/1000
      if (t < 0.9*d) printf "NOTE: WRITE_MODE=fresh wrote the whole dataset in %.0f s (of DURATION=%s s): a larger DATASET_SIZE gives a longer, steadier measurement\n", t, d; exit }' "$RUN_DIR/$TNAME.csv" | tee -a "$out"
  fi
  local un
  un=$(for f in "$RUN_DIR"/*.live; do [ -e "$f" ] || continue; ph=$(basename "$f" .live); set -- $(steady "$ph"); if [ "$4" = unsteady ]; then echo "$ph (CoV $1%, drift $2%)"; fi; done)
  [ -z "$un" ] || { echo "UNSTEADY: the rate changed during: $(echo $un | sed 's/) /), /g'). The number is an average over a moving target:"
                    echo "          longer WARMUP / DURATION, or look at <phase>.live (one row per ${LIVE_INT} ms) for where it moved."; } | tee -a "$out"
  if [ -s "$swarn" ]; then
    local sl
    while IFS= read -r sl; do
      [ -n "$sl" ] || continue
      echo "SKEW:     $sl (check slow nodes, uneven placement, or noisy neighbours)" | tee -a "$out"
      warn "$sl"
    done < "$swarn"
  fi
  rm -f "$swarn"
  if [ -s "$RUN_DIR/.cooldowns" ]; then
    awk -F'\t' '{ printf "COOLDOWN  after %s before %s: %ss (%s)\n", $1, $2, $3, $4 }' "$RUN_DIR/.cooldowns" | tee -a "$out"
  fi
  return 0
}

finish() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: finish called during PLAN=1"; fi
  fetch
  echo
  log "RESULTS  $PROTO / $TEST-$TNAME  (pods=$PODS layout=$LAYOUT)"
  summarize
  if declare -F post_summary >/dev/null; then post_summary | tee -a "$RUN_DIR/summary.txt"; fi
  if has_targets && [ "$LAT" = 1 ]; then
    local g ops mibs wa wp ra rp cpu rest v
    while IFS=$'\t' read -r g ops mibs wa wp ra rp cpu rest; do
      [ -n "$g" ] || continue
      case "$(verdict "$TEST" "$wa" "$wp" "$ra" "$rp" "$cpu" "$(cut -f12 <<< "$rest")")" in
        ok)     v="within the target" ;;
        slo)    v="OVER the target" ;;
        client) v="CLIENT-LIMITED (daemon CPU ${cpu}%): not a storage result" ;;
        net)    v="NET-LIMITED (a load generator node used ${NET_MAX_PCT}% or more of NET_GBPS=${NET_GBPS} Gbit/s): not a storage result" ;;
      esac
      printf 'TARGET %-14s read avg %s / p99 %s ms, write avg %s / p99 %s ms  ->  %s  (%s)\n' "$g" "$ra" "$rp" "$wa" "$wp" "$v" "$(slo_text "$TEST")"
    done <<< "$(run_rows "$RUN_DIR")" | tee -a "$RUN_DIR/summary.txt"
  fi
  if declare -F cover_check >/dev/null; then cover_check | tee -a "$RUN_DIR/summary.txt"; fi
  log "saved to: $RUN_DIR"
  if [ "$KEEP" != 1 ]; then
    log "KEEP=0: removing deployment $REL"
    "$BENCH_DIR/cleanup.sh" "$PROTO" "RELEASES=$REL" >/dev/null
  fi
}

# ------------------------------------------------------- protocol tests -----
# shellcheck disable=SC1090
source "$BENCH_DIR/lib/tests-$FAMILY.sh"
# shellcheck disable=SC1090
case "$TEST" in 14|15) source "$BENCH_DIR/lib/tests-ai.sh" ;; esac   # overrides run_test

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
cache_check
if [ "$PLAN" != 1 ]; then
  echo "DATASET_BYTES=$DATASET_BYTES" >> "$RUN_DIR/params.env"
fi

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
      script='elbencho -r --direct --iodepth 2 -s 64k -b 4k --nolive /dev/elbencho 2>&1'
    else
      script='f=/data/.aio-check-$$; elbencho -w -s 64k -b 4k --nolive $f >/dev/null 2>&1 && elbencho -r --direct --iodepth 2 -s 64k -b 4k --nolive $f 2>&1; rc=$?; rm -f $f; exit $rc'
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

if [ "$PLAN" = 1 ]; then
  plan_run_single
  exit 0
fi
deploy
if [ "$TEST" = deploy ]; then
  case "$FAMILY" in
    s3)    tgt="$BUCKET_PREFIX-1"; s3='$ELBENCHO_S3 '; ex="-d -w -t 8 -n 1 -N 1000 -s 4k -b 4k $tgt" ;;
    block) tgt=/dev/elbencho; s3=""; ex="-w --direct --rand -t 8 --iodepth 16 -b 4k -s ${DEV_SIZE:-10g} $SHARE --timelimit 60 $tgt" ;;
    *)     tgt="/data/f[1-$FILES]"; s3=""; ex="-r --direct --rand -t 8 --iodepth 16 -b 4k -s $FILE_SIZE $SHARE --timelimit 60 '$tgt'" ;;
  esac
  cat <<EOT

$PODS elbencho daemons are up ($REL). Run elbencho by hand from the controller pod, which knows all daemons:

  kubectl -n $NAMESPACE exec -it $CTL -- bash
  elbencho ${s3}--hosts "\$ELBENCHO_HOSTS" $ex

  ELBENCHO_HOSTS   all daemons (port 1611)$([ "$INSTANCES" = 2 ] && printf '\n  ELBENCHO_HOSTS_2 second service instance of every daemon (port 1612), for a second run at the same time')
  target           $tgt$([ "$FAMILY" = s3 ] && printf '  (ELBENCHO_S3 = --s3endpoints/--s3key/--s3secret)')
$([ "$FAMILY" != s3 ] && echo "  dataset          prepared by the suite: $([ "$FAMILY" = file ] && echo "/data/f1..f$FILES of $FILE_SIZE" || echo "the first $DEV_SIZE of /dev/elbencho") per daemon (if a test ran before)")
$([ "$LAYOUT" = multi ] && [ "$FAMILY" != s3 ] && echo "  --nosvcshare     every daemon has its own volume / directory: each one works on the full path")

Or a single daemon on its own:  kubectl -n $NAMESPACE exec -it $FULL-0 -c elbencho -- bash
Remove everything:              ./benchmarks/cleanup.sh $PROTO
EOT
  exit 0
fi
# --------------------------------------------------- provenance (env.json) ---
# Pure-bash JSON string escaping (no jq/python; air-gapped safe across awk/bash versions).
jstr() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\b'/\\b}
  s=${s//$'\f'/\\f}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  s=${s//$'\n'/\\n}
  printf '"%s"' "$s"
}

write_env_json() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: write_env_json called during PLAN=1"; fi
  local tmp="$RUN_DIR/env.json.tmp" out="$RUN_DIR/env.json"
  local ts git_sha kver_out cli_ver srv_ver eb_ver img sc_name
  local pod_map nodes_raw uniq_nodes sc_raw pvc_raw pv_raw
  local mfile="$RUN_DIR/.env-mounts" sfile="$RUN_DIR/.env-skew"
  local idx i p pids=() mounts_total=0
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  git_sha=unknown
  if command -v git >/dev/null 2>&1; then
    git_sha=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null | tr -d '\r' || echo unknown)
    if [ -z "$git_sha" ]; then git_sha=unknown; fi
  fi
  kver_out=$(kubectl version --request-timeout=10s 2>/dev/null | tr -d '\r' || true)
  cli_ver=$(printf '%s\n' "$kver_out" | awk '/^Client Version:/{sub(/^Client Version: */,""); print; exit}' || true)
  srv_ver=$(printf '%s\n' "$kver_out" | awk '/^Server Version:/{sub(/^Server Version: */,""); print; exit}' || true)
  : "${cli_ver:=unknown}"; : "${srv_ver:=unknown}"
  eb_ver=$({ ctl "elbencho --version 2>/dev/null" </dev/null 2>/dev/null | tr -d '\r' \
    | awk '/Version:/{sub(/.*Version: */,""); sub(/ *$/,""); print; exit}'; } || true)
  : "${eb_ver:=unknown}"
  img=$($K get pod "$FULL-0" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null | tr -d '\r' || true)
  : "${img:=unknown}"

  pod_map=$({ $K get pods -l "app.kubernetes.io/instance=$REL" --no-headers \
    -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | tr -d '\r' \
    | awk -F'\t' -v f="$FULL-" 'index($1, f) == 1 && substr($1, length(f) + 1) ~ /^[0-9]+$/ && $2 != "" { print $1 "\t" $2 }'; } || true)
  uniq_nodes=$(printf '%s\n' "$pod_map" | awk -F'\t' 'NF >= 2 && !seen[$2]++ { print $2 }' || true)

  nodes_raw=""
  if [ -n "$uniq_nodes" ]; then
    nodes_raw=$({ kubectl get nodes --request-timeout=15s -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.status.nodeInfo.kernelVersion}{"\t"}{.status.nodeInfo.osImage}{"\t"}{.status.capacity.cpu}{"\t"}{.status.capacity.memory}{"\n"}{end}' 2>/dev/null | tr -d '\r' \
      | awk -F'\t' -v want="$uniq_nodes" 'BEGIN { n = split(want, a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") w[a[i]] = 1 } ($1 in w) { print }'; } || true)
  fi

  sc_name=${STORAGE_CLASS:-${NFS_STORAGE_CLASS:-}}
  sc_raw=""
  if [ -n "$sc_name" ]; then
    sc_raw=$(kubectl get sc "$sc_name" --request-timeout=15s -o 'jsonpath={.metadata.name}{"\t"}{.provisioner}{"\t"}{.reclaimPolicy}{"\t"}{.volumeBindingMode}' 2>/dev/null | tr -d '\r' || true)
  fi
  pvc_raw=$($K get pvc -l "app.kubernetes.io/instance=$REL" -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.metadata.uid}{"\t"}{.spec.volumeName}{"\t"}{.spec.storageClassName}{"\t"}{.status.capacity.storage}{"\t"}{.spec.volumeMode}{"\n"}{end}' 2>/dev/null | tr -d '\r' || true)
  pv_raw=""
  if [ -n "$pvc_raw" ]; then
    pv_raw=$({ kubectl get pv --request-timeout=15s -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.spec.persistentVolumeReclaimPolicy}{"\t"}{.spec.capacity.storage}{"\n"}{end}' 2>/dev/null | tr -d '\r'; } || true)
    pvc_raw=$(awk -F'\t' -v pvs="$pv_raw" '
      BEGIN { n = split(pvs, a, "\n"); for (i = 1; i <= n; i++) { if (split(a[i], f, "\t") >= 1 && f[1] != "") { pr[f[1]] = f[2]; pc[f[1]] = f[3] } } }
      $1 != "" { print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" pr[$3] "\t" pc[$3] }' <<< "$pvc_raw" || true)
  fi

  # /proc/mounts for /data (file protocols only; sampled up to 16 pods when there are many pods).
  : > "$mfile"
  if [ "$FAMILY" = file ]; then
    mounts_total=$PODS
    idx=$(sample_pod_indices "$PODS" 16)
    pids=()
    for i in $idx; do
      {
        local pod="$FULL-$i" node line
        node=$(printf '%s\n' "$pod_map" | awk -F'\t' -v p="$pod" '$1 == p { print $2; exit }' || true)
        line=$($K exec --request-timeout=10s "$pod" -c elbencho -- awk '$2 == "/data" { print; exit }' /proc/mounts </dev/null 2>/dev/null | tr -d '\r' || true)
        if [ -n "$line" ]; then
          printf '%s\t%s\t%s\n' "$pod" "$node" "$line" | awk -F'\t' '{
            split($3, m, " ")
            src = m[1]; fst = m[3]; opts = m[4]
            no = split(opts, o, ",")
            vers = ""; nc = ""; rs = ""; ws = ""; pr = ""; ad = ""
            for (k = 1; k <= no; k++) {
              if (o[k] ~ /^(nfs)?vers=/) { vers = o[k]; sub(/^(nfs)?vers=/, "", vers) }
              else if (o[k] ~ /^nconnect=/) { nc = o[k]; sub(/^nconnect=/, "", nc) }
              else if (o[k] ~ /^rsize=/) { rs = o[k]; sub(/^rsize=/, "", rs) }
              else if (o[k] ~ /^wsize=/) { ws = o[k]; sub(/^wsize=/, "", ws) }
              else if (o[k] ~ /^proto=/) { pr = o[k]; sub(/^proto=/, "", pr) }
              else if (o[k] ~ /^addr=/) { ad = o[k]; sub(/^addr=/, "", ad) }
            }
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, src, fst, opts, vers, nc, rs, ws, pr, ad
          }' >> "$mfile"
        fi
      } &
      pids+=($!)
      if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
    done
    for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  fi

  # Clock skew per unique daemon node (pod date +%s minus local midpoint; sampled up to 16 nodes).
  : > "$sfile"
  local node_pods
  node_pods=$(printf '%s\n' "$pod_map" | awk -F'\t' 'NF >= 2 && !seen[$2]++ { print $2 "\t" $1 }' | head -16 || true)
  pids=()
  while IFS=$'\t' read -r nd pd; do
    [ -n "${nd:-}" ] || continue
    {
      local tb tp ta tm sk
      tb=$(date +%s 2>/dev/null | tr -d '\r' || true)
      tp=$($K exec --request-timeout=10s "$pd" -c elbencho -- date +%s </dev/null 2>/dev/null | tr -d '\r' || true)
      ta=$(date +%s 2>/dev/null | tr -d '\r' || true)
      if [[ $tb =~ ^[0-9]+$ ]] && [[ $tp =~ ^[0-9]+$ ]] && [[ $ta =~ ^[0-9]+$ ]]; then
        tm=$(( (tb + ta) / 2 ))
        sk=$(( tp - tm ))
        printf '%s\t%s\t%d\n' "$nd" "$pd" "$sk" >> "$sfile"
      fi
    } &
    pids+=($!)
    if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
  done <<< "$node_pods"
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done

  local first v
  {
    printf '{\n'
    printf '  "timestamp": %s,\n' "$(jstr "$ts")"
    printf '  "run_id": %s,\n' "$(jstr "$RUN_ID")"
    printf '  "git_sha": %s,\n' "$(jstr "$git_sha")"
    printf '  "protocol": %s,\n' "$(jstr "$PROTO")"
    printf '  "test": %s,\n' "$(jstr "$TEST")"
    printf '  "test_name": %s,\n' "$(jstr "$TNAME")"
    printf '  "kubectl_version": %s,\n' "$(jstr "$cli_ver")"
    printf '  "server_version": %s,\n' "$(jstr "$srv_ver")"
    printf '  "elbencho_version": %s,\n' "$(jstr "$eb_ver")"
    printf '  "image": %s,\n' "$(jstr "$img")"

    printf '  "params": {\n'
    first=1
    for v in "${PARAM_KEYS[@]}" DATASET_BYTES; do
      if [ -n "${!v:-}" ]; then
        if [ "$first" = 0 ]; then printf ',\n'; fi
        first=0
        printf '    %s: %s' "$(jstr "$v")" "$(jstr "${!v}")"
      fi
    done
    if [ "${AIO_EMULATE:-0}" = 1 ]; then
      if [ "$first" = 0 ]; then printf ',\n'; fi
      printf '    "AIO_EMULATED": "1"'
    fi
    printf '\n  },\n'

    if [ -n "$sc_raw" ]; then
      local scn scp scr scb
      IFS=$'\037' read -r scn scp scr scb < <(printf '%s\n' "$sc_raw" | tr '\t' '\037')
      printf '  "storage_class": {"name": %s, "provisioner": %s, "reclaim_policy": %s, "volume_binding_mode": %s},\n' \
        "$(jstr "${scn:-$sc_name}")" "$(jstr "${scp:-}")" "$(jstr "${scr:-}")" "$(jstr "${scb:-}")"
    elif [ -n "$sc_name" ]; then
      printf '  "storage_class": {"name": %s, "provisioner": "", "reclaim_policy": "", "volume_binding_mode": ""},\n' "$(jstr "$sc_name")"
    else
      printf '  "storage_class": null,\n'
    fi

    printf '  "pvcs": [\n'
    first=1
    while IFS=$'\037' read -r pn pu pv psc pcap pmode pvr pvcap; do
      [ -n "${pn:-}" ] || continue
      if [ "$first" = 0 ]; then printf ',\n'; fi
      first=0
      printf '    {"name": %s, "uid": %s, "volume": %s, "storage_class": %s, "capacity": %s, "volume_mode": %s, "pv_reclaim_policy": %s, "pv_capacity": %s}' \
        "$(jstr "$pn")" "$(jstr "${pu:-}")" "$(jstr "${pv:-}")" "$(jstr "${psc:-}")" "$(jstr "${pcap:-}")" "$(jstr "${pmode:-}")" "$(jstr "${pvr:-}")" "$(jstr "${pvcap:-}")"
    done < <(printf '%s\n' "$pvc_raw" | tr '\t' '\037')
    printf '\n  ],\n'

    printf '  "nodes": [\n'
    first=1
    while IFS=$'\037' read -r nn nk no nc nm; do
      [ -n "${nn:-}" ] || continue
      if [ "$first" = 0 ]; then printf ',\n'; fi
      first=0
      printf '    {"name": %s, "kernel": %s, "os_image": %s, "cpu_capacity": %s, "memory_capacity": %s}' \
        "$(jstr "$nn")" "$(jstr "${nk:-}")" "$(jstr "${no:-}")" "$(jstr "${nc:-}")" "$(jstr "${nm:-}")"
    done < <(printf '%s\n' "$nodes_raw" | tr '\t' '\037')
    printf '\n  ],\n'

    printf '  "mounts_total": %d,\n' "$mounts_total"
    printf '  "mounts": [\n'
    first=1
    if [ -s "$mfile" ]; then
      while IFS=$'\037' read -r mp mn ms mf mo mv mnc mrs mws mpr mad; do
        [ -n "${mp:-}" ] || continue
        if [ "$first" = 0 ]; then printf ',\n'; fi
        first=0
        printf '    {"pod": %s, "node": %s, "source": %s, "fstype": %s, "options": %s, "vers": %s, "nconnect": %s, "rsize": %s, "wsize": %s, "proto": %s, "addr": %s}' \
          "$(jstr "$mp")" "$(jstr "${mn:-}")" "$(jstr "${ms:-}")" "$(jstr "${mf:-}")" "$(jstr "${mo:-}")" \
          "$(jstr "${mv:-}")" "$(jstr "${mnc:-}")" "$(jstr "${mrs:-}")" "$(jstr "${mws:-}")" "$(jstr "${mpr:-}")" "$(jstr "${mad:-}")"
      done < <(LC_ALL=C sort "$mfile" | tr '\t' '\037')
    fi
    printf '\n  ],\n'

    printf '  "clock_skew_s": [\n'
    first=1
    if [ -s "$sfile" ]; then
      while IFS=$'\t' read -r sn sp sk; do
        [ -n "${sn:-}" ] || continue
        if ! [[ ${sk:-} =~ ^-?[0-9]+$ ]]; then continue; fi
        if [ "$first" = 0 ]; then printf ',\n'; fi
        first=0
        printf '    {"node": %s, "pod": %s, "skew_s": %s}' "$(jstr "$sn")" "$(jstr "${sp:-}")" "$sk"
      done < <(LC_ALL=C sort "$sfile")
    fi
    printf '\n  ]\n'
    printf '}\n'
  } > "$tmp"
  mv "$tmp" "$out"
  rm -f "$mfile" "$sfile"
  return 0
}

aio_preflight
write_env_json
RUN_FAILED=""   # set by a test that keeps going after a failed phase, so that finish() still saves the others
run_test
finish
[ -z "$RUN_FAILED" ] || die "phase '$RUN_FAILED' failed (see above); the results of the other phases are saved"
