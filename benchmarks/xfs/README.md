# XFS on block storage: how to run every test

Every daemon gets its own PVC from `STORAGE_CLASS`, formatted as XFS and mounted at `/data` (the runner verifies that `/data` is really XFS). For CSI drivers, set `parameters: {csi.storage.k8s.io/fstype: xfs}` in the StorageClass. Single tests (`08`, `09`) use a second deployment (`eb-xfs-single`) sharing one PVC (same node for RWO; `ACCESS_MODE=ReadWriteMany` to spread).

For shared defaults, profiles (`PROFILE=quick|standard|research`), dry runs (`PLAN=1`), symbolic `TESTS`, `--help`/`--help-adv`, parameter precedence, and result files, see [../README.md](../README.md#quick-start) and [Shared defaults](../README.md#shared-defaults).

## Connection (needed by every command)

```bash
B="STORAGE_CLASS=my-xfs-sc"
```

| Key | Default | Meaning |
|---|---|---|
| `STORAGE_CLASS` | – (required) | formats volumes as XFS |
| `ACCESS_MODE` | ReadWriteOnce | `ReadWriteMany` lets tests 08/09 spread over nodes |
| `PVC_SIZE` | sized for the dataset | volume per daemon; larger existing volumes are reused |

## Protocol defaults and notes

Everything not listed here uses the [shared defaults](../README.md#shared-defaults).

| | Default | Change with |
|---|---|---|
| preconditioning | `fill` (1× 1m sequential write) | `PRECOND=none`, `seq2x` (2× 128k), `steady` (SNIA SSS PTS; `PRECOND_BS`, `PRECOND_ROUND_S`, `PRECOND_MAX_ROUNDS`) |
| dataset | `4t` total; `FILE_SIZE=64g` (`DATASET_SIZE / PODS / 64g` files per pod) | `DATASET_SIZE=10t`, `FILE_SIZE=16g` |
| latency target, avg/p99 ms | read `2/5`, write `2/10` (03, 04, 07: × 10) | `LAT_READ=1/4 LAT_WRITE=-/8` |

- **Prepare & validation:** written once per deployment (`-b 1m --direct --trunctosize`); reused after checking `/data/f1` and `/data/fN` sizes (sampled up to 32 pods). `PRECOND=seq2x` and `PRECOND=steady` write `precond.txt` (ignored by test 03 with `WRITE_MODE=fresh`).
- **`PROFILE=research`:** applies `WARMUP=60`, `DURATION=600`, `REPEATS=3`, `COOLDOWN=60`, `CLIENT_CPU=1`. `PRECOND=steady` from the profile is `raw-block` only (skipped on XFS unless you pass `PRECOND=steady` explicitly).

## Quick start and sample output

```bash
./benchmarks/xfs/02-read-iops.sh --help                          # key options (--help-adv for all)
./benchmarks/xfs/02-read-iops.sh $B PROFILE=quick PLAN=1         # preview without touching the cluster
./benchmarks/run-suite.sh xfs $B PROFILE=quick                   # sanity set (01 02 03 04 10), 10s/60s
./benchmarks/run-suite.sh xfs $B TESTS="bw mixed" PLAN=1         # symbolic selection
```

Sample `PLAN=1` output (existing 5Gi PVCs and 64 MiB `seq2x`-preconditioned dataset reused, no cluster writes):

```
=== PLAN: xfs 02-read-iops ===
Deployment:
  namespace:       elbencho-bench
  release:         eb-xfs (layout: multi, instances/pod: 1)
  pods:            2 (spread: preferred, tolerate_all: 0)
  cpu / memory:    <unset> (limit: 0) / <unset>
  StorageClass:    local-xfs (access: ReadWriteOnce)
  PVC size:        5Gi (reuse existing 5Gi on 'local-xfs')
  AIO:             auto (not probed in PLAN=1; assumes native)
  keep:            1
  rendered values: ok (17 lines)
Dataset:
  size:            64.0 MiB (1 file(s) of 32m per daemon)
  mode:            PREPARE=auto  PRECOND=fill  WRITE_MODE=overwrite
  prepare:         no (marker matches files=1,size=32m, precond=seq2x; files not exec-verified in PLAN=1)
Commands:
   1. [read-iops-warmup] (warmup, 30s) elbencho --hosts "$ELBENCHO_HOSTS" -r --rand -b 4k -t 16 --iodepth 16 -s 32m --direct --nosvcshare --timelimit 30 --infloop /data/f1
   2. [read-iops] (measured, 300s) elbencho --hosts "$ELBENCHO_HOSTS" --lat --latpercent --latpercent9s 2 -r --rand -b 4k -t 16 --iodepth 16 -s 32m --direct --nosvcshare --timelimit 300 --infloop /data/f1
Estimated total time: 5m 30s (330s) + deploy/overhead
```

## The tests

See [The tests](../README.md#the-tests) for the full overview.

### 01 – Max write IOPS
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16` (256 IOs in flight per pod, `--direct`).

```bash
./benchmarks/xfs/01-write-iops.sh $B PODS=4
./benchmarks/xfs/01-write-iops.sh $B PODS=auto THREADS=16 IODEPTH=32
./benchmarks/xfs/01-write-iops.sh $B PODS=4 BS=8k DURATION=1800   # steady state of the flash
./benchmarks/xfs/01-write-iops.sh $B PODS=4 PRECOND=steady       # SNIA SSS PTS random-write preconditioning
```

### 02 – Max read IOPS
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/xfs/02-read-iops.sh $B PODS=4
./benchmarks/xfs/02-read-iops.sh $B PODS=auto IODEPTH=64
./benchmarks/xfs/02-read-iops.sh $B PODS=4 DATASET_SIZE=8t   # a dataset far beyond the cache
```

### 03 – Max write throughput
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4` (sequential; supports `WRITE_MODE=fresh`).

```bash
./benchmarks/xfs/03-write-throughput.sh $B PODS=4
./benchmarks/xfs/03-write-throughput.sh $B PODS=auto BS=4m
./benchmarks/xfs/03-write-throughput.sh $B PODS=4 BLOCKVARPCT=50   # 2:1 compressible data
./benchmarks/xfs/03-write-throughput.sh $B PODS=4 WRITE_MODE=fresh  # new files (allocation) instead of rewriting the prepared ones
```

### 04 – Max read throughput
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4` (sequential).

```bash
./benchmarks/xfs/04-read-throughput.sh $B PODS=4
./benchmarks/xfs/04-read-throughput.sh $B PODS=auto BS=4m IODEPTH=8
```

### 05 – 70/30 mix, 32k-128k
Defaults: `BS_MIX=32k:1,64k:1,128k:1` `READ_PCT=70` `THREADS=16` `IODEPTH=8` (`--rwmixpct`).

```bash
./benchmarks/xfs/05-mix70-32k-128k.sh $B PODS=4
./benchmarks/xfs/05-mix70-32k-128k.sh $B PODS=4 READ_PCT=80 BS_MIX="16k:2,64k:1"
```

### 06 – 70/30 mix, 4k
Defaults: `BS_MIX=4k` `READ_PCT=70` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/xfs/06-mix70-4k.sh $B PODS=4
./benchmarks/xfs/06-mix70-4k.sh $B PODS=4 READ_PCT=50
```

### 07 – 70/30 mix, 256k-1m
Defaults: `BS_MIX=256k:1,512k:1,1m:1` `THREADS=8` `IODEPTH=4`.

```bash
./benchmarks/xfs/07-mix70-256k-1m.sh $B PODS=4
```

### 08 – Read IOPS on one target
All pods share one PVC (RWO: same node; `ACCESS_MODE=ReadWriteMany` to spread). Defaults: as 02.

```bash
./benchmarks/xfs/08-single-target-read-iops.sh $B PODS=4
```

### 09 – Write IOPS on one target
Same as 08, for writes. Defaults: as 01.

```bash
./benchmarks/xfs/09-single-target-write-iops.sh $B PODS=4
```

### 10 – Latency at queue depth 1
Defaults: `BS=4k`, `LAT_PODS=1` (set `LAT_PODS=all` for 1 stream per daemon), 1 thread, QD1.

```bash
./benchmarks/xfs/10-latency-qd1.sh $B PODS=4               # 1 active daemon (true QD1)
./benchmarks/xfs/10-latency-qd1.sh $B PODS=4 BS=16k
./benchmarks/xfs/10-latency-qd1.sh $B PODS=4 LAT_PODS=all  # 1 stream on every daemon
```

### 11 – Metadata
Create, stat and delete empty files and directories (on local XFS, `stat` hits the kernel inode cache; see [Metadata](../README.md#metadata-test-11)). Defaults: `META_FILES=10000`, `THREADS=16`, `META_DIRS` = 1 per 1000 files.

```bash
./benchmarks/xfs/11-metadata.sh $B PODS=4
./benchmarks/xfs/11-metadata.sh $B PODS=4 META_FILES=10000 META_DIRS=1   # large directories
./benchmarks/xfs/11-metadata.sh $B PODS=4 META_FILES=10000 META_DIRS=1000   # many small directories
```

### 17 – Find the maximum within the latency target
IODEPTH ladder `1 … 128` (03/04/07: `1 … 32`), `PODS=auto`, `CPU=auto`, `FIND_REFINE=2`; see [Finding the maximum](../README.md#finding-the-maximum).

```bash
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=01     # max write IOPS
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=02     # max read IOPS
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=03     # max write throughput
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=04     # max read throughput
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=02 LAT_READ=1/3 DURATION=120     # own target, 2-min steps
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=01 THREADS=32 SWEEP_IODEPTH="8 16 32 64 128 256"     # own ladder
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=02 LAT_READ=1/3 FIND_REFINE=3        # 3 bisection steps after the target was missed
./benchmarks/xfs/17-find-max.sh $B SWEEP_TEST=04 NET_GBPS=25                         # stop when a node's NIC (25 Gbit/s) is full
```

### 19 – Latency curve
Defaults here: `THREADS=32 IODEPTH=1` (keep `IODEPTH=1` to avoid rate-limiter bursts); see [Latency vs. load](../README.md#latency-vs-load-test-19) for the sample table and methodology.

```bash
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=02 THREADS=32 IODEPTH=1            # 4k random read at 10 25 50 75 90 % of the max
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=01 THREADS=32 IODEPTH=1            # 4k random write
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=05 THREADS=16 IODEPTH=1 CURVE_PCTS="25 50 75 90 95"   # 70/30 mix
```

### 12 – Sweeps
`SWEEP_PODS` defaults to `1 2 4 8` (pass it even for a fixed pod count); see [Sweeps](../README.md#sweeps-test-12).

```bash
./benchmarks/xfs/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS="8 4 2 1"                        # load generators
./benchmarks/xfs/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_THREADS="8 16 32 64"     # threads
./benchmarks/xfs/12-scaling-sweep.sh $B SWEEP_TEST=01 SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8 16 32 64 128"   # queue depth
./benchmarks/xfs/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g"  # where the cache ends
```

## Several tests, comparisons, by hand

```bash
# all basic tests (01..11) on one deployment, one after the other
./benchmarks/run-suite.sh xfs $B PODS=auto
./benchmarks/run-suite.sh xfs $B TESTS="01 02 03 04" PODS=auto CONTINUE=1

# side-by-side comparison (ROUNDS=3 interleaves A/B/A/B)
./benchmarks/compare.sh xfs TARGETS="arrayA=sc-array-a arrayB=sc-array-b" ROUNDS=3

# bundle a run, sweep, or date with SHA-256 MANIFEST (checks for literal secrets)
./benchmarks/package.sh benchmarks/results/xfs/02-read-iops/<timestamp>

# only deploy the pods and run elbencho yourself
./benchmarks/deploy.sh xfs $B PODS=auto

# remove the deployments and volumes of this protocol
./benchmarks/cleanup.sh xfs
```
