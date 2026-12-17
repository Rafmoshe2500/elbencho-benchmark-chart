# Help renderer backed by benchmarks/lib/params.txt (single source of truth).
# Sourced by run.sh, run-suite.sh, compare.sh, cleanup.sh and package.sh.
# Caller must set BENCH_DIR (the benchmarks/ directory).

# Print help mode found in args: "basic", "adv", or "" (none).
help_flag_in() {
  local a mode=""
  for a in "$@"; do
    case "$a" in
      --help-adv) echo adv; return 0 ;;
      -h|--help)  mode=basic ;;
    esac
  done
  echo "$mode"
  return 0
}

# Render selected parameter names from params.txt in the requested order.
help_print_names() {   # help_print_names <space-separated names>
  local pf="$BENCH_DIR/lib/params.txt"
  awk -F'|' -v want="$1" '
    BEGIN { n = split(want, ord, " ") }
    /^[[:space:]]*($|#)/ { next }
    { gsub(/\r$/, ""); def[$1] = $2; desc[$1] = $4 }
    END {
      for (i = 1; i <= n; i++) {
        k = ord[i]
        if (k in def) printf "  %-22s %-28s %s\n", k, def[k], desc[k]
      }
    }' "$pf"
}

# Render the full parameter catalogue grouped by area (in file order of groups).
help_print_all() {
  local pf="$BENCH_DIR/lib/params.txt"
  echo
  echo "Full parameter catalogue (source: benchmarks/lib/params.txt):"
  echo "  NAME                   DEFAULT                      DESCRIPTION"
  awk -F'|' '
    /^[[:space:]]*($|#)/ { next }
    {
      gsub(/\r$/, "")
      g = $3
      if (!(g in seen)) { seen[g] = 1; grp[++ng] = g }
      c = ++cnt[g]
      lines[g, c] = sprintf("  %-22s %-28s %s", $1, $2, $4)
    }
    END {
      for (i = 1; i <= ng; i++) {
        g = grp[i]
        printf "\n[%s]\n", g
        for (j = 1; j <= cnt[g]; j++) print lines[g, j]
      }
    }' "$pf"
}

help_test_desc() {   # help_test_desc <test-id> -> "<slug>|<summary>"
  case "$1" in
    01) echo "write-iops|Max random write IOPS (4k, O_DIRECT; S3: PUT of OBJ_SIZE objects)" ;;
    02) echo "read-iops|Max random read IOPS (4k, O_DIRECT; S3: random-object GET with --s3randobj --s3fastget)" ;;
    03) echo "write-throughput|Max sequential write throughput (1m; S3: 256m objects, 16m parts)" ;;
    04) echo "read-throughput|Max sequential read throughput (1m; S3: 256m objects, 16m ranges)" ;;
    05) echo "mix70-32k-128k|70/30 random read/write mix, 32k/64k/128k blocks/objects" ;;
    06) echo "mix70-4k|70/30 random read/write mix, 4k (S3: 1k/2k/4k objects)" ;;
    07) echo "mix70-256k-1m|70/30 random read/write mix, 256k/512k/1m blocks/objects" ;;
    08) echo "single-target-read-iops|Random read IOPS with all pods sharing one target/bucket" ;;
    09) echo "single-target-write-iops|Random write IOPS with all pods sharing one target/bucket" ;;
    10) echo "latency-qd1|Single-request (QD1) read + write latency on first LAT_PODS daemons" ;;
    11) echo "metadata|Metadata create / stat (and list on S3) / delete of empty files/objects" ;;
    12) echo "scaling-sweep|Sweep SWEEP_TEST over pods/threads/iodepth/nconnect/dataset size" ;;
    14) echo "ai-training|AI training simulation (MLPerf-style epochs + sync/async checkpoint + restore)" ;;
    15) echo "ai-inference|AI inference simulation (cold model load + RAG lookup + KV-cache offload)" ;;
    16) echo "range-read|S3 random byte-range GETs inside large objects (Parquet/ORC pattern)" ;;
    17) echo "find-max|Growing load ladder stopping at latency target, saturation or client/net limit" ;;
    18) echo "put-get-delete-matrix|S3 PUT/GET/DELETE matrix across pods x threads x large/small objects" ;;
    19) echo "latency-curve|Latency at CURVE_PCTS % of the unlimited (100%) maximum rate" ;;
    pgd) echo "put-get-delete|Single cell of the S3 matrix (test 18)" ;;
    deploy) echo "deploy|Deploy daemons and controller only (for running elbencho by hand)" ;;
    *) echo "" ;;
  esac
}

help_proto_conn() {   # help_proto_conn <proto> -> example connection args
  case "$1" in
    raw-block) echo "STORAGE_CLASS=my-block-sc" ;;
    xfs)       echo "STORAGE_CLASS=my-xfs-sc" ;;
    nfs)       echo "NFS_SERVER=10.0.0.10 NFS_PATH=/export/bench" ;;
    s3)        echo "S3_ENDPOINT=http://minio:9000 S3_SECRET_NAME=s3-creds" ;;
    *)         echo "STORAGE_CLASS=my-block-sc" ;;
  esac
}

help_precedence() {
  echo "Precedence (highest to lowest): CLI KEY=VALUE > environment > PROFILE > protocol/test defaults > global defaults."
}

help_run() {   # help_run <basic|adv> [proto] [test]
  local mode=${1:-basic} proto=${2:-} tid=${3:-} info="" slug="" desc="" conn="" cmd=""
  if [ -n "$proto" ] && [ ! -f "$BENCH_DIR/$proto/profile.env" ]; then
    proto=""
  fi
  if [ -n "$tid" ]; then
    info=$(help_test_desc "$tid")
    if [ -n "$info" ]; then
      slug=${info%%|*}; desc=${info#*|}
    fi
  fi
  conn=$(help_proto_conn "$proto")
  if [ "$tid" = deploy ]; then
    echo "Usage: ./benchmarks/deploy.sh <nfs|xfs|raw-block|s3> [KEY=VALUE ...]"
    echo "  $desc"
    cmd="./benchmarks/deploy.sh ${proto:-raw-block}"
  elif [ -n "$proto" ] && [ -n "$slug" ] && [ -f "$BENCH_DIR/$proto/$tid-$slug.sh" ]; then
    echo "Usage: ./benchmarks/$proto/$tid-$slug.sh [KEY=VALUE ...]"
    echo "  $proto test $tid ($slug): $desc"
    cmd="./benchmarks/$proto/$tid-$slug.sh"
  elif [ -n "$proto" ]; then
    echo "Usage: ./benchmarks/lib/run.sh $proto <test-id> [KEY=VALUE ...]"
    echo "  Available tests for $proto: $(cd "$BENCH_DIR/$proto" && LC_ALL=C ls -1 [0-9][0-9]-*.sh | cut -c1-2 | tr '\n' ' ')"
    cmd="./benchmarks/lib/run.sh $proto 02"
  else
    echo "Usage: ./benchmarks/lib/run.sh <nfs|xfs|raw-block|s3> <test-id> [KEY=VALUE ...]"
    echo "  Also invoked via per-protocol wrappers ./benchmarks/<proto>/NN-name.sh [KEY=VALUE ...]."
    cmd="./benchmarks/raw-block/02-read-iops.sh"
  fi
  echo
  echo "Key parameters (pass as KEY=VALUE args or environment variables):"
  echo "  NAME                   DEFAULT                      DESCRIPTION"
  case "$proto" in
    raw-block|xfs) help_print_names "STORAGE_CLASS" ;;
    nfs)           help_print_names "NFS_SERVER NFS_PATH NFS_STORAGE_CLASS" ;;
    s3)            help_print_names "S3_ENDPOINT S3_SECRET_NAME" ;;
  esac
  help_print_names "PROFILE PODS THREADS IODEPTH BS DATASET_SIZE DURATION WARMUP REPEATS PREPARE KEEP PLAN"
  echo
  help_precedence
  echo "Profiles: quick (10s/60s, 1 rep, TESTS=sanity), standard (30s/300s), research (60s/600s, 3 reps, 60s cooldown, PRECOND=steady on raw-block only)."
  echo
  echo "Examples:"
  if [ -z "$proto" ] && [ -z "$tid" ]; then
    echo "  ./benchmarks/raw-block/02-read-iops.sh STORAGE_CLASS=array-a PROFILE=quick PLAN=1"
    echo "  ./benchmarks/nfs/04-read-throughput.sh NFS_SERVER=10.0.0.10 NFS_PATH=/export PODS=4 PROFILE=standard"
    echo "  ./benchmarks/s3/17-find-max.sh S3_ENDPOINT=http://minio:9000 S3_SECRET_NAME=s3-creds SWEEP_TEST=02"
  elif [ "$tid" = 18 ]; then
    echo "  $cmd $conn PLAN=1"
    echo "  $cmd $conn MATRIX_PODS=\"1 4 16\" MATRIX_THREADS=\"1 4 16\" DURATION=300"
    echo "  $cmd $conn MATRIX_DELETE=end MATRIX_RESUME=matrix-20261217-101500"
  elif [ "$tid" = 17 ] || [ "$tid" = 12 ]; then
    echo "  $cmd $conn SWEEP_TEST=02 PROFILE=quick PLAN=1"
    echo "  $cmd $conn SWEEP_TEST=01 PODS=auto DURATION=120"
    echo "  $cmd $conn SWEEP_TEST=02 SWEEP_PODS=\"4 2 1\" REPEATS=3"
  elif [ "$tid" = 19 ]; then
    echo "  $cmd $conn SWEEP_TEST=02 PODS=4 PLAN=1"
    echo "  $cmd $conn SWEEP_TEST=02 PODS=4 PROFILE=quick"
    echo "  $cmd $conn SWEEP_TEST=03 PODS=4 CURVE_PCTS=\"20 40 60 80 90 95\""
  else
    echo "  $cmd $conn PROFILE=quick PLAN=1"
    echo "  $cmd $conn PODS=4 PROFILE=standard"
    echo "  $cmd $conn PODS=4 PROFILE=research DATASET_SIZE=4t"
  fi
  echo
  echo "Run with --help-adv for the full parameter catalogue, or see benchmarks/README.md."
  if [ "$mode" = adv ]; then
    help_print_all
  fi
  return 0
}

help_suite() {   # help_suite <basic|adv> [proto]
  local mode=${1:-basic} proto=${2:-}
  if [ -n "$proto" ] && [ ! -f "$BENCH_DIR/$proto/profile.env" ]; then proto=""; fi
  echo "Usage: ./benchmarks/run-suite.sh <nfs|xfs|raw-block|s3> [TESTS=\"...\"] [KEY=VALUE ...]"
  echo "  Runs multiple tests of one protocol in sequence, reusing the deployment and datasets."
  if [ -n "$proto" ]; then
    echo "  Tests for $proto: $(cd "$BENCH_DIR/$proto" && LC_ALL=C ls -1 [0-9][0-9]-*.sh | sed 's/\.sh$//' | tr '\n' ' ')"
  fi
  echo
  echo "Key parameters:"
  echo "  NAME                   DEFAULT                      DESCRIPTION"
  help_print_names "TESTS PROFILE PLAN CONTINUE REST PODS DATASET_SIZE DURATION WARMUP REPEATS COOLDOWN PREPARE KEEP"
  echo
  echo "TESTS aliases: all (01..11, +16 on s3), sanity (01 02 03 04 10), iops, bw, throughput, latency (10), mixed."
  echo "Also accepts numbers (01 02), wrapper names (read-iops), and globs (\"read-*\", \"*read*\", \"ai-*\")."
  help_precedence
  echo
  echo "Examples:"
  local conn p=${proto:-raw-block}
  conn=$(help_proto_conn "$p")
  echo "  ./benchmarks/run-suite.sh $p $conn PROFILE=quick PLAN=1"
  echo "  ./benchmarks/run-suite.sh $p $conn TESTS=\"read-* latency\" PODS=4 CONTINUE=1"
  echo "  ./benchmarks/run-suite.sh $p $conn TESTS=sanity PODS=auto PROFILE=research"
  echo
  echo "Run with --help-adv for the full parameter catalogue, or see benchmarks/README.md."
  if [ "$mode" = adv ]; then help_print_all; fi
  return 0
}

help_compare() {   # help_compare <basic|adv> [proto]
  local mode=${1:-basic} proto=${2:-}
  if [ -n "$proto" ] && [ ! -f "$BENCH_DIR/$proto/profile.env" ]; then proto=""; fi
  echo "Usage: ./benchmarks/compare.sh <raw-block|xfs|nfs|s3> TARGETS=\"a=<val> b=<val>\" [ITEMS=\"...\"] [KEY=VALUE ...]"
  echo "  Compares two or more storage targets side by side with identical settings and load generators."
  echo
  echo "Key parameters:"
  echo "  NAME                   DEFAULT                      DESCRIPTION"
  help_print_names "TARGETS COMPARE_VAR ITEMS ROUNDS ARGS_<label> PROFILE PLAN PODS DATASET_SIZE DURATION LAT_READ LAT_WRITE"
  echo
  help_precedence
  echo
  echo "Examples:"
  echo "  ./benchmarks/compare.sh raw-block TARGETS=\"a=sc-a b=sc-b\" PROFILE=quick PLAN=1"
  echo "  ./benchmarks/compare.sh nfs TARGETS=\"old=10.0.0.10 new=10.0.0.20\" ARGS_old=\"NFS_PATH=/v1\" ARGS_new=\"NFS_PATH=/v2\" ROUNDS=3"
  echo "  ./benchmarks/compare.sh s3 TARGETS=\"minio=http://minio:9000 rgw=http://rgw:8080\" S3_SECRET_NAME=s3-creds ITEMS=\"max:01 max:02 04\""
  echo
  echo "Run with --help-adv for the full parameter catalogue, or see benchmarks/README.md."
  if [ "$mode" = adv ]; then help_print_all; fi
  return 0
}

help_cleanup() {   # help_cleanup <basic|adv>
  local mode=${1:-basic}
  echo "Usage: ./benchmarks/cleanup.sh <nfs|xfs|raw-block|s3|all> [KEY=VALUE ...]"
  echo "  Removes benchmark Helm deployments, their PVCs and static NFS PVs."
  echo "  S3 buckets and objects are NOT deleted (they live outside the cluster)."
  echo
  echo "Parameters:"
  echo "  NAME                   DEFAULT                      DESCRIPTION"
  help_print_names "NAMESPACE RELEASE_PREFIX RELEASES DELETE_NAMESPACE"
  echo
  echo "Examples:"
  echo "  ./benchmarks/cleanup.sh raw-block"
  echo "  ./benchmarks/cleanup.sh raw-block RELEASE_PREFIX=cmp-arraya"
  echo "  ./benchmarks/cleanup.sh all DELETE_NAMESPACE=1"
  echo
  echo "Run with --help-adv for the full suite parameter catalogue, or see benchmarks/README.md."
  if [ "$mode" = adv ]; then help_print_all; fi
  return 0
}

help_package() {   # help_package <basic|adv>
  local mode=${1:-basic}
  echo "Usage: ./benchmarks/package.sh <run dir | sweep id | date> [OUT=<path>] [RESULTS_DIR=<dir>]"
  echo "  Bundles benchmark results into a .tar.gz (or staging dir if tar is absent) with a SHA-256 MANIFEST."
  echo "  Skips bulky job/tree files and refuses to bundle if any literal secret is detected."
  echo
  echo "Targets:"
  echo "  <run dir>   Path to a single run directory (e.g. benchmarks/results/raw-block/02-read-iops/<ts>)"
  echo "  <sweep id>  sweep-*, curve-*, rep-*, matrix-*, or compare-* ID under RESULTS_DIR"
  echo "  <date>      YYYYMMDD, YYYY-MM-DD, or YYYYMMDD-HHMMSS prefix under RESULTS_DIR"
  echo
  echo "Parameters (also reads S3_SECRET_KEY, AWS_SECRET_ACCESS_KEY, PROM_TOKEN to scan for leaks; for S3 runs the"
  echo "  secret is read from the run's Kubernetes Secret with kubectl, and the bundle is refused if it is unknown):"
  echo "  NAME                   DEFAULT                      DESCRIPTION"
  help_print_names "OUT RESULTS_DIR ALLOW_UNSCANNED"
  echo
  echo "Examples:"
  echo "  ./benchmarks/package.sh benchmarks/results/raw-block/02-read-iops/20261217-103418"
  echo "  ./benchmarks/package.sh compare-20261217-103832"
  echo "  ./benchmarks/package.sh 2026-12-17 OUT=/tmp/bench-20261217.tar.gz"
  echo
  echo "Run with --help-adv for the full suite parameter catalogue, or see benchmarks/README.md."
  if [ "$mode" = adv ]; then help_print_all; fi
  return 0
}
