# NFS: how to run every test

All daemons mount the same export at `/data` (the chart creates a static PV with your mount options). Multi tests (`01`–`07`) give each daemon its own subdirectory (`subPathExpr`); single tests (`08`, `09`) and AI tests (`14`, `15`) share one directory on a second deployment (`eb-nfs-single`). Alternative: `NFS_STORAGE_CLASS=<an RWX StorageClass>` (mount options then come from the StorageClass).

For shared defaults, profiles (`PROFILE=quick|standard|research`), dry runs (`PLAN=1`), symbolic `TESTS`, `--help`/`--help-adv`, parameter precedence, and result files, see [../README.md](../README.md#quick-start) and [Shared defaults](../README.md#shared-defaults).

## Connection (needed by every command)

```bash
N="NFS_SERVER=10.0.0.10 NFS_PATH=/export/bench"
```

| Key | Default | Meaning |
|---|---|---|
| `NFS_SERVER` / `NFS_PATH` | – / `/` | the export |
| `NFS_VERS` | 4.1 | `3`, `4.0`, `4.1`, `4.2` |
| `NCONNECT` | 8 | TCP connections per mount (0 = off); changing it restarts the daemons |
| `RSIZE` / `WSIZE` | 1048576 | try 65536 for small random IO |
| `NFS_EXTRA_OPTS` | hard | more mount options, e.g. `hard,noatime` |
| `NFS_STORAGE_CLASS` | – | instead of `NFS_SERVER`: an existing RWX StorageClass |

## Protocol defaults and notes

Everything not listed here uses the [shared defaults](../README.md#shared-defaults).

| | Default | Change with |
|---|---|---|
| dataset | `4t` total; `FILE_SIZE=64g` (`DATASET_SIZE / PODS / 64g` files per pod) | `DATASET_SIZE=10t`, `FILE_SIZE=16g` |
| latency target, avg/p99 ms | read `2/5`, write `5/15` (03, 04, 07: × 10) | `LAT_READ=1/4 LAT_WRITE=-/8` |
| `META_NOCACHE` (test 11) | `1` (`actimeo=0,lookupcache=none` in `NFS_SERVER` mode) | `META_NOCACHE=0` |

- **Prepare & validation:** written once per deployment (`-b 1m --direct --trunctosize`); reused after checking `/data/f1` and `/data/fN` sizes (sampled up to 32 pods). On mismatch, the runner warns and re-prepares.
- **Provenance:** `env.json` records each sampled pod's actual `/proc/mounts` line for `/data` (negotiated `vers`, `nconnect`, `rsize`, `wsize`, `proto`, `addr`) and node clock skew.
- **`PROFILE=research`:** applies `WARMUP=60`, `DURATION=600`, `REPEATS=3`, `COOLDOWN=60`, `CLIENT_CPU=1` (`PRECOND=steady` is skipped because it is `raw-block` only).

## Quick start and sample output

```bash
./benchmarks/nfs/02-read-iops.sh --help                          # key options (--help-adv for all)
./benchmarks/nfs/02-read-iops.sh $N PROFILE=quick PLAN=1         # preview without touching the cluster
./benchmarks/run-suite.sh nfs $N PROFILE=quick                   # sanity set (01 02 03 04 10), 10s/60s
./benchmarks/run-suite.sh nfs $N TESTS="read-* latency" PLAN=1   # symbolic selection
```

Sample `PLAN=1` output (existing 64 MiB dataset marker reused, no cluster writes or `kubectl exec`):

```
=== PLAN: nfs 02-read-iops ===
Deployment:
  namespace:       elbencho-bench
  release:         eb-nfs (layout: multi, instances/pod: 2)
  pods:            2 (spread: preferred, tolerate_all: 0)
  cpu / memory:    <unset> (limit: 0) / <unset>
  StorageClass:    static NFS PV (10.96.214.235:/)
  mount options:   nfsvers=4.1,rsize=1048576,wsize=1048576,nconnect=8,hard
  PVC size:        500Gi (nominal)
  AIO:             auto (not probed in PLAN=1; assumes native)
  keep:            1
  rendered values: ok (19 lines)
Dataset:
  size:            64.0 MiB (2 file(s) of 16m per daemon)
  mode:            PREPARE=auto  PRECOND=fill  WRITE_MODE=overwrite
  prepare:         no (marker matches files=2,size=16m; files not exec-verified in PLAN=1)
Commands:
   1. [read-iops-warmup] (warmup, 30s) elbencho --hosts "$ELBENCHO_HOSTS" -r --rand -b 4k -t 16 --iodepth 16 -s 16m --direct --nosvcshare --timelimit 30 --infloop /data/f\[1-2\]
   2. [read-iops] (measured, 300s) elbencho --hosts "$ELBENCHO_HOSTS" --lat --latpercent --latpercent9s 2 -r --rand -b 4k -t 16 --iodepth 16 -s 16m --direct --nosvcshare --timelimit 300 --infloop /data/f\[1-2\]
Estimated total time: 5m 30s (330s) + deploy/overhead
```

## The tests

See [The tests](../README.md#the-tests) for the full overview.

### 01 – Max write IOPS
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16` (256 IOs in flight per pod, `--direct`).

```bash
./benchmarks/nfs/01-write-iops.sh $N PODS=4
./benchmarks/nfs/01-write-iops.sh $N PODS=auto THREADS=16 IODEPTH=32
./benchmarks/nfs/01-write-iops.sh $N PODS=4 BS=8k DURATION=1800   # steady state of the flash
```

### 02 – Max read IOPS
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/nfs/02-read-iops.sh $N PODS=4
./benchmarks/nfs/02-read-iops.sh $N PODS=auto IODEPTH=64
./benchmarks/nfs/02-read-iops.sh $N PODS=4 DATASET_SIZE=8t   # a dataset far beyond the cache
```

### 03 – Max write throughput
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4` (sequential; supports `WRITE_MODE=fresh`).

```bash
./benchmarks/nfs/03-write-throughput.sh $N PODS=4
./benchmarks/nfs/03-write-throughput.sh $N PODS=auto BS=4m
./benchmarks/nfs/03-write-throughput.sh $N PODS=4 BLOCKVARPCT=50   # 2:1 compressible data
./benchmarks/nfs/03-write-throughput.sh $N PODS=4 WRITE_MODE=fresh  # new files (allocation) instead of rewriting the prepared ones
```

### 04 – Max read throughput
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4` (sequential).

```bash
./benchmarks/nfs/04-read-throughput.sh $N PODS=4
./benchmarks/nfs/04-read-throughput.sh $N PODS=auto BS=4m IODEPTH=8
```

### 05 – 70/30 mix, 32k-128k
Defaults: `BS_MIX=32k:1,64k:1,128k:1` `READ_PCT=70` `THREADS=16` `IODEPTH=8` (`--rwmixpct`).

```bash
./benchmarks/nfs/05-mix70-32k-128k.sh $N PODS=4
./benchmarks/nfs/05-mix70-32k-128k.sh $N PODS=4 READ_PCT=80 BS_MIX="16k:2,64k:1"
```

### 06 – 70/30 mix, 4k
Defaults: `BS_MIX=4k` `READ_PCT=70` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/nfs/06-mix70-4k.sh $N PODS=4
./benchmarks/nfs/06-mix70-4k.sh $N PODS=4 READ_PCT=50
```

### 07 – 70/30 mix, 256k-1m
Defaults: `BS_MIX=256k:1,512k:1,1m:1` `THREADS=8` `IODEPTH=4`.

```bash
./benchmarks/nfs/07-mix70-256k-1m.sh $N PODS=4
```

### 08 – Read IOPS on one target
All pods on the same files in one shared directory of the export (whole `DATASET_SIZE`). Defaults: as 02.

```bash
./benchmarks/nfs/08-single-target-read-iops.sh $N PODS=4
```

### 09 – Write IOPS on one target
Same as 08, for writes. Defaults: as 01.

```bash
./benchmarks/nfs/09-single-target-write-iops.sh $N PODS=4
```

### 10 – Latency at queue depth 1
Defaults: `BS=4k`, `LAT_PODS=1` (set `LAT_PODS=all` for 1 stream per daemon), 1 thread, QD1.

```bash
./benchmarks/nfs/10-latency-qd1.sh $N PODS=4               # 1 active daemon (true QD1)
./benchmarks/nfs/10-latency-qd1.sh $N PODS=4 BS=16k
./benchmarks/nfs/10-latency-qd1.sh $N PODS=4 LAT_PODS=all  # 1 stream on every daemon
```

### 11 – Metadata
Create, stat and delete empty files and directories. `META_NOCACHE=1` mounts with `actimeo=0,lookupcache=none` for this test only (in `NFS_SERVER` mode) so stats hit the server; see [Metadata](../README.md#metadata-test-11). Defaults: `META_FILES=10000`, `THREADS=16`, `META_DIRS` = 1 per 1000 files.

```bash
./benchmarks/nfs/11-metadata.sh $N PODS=4
./benchmarks/nfs/11-metadata.sh $N PODS=4 META_FILES=10000 META_DIRS=1   # large directories
./benchmarks/nfs/11-metadata.sh $N PODS=4 META_FILES=10000 META_DIRS=1000   # many small directories
./benchmarks/nfs/11-metadata.sh $N PODS=4 META_NOCACHE=0   # with the client cache, as applications see it
```

### 14 – AI training (MLPerf Storage style)
Shared export dataset + sync/async checkpoint + restore; see [AI workloads](../README.md#ai-workloads-tests-14-15). Defaults: `TRAIN_PRESET=resnet50`, `EPOCHS=3`, `TRAIN_THREADS=8`, `CKPT_SIZE=8g`.

```bash
./benchmarks/nfs/14-ai-training.sh $N PODS=8
./benchmarks/nfs/14-ai-training.sh $N PODS=8 TRAIN_PRESET=unet3d CKPT_MODE=async TRAIN_REQUIRED_MIBS=1500
./benchmarks/nfs/14-ai-training.sh $N PODS=8 TRAIN_PRESET=custom TRAIN_SAMPLES=500000 TRAIN_SIZE_MIX="64k:1,256k:2,1m:1"
```

### 15 – AI inference
`load`, `lookup` (QD1), and `kvcache` on the shared export; see [AI workloads](../README.md#ai-workloads-tests-14-15). Defaults: `MODEL_SIZE=16g`, `MODEL_SHARDS=4`, `LOAD_THREADS=16`, `INF_PHASES="load lookup kvcache"`.

```bash
./benchmarks/nfs/15-ai-inference.sh $N PODS=16
./benchmarks/nfs/15-ai-inference.sh $N PODS=16 MODEL_SIZE=140g MODEL_SHARDS=30
./benchmarks/nfs/15-ai-inference.sh $N PODS=8 INF_PHASES=lookup LOOKUP_THREADS=16
```

### 17 – Find the maximum within the latency target
IODEPTH ladder `1 … 128` (03/04/07: `1 … 32`), `PODS=auto`, `CPU=auto`, `FIND_REFINE=2`; see [Finding the maximum](../README.md#finding-the-maximum).

```bash
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=01     # max write IOPS
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=02     # max read IOPS
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=03     # max write throughput
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=04     # max read throughput
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=02 LAT_READ=1/3 DURATION=120     # own target, 2-min steps
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=01 THREADS=32 SWEEP_IODEPTH="8 16 32 64 128 256"     # own ladder
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=02 LAT_READ=1/3 FIND_REFINE=3        # 3 bisection steps after the target was missed
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=04 NET_GBPS=25                         # stop when a node's NIC (25 Gbit/s) is full
```

### 19 – Latency curve
Defaults here: `THREADS=32 IODEPTH=1` (keep `IODEPTH=1` to avoid rate-limiter bursts); see [Latency vs. load](../README.md#latency-vs-load-test-19) for the sample table and methodology.

```bash
./benchmarks/nfs/19-latency-curve.sh $N SWEEP_TEST=02 THREADS=32 IODEPTH=1            # 4k random read at 10 25 50 75 90 % of the max
./benchmarks/nfs/19-latency-curve.sh $N SWEEP_TEST=01 THREADS=32 IODEPTH=1            # 4k random write
./benchmarks/nfs/19-latency-curve.sh $N SWEEP_TEST=05 THREADS=16 IODEPTH=1 CURVE_PCTS="25 50 75 90 95"   # 70/30 mix
```

### 12 – Sweeps
`SWEEP_PODS` defaults to `1 2 4 8` (pass it even for a fixed pod count); see [Sweeps](../README.md#sweeps-test-12).

```bash
./benchmarks/nfs/12-scaling-sweep.sh $N SWEEP_TEST=02 SWEEP_PODS="8 4 2 1"                        # load generators
./benchmarks/nfs/12-scaling-sweep.sh $N SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_THREADS="8 16 32 64"     # threads
./benchmarks/nfs/12-scaling-sweep.sh $N SWEEP_TEST=01 SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8 16 32 64 128"   # queue depth
./benchmarks/nfs/12-scaling-sweep.sh $N SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_NCONNECT="1 4 8 16"         # nconnect
./benchmarks/nfs/12-scaling-sweep.sh $N SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g"  # where the cache ends
```

## Several tests, comparisons, by hand

```bash
# all basic tests (01..11) on one deployment, one after the other
./benchmarks/run-suite.sh nfs $N PODS=auto
./benchmarks/run-suite.sh nfs $N TESTS="01 02 03 04" PODS=auto CONTINUE=1

# side-by-side comparison (ROUNDS=3 interleaves A/B/A/B)
./benchmarks/compare.sh nfs TARGETS="old=10.0.0.10 new=10.0.0.20" NFS_PATH=/export/bench ROUNDS=3

# bundle a run, sweep, or date with SHA-256 MANIFEST (checks for literal secrets)
./benchmarks/package.sh benchmarks/results/nfs/02-read-iops/<timestamp>

# only deploy the pods and run elbencho yourself
./benchmarks/deploy.sh nfs $N PODS=auto

# remove the deployments and volumes of this protocol
./benchmarks/cleanup.sh nfs
```
