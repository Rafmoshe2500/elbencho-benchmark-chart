# S3 object storage: how to run every test

No volumes: the daemons get the endpoint and keys from a Secret. Multi tests spread load over `BUCKETS` (4) buckets `elbencho-1..4`, single tests use `elbencho-single`, mixes `elbencho-mix`, AI tests `elbencho-ai`, and the matrix (18) `elbencho-matrix`. "IOPS" on S3 = object requests per second.

For shared defaults, profiles (`PROFILE=quick|standard|research`), dry runs (`PLAN=1`), symbolic `TESTS`, `--help`/`--help-adv`, parameter precedence, and result files, see [../README.md](../README.md#quick-start) and [Shared defaults](../README.md#shared-defaults).

## Connection (needed by every command)

```bash
# once: a namespace and a Secret with the keys
kubectl create namespace elbencho-bench
kubectl -n elbencho-bench create secret generic s3-creds \
  --from-literal=AWS_ACCESS_KEY_ID=... --from-literal=AWS_SECRET_ACCESS_KEY=...

S="S3_ENDPOINT=http://s3-1:9000,http://s3-2:9000 S3_SECRET_NAME=s3-creds"
```

| Key | Default | Meaning |
|---|---|---|
| `S3_ENDPOINT` | – (required) | one or more endpoints, comma separated (the threads are spread over them) |
| `S3_SECRET_NAME` | – | Secret with `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | – | instead of the Secret: the runner creates it (keys are never written to the results) |
| `S3_REGION` | – | |
| `BUCKET_PREFIX` / `BUCKETS` | elbencho / 4 | bucket names and how many the multi tests use |

## Protocol defaults and notes

Everything not listed here uses the [shared defaults](../README.md#shared-defaults).

| | Default | Change with |
|---|---|---|
| dataset | `16g` for IOPS tests and mixes, `4t` for 03, 04, 16; objects/thread = `DATASET_SIZE / (OBJ_SIZE × PODS × THREADS)` | `DATASET_SIZE=10t`, `OBJ_SIZE=64k` |
| latency target, avg/p99 ms | read `30/90`, write `30/90` (`TPUT_LAT_FACTOR=1`) | `LAT_READ=1/4 LAT_WRITE=-/8` |

- **Prepare & validation:** with `PREPARE=auto`, matching the StatefulSet marker is followed by a cheap `elbencho --stat` probe of the first and last object under the prefix via the controller; if either object is missing, the runner warns and re-prepares.
- **Secrets masking:** `commands.sh` and `PLAN=1` keep credentials as `$ELBENCHO_S3` and redact any `--s3secret` flag or literal `S3_SECRET_KEY`/`AWS_SECRET_ACCESS_KEY`/`PROM_TOKEN`.
- **`PROFILE=research`:** applies `WARMUP=60`, `DURATION=600`, `REPEATS=3`, `COOLDOWN=60`, `CLIENT_CPU=1` (`PRECOND=steady` is skipped because it is `raw-block` only).

## Quick start and sample output

```bash
./benchmarks/s3/02-read-iops.sh --help                          # key options (--help-adv for all)
./benchmarks/s3/02-read-iops.sh $S PROFILE=quick PLAN=1         # preview without touching the cluster or creating a Secret
./benchmarks/run-suite.sh s3 $S PROFILE=quick                   # sanity set (01 02 03 04 10), 10s/60s
./benchmarks/run-suite.sh s3 $S TESTS="*read*" PLAN=1           # includes 02, 04, 08 and 16-range-read
```

Sample `PLAN=1` output (credentials stay masked as `$ELBENCHO_S3`; no Secret, bucket, or `kubectl exec` runs):

```
=== PLAN: s3 02-read-iops ===
Deployment:
  namespace:       elbencho-bench
  release:         eb-s3 (layout: multi, instances/pod: 2)
  pods:            2 (spread: preferred, tolerate_all: 0)
  cpu / memory:    <unset> (limit: 0) / <unset>
  StorageClass:    none (S3)
  PVC size:        none (S3)
  S3 endpoint:     http://s3.infra.svc:8333
  S3 secret:       eb-s3-s3-creds (would be created from S3_ACCESS_KEY/S3_SECRET_KEY)
  buckets:         ebval-[1-2] (prefix: ebval, count: 2)
  keep:            1
  rendered values: ok (15 lines)
Dataset:
  size:            256.0 KiB (1 x 4k per thread x 64 threads)
  mode:            PREPARE=auto  PRECOND=fill  WRITE_MODE=overwrite
  prepare:         yes (iops-multi: marker missing/changed or PREPARE=always for ebval-[1-2],obj=4k,n=1, ranks>=64)
Commands:
   1. [mkbuckets] (unmeasured, untimed) elbencho $ELBENCHO_S3 --hosts "$ELBENCHO_HOSTS" -d -t 1 ebval-\[1-2\]
   2. [prepare] (unmeasured, untimed) elbencho $ELBENCHO_S3 --hosts "$ELBENCHO_HOSTS" -w -t 32 -n 1 -N 1 -s 4k -b 4k --s3objprefix iops/ ebval-\[1-2\]
   3. [read-iops-warmup] (warmup, 30s) elbencho $ELBENCHO_S3 --hosts "$ELBENCHO_HOSTS" -r --s3fastget -t 32 --iodepth 1 -n 1 -N 1 -s 4k -b 4k --s3objprefix iops/ --timelimit 30 --infloop ebval-\[1-2\]
   4. [read-iops] (measured, 300s) elbencho $ELBENCHO_S3 --hosts "$ELBENCHO_HOSTS" --lat --latpercent --latpercent9s 2 -r --s3fastget -t 32 --iodepth 1 -n 1 -N 1 -s 4k -b 4k --s3objprefix iops/ --timelimit 300 --infloop ebval-\[1-2\]
Estimated total time: 5m 30s (330s) + untimed (mkbuckets,prepare) + deploy/overhead
```

Sample live `summary.txt` lines (2 pods, 2 threads, 4k GET against SeaweedFS):

```
PHASE          OP                 IOPS      RD-IOPS   TOTAL-IOPS      MiB/s   RD-MiB/s      LAT-us   RD-LAT-us  CPU%    COV%  DRIFT%  SKEW%
read-iops      READ               1241            -         1241          4          -        3182                 3       -       -  100.8
TARGET read-iops      read avg 3.18 / p99 6.40 ms, write avg - / p99 - ms  ->  within the target  (read avg <= 30, p99 <= 90; write avg <= 30, p99 <= 90 (ms))
```

## The tests

See [The tests](../README.md#the-tests) for the full overview.

### 01 – Max write IOPS (PUT)
PUTs of small objects (`WRITE_MODE=overwrite` replaces prepared objects in a loop; `fresh` writes new keys once and removes them afterwards). Defaults: `OBJ_SIZE=4k` `THREADS=32` (`IODEPTH` has no effect on whole-object S3 requests).

```bash
./benchmarks/s3/01-write-iops.sh $S PODS=4
./benchmarks/s3/01-write-iops.sh $S PODS=auto THREADS=64
./benchmarks/s3/01-write-iops.sh $S PODS=8 OBJ_SIZE=64k DATASET_SIZE=200g
./benchmarks/s3/01-write-iops.sh $S PODS=4 WRITE_MODE=fresh DATASET_SIZE=64g   # new keys: index growth, no old versions
```

### 02 – Max read IOPS (GET)
GETs of prepared small objects (`--s3fastget`). Defaults: `OBJ_SIZE=4k` `THREADS=32` `DATASET_SIZE=16g`.

```bash
./benchmarks/s3/02-read-iops.sh $S PODS=4
./benchmarks/s3/02-read-iops.sh $S PODS=auto THREADS=128
./benchmarks/s3/02-read-iops.sh $S PODS=8 DATASET_SIZE=500g   # beyond the cache: prepare takes long
```

### 03 – Max write throughput
Multipart PUTs of large objects. Defaults: `OBJ_SIZE=256m`, parts `BS=16m`, `THREADS=16` `IODEPTH=1` (parts in flight per thread).

```bash
./benchmarks/s3/03-write-throughput.sh $S PODS=4
./benchmarks/s3/03-write-throughput.sh $S PODS=auto OBJ_SIZE=1g BS=32m IODEPTH=4 MEMORY=16Gi
./benchmarks/s3/03-write-throughput.sh $S PODS=4 WRITE_MODE=fresh DATASET_SIZE=2t   # new keys instead of replacing objects
```

### 04 – Max read throughput
GETs of large objects in `BS` ranges. Defaults: `OBJ_SIZE=256m` `BS=16m` `THREADS=16` `DATASET_SIZE=4t`.

```bash
./benchmarks/s3/04-read-throughput.sh $S PODS=4
./benchmarks/s3/04-read-throughput.sh $S PODS=auto IODEPTH=4 MEMORY=16Gi
```

### 05 – 70/30 mix, 32k-128k
Two coordinated runs (70% reader / 30% writer threads) on `<BUCKET_PREFIX>-mix`; see [How the 70/30 mixes work](../README.md#how-the-7030-mixes-work). Defaults: `BS_MIX=32k:1,64k:1,128k:1` `THREADS=20` `DATASET_SIZE=16g`.

```bash
./benchmarks/s3/05-mix70-32k-128k.sh $S PODS=4
./benchmarks/s3/05-mix70-32k-128k.sh $S PODS=4 READ_PCT=80 THREADS=40
```

### 06 – 70/30 mix, small objects
Defaults: `BS_MIX=1k:1,2k:1,4k:1` `THREADS=20`. 16g is ~7 million objects, so the treefile uploaded to every daemon is large; the runner times it with a dry run (`START_DELAY=<seconds>` to set manually).

```bash
./benchmarks/s3/06-mix70-4k.sh $S PODS=4
```

### 07 – 70/30 mix, large objects
Defaults: `BS_MIX=256k:1,512k:1,1m:1` `THREADS=20`.

```bash
./benchmarks/s3/07-mix70-256k-1m.sh $S PODS=4
```

### 08 – Read IOPS on one bucket
All pods on `<BUCKET_PREFIX>-single`. Defaults: as 02.

```bash
./benchmarks/s3/08-single-target-read-iops.sh $S PODS=4
```

### 09 – Write IOPS on one bucket
Same as 08, for PUTs. Defaults: as 01.

```bash
./benchmarks/s3/09-single-target-write-iops.sh $S PODS=4
```

### 10 – Latency, one request at a time
PUT, then GET of `BS` objects with 1 thread on the first `LAT_PODS` (default `1`) daemon(s); 1000 objects per active daemon are written once beforehand. Defaults: `BS=4k`, `LAT_PODS=1`.

```bash
./benchmarks/s3/10-latency-qd1.sh $S PODS=4               # 1 active daemon (1 stream)
./benchmarks/s3/10-latency-qd1.sh $S PODS=4 BS=64k
./benchmarks/s3/10-latency-qd1.sh $S PODS=4 LAT_PODS=all  # 1 stream on every daemon
```

### 11 – Metadata
PUT of empty objects, LIST (parallel), HEAD, DELETE (`META_DIRS` does not apply on S3); see [Metadata](../README.md#metadata-test-11). Defaults: `META_FILES=2000`, `THREADS=16`.

```bash
./benchmarks/s3/11-metadata.sh $S PODS=4
./benchmarks/s3/11-metadata.sh $S PODS=4 META_FILES=10000
```

### 14 – AI training (MLPerf Storage style)
Shared `<BUCKET_PREFIX>-ai` dataset + sync/async checkpoint + restore; see [AI workloads](../README.md#ai-workloads-tests-14-15). Defaults: `TRAIN_PRESET=resnet50`, `EPOCHS=3`, `TRAIN_THREADS=8`, `CKPT_SIZE=8g`.

```bash
./benchmarks/s3/14-ai-training.sh $S PODS=8
./benchmarks/s3/14-ai-training.sh $S PODS=8 TRAIN_PRESET=unet3d CKPT_MODE=async TRAIN_REQUIRED_MIBS=1500
./benchmarks/s3/14-ai-training.sh $S PODS=8 TRAIN_PRESET=custom TRAIN_SAMPLES=500000 TRAIN_SIZE_MIX="64k:1,256k:2,1m:1"
```

### 15 – AI inference
`load`, `lookup`, and `kvcache` on `<BUCKET_PREFIX>-ai`; see [AI workloads](../README.md#ai-workloads-tests-14-15). Defaults: `MODEL_SIZE=16g`, `MODEL_SHARDS=4`, `LOAD_THREADS=16`, `INF_PHASES="load lookup kvcache"`.

```bash
./benchmarks/s3/15-ai-inference.sh $S PODS=16
./benchmarks/s3/15-ai-inference.sh $S PODS=16 MODEL_SIZE=140g MODEL_SHARDS=30
./benchmarks/s3/15-ai-inference.sh $S PODS=8 INF_PHASES=lookup LOOKUP_THREADS=16
```

### 16 – Range reads
Random byte-range GETs at random offsets of large objects (Parquet/ORC pattern). Defaults: `OBJ_SIZE=256m`, `RANGE_BS=64k:1,1m:2,8m:1`, `THREADS=16`, `DATASET_SIZE=4t`.

```bash
./benchmarks/s3/16-range-read.sh $S PODS=4
./benchmarks/s3/16-range-read.sh $S PODS=8 OBJ_SIZE=512m RANGE_BS="8k:1,1m:4" THREADS=32
```

### 17 – Find the maximum within the latency target
THREADS ladder `8 16 32 64 128 256` (03/04/16: `2 … 64`), `PODS=auto`, `CPU=auto`, `FIND_REFINE=2`; see [Finding the maximum](../README.md#finding-the-maximum).

```bash
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=01     # max write IOPS
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=02     # max read IOPS
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=03     # max write throughput
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=04     # max read throughput
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=02 LAT_READ=1/3 DURATION=120     # own target, 2-min steps
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=02 PODS_PER_NODE=2 SWEEP_THREADS="64 128 256 512"   # pods were CPU-bound
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=04 NET_GBPS=25                     # stop when a node's NIC (25 Gbit/s) is full
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=01 SWEEP_PODS=auto SWEEP_PODS_PER_NODE="1 2 4"   # does a node need more than one load generator?
```

### 18 – PUT / GET / DELETE matrix (216 tests, one CSV)

Runs every combination of

| | Default | Change with |
|---|---|---|
| pods (load generators) | `1 4 16 64 256 1024` | `MATRIX_PODS="1 4 16"` |
| threads per pod | `1 2 4 8 16 32` | `MATRIX_THREADS="1 8 32"` |
| object class | `large small` | `MATRIX_SIZES=small` |
| operation | PUT, GET, DELETE | – |
| delete order | after each cell (`MATRIX_DELETE=per-cell`) | `MATRIX_DELETE=end` (all PUT + GET first, all DELETE at the end) |
| length of every test | 10 minutes (`MATRIX_MODE=time`, `DURATION=600`) | `DURATION=300`, or `MATRIX_MODE=count` |
| rest between two tests | 10 minutes (`REST=600`; not before the first test), so the storage can finish metadata / GC / delete work of the previous test | `REST=300`, or `REST=0` (off) |

= 6 × 6 × 2 cells × 3 operations = **216 tests in a row**, and writes one row per test to
`benchmarks/results/matrix-<date>.csv` (plus a table in `matrix-<date>.txt`).

**When DELETE runs (`MATRIX_DELETE`):**

- `per-cell` (default): each cell runs PUT → GET → DELETE and frees its objects before the next cell starts (at most one cell's data — ~244 GiB with the defaults — is in S3 at a time).
- `end`: Pass 1 runs PUT → GET for **every** cell with **zero deletes** (so background deletion/GC on the storage cannot affect subsequent PUT/GET measurements), and Pass 2 runs measured DELETE for every cell at the end (in reverse pod order `1024 → 1` so the StatefulSet only scales down). Note that all cells' object sets (~2.9 million objects, ~1.4 TiB with the defaults) stay in S3 simultaneously until Pass 2 removes them.

**By time or by number of objects** (`MATRIX_MODE`):

| | `time` (default) | `count` |
|---|---|---|
| PUT | overwrites the objects of the cell in a loop for `DURATION` s (the set is written once before, not measured) | writes every object once |
| GET | reads the objects in a loop for `DURATION` s | reads every object once |
| DELETE | deletes the set once, stops at `DURATION` s at the latest (what is left is then removed, not measured) | deletes every object once |
| length | PUT and GET exactly `DURATION`; with the defaults ~24 h for all PUT + GET, up to 12 h more for DELETE | depends on the storage |

DELETE cannot run in a loop: a deleted object is gone, and in S3 deleting a missing key returns success without
doing anything, so repeating it would not measure deletes. To make DELETE run longer in time mode, give the cells
more objects (`MATRIX_*_OBJS`, `MATRIX_*_MIN` below).

Timing as measured with elbencho 3.3-3: a timed PUT / GET ends about 1 s after `DURATION` (600 s -> ~601 s).
DELETE checks the limit only after a batch of deletes per thread (128-256 were seen), so it can run past
`DURATION` by that many deletes per thread; its counts and latencies stay correct (`elapsed_s` is the real time).
The whole matrix without DELETE: 144 x ~601 s = ~24 h, plus writing each cell's set once (with the defaults
~1.37 TiB of large objects and ~2.3 million small ones, at the storage's write speed) and ~0.5-1.5 min per cell for
deploy checks, CPU sampling, elbencho setup and fetching results (an estimate; 72 cells -> ~0.5-2 h).

**Objects.** `large` = objects of a random size between 1 MiB and 4 MiB (`MATRIX_LARGE=1m-4m`), `small` = between
3 KiB and 4 KiB (`MATRIX_SMALL=3k-4k`), uniformly random per object. Every object is one S3 request, so the "block"
is the object itself (multipart parts must be at least 5 MiB, so a 1–4 MiB block can only be a whole object).
Every cell works on its own set of objects under its own key prefix in the bucket `<BUCKET_PREFIX>-matrix`.

| | Objects per thread | At least (per cell) | At most (per cell) |
|---|---|---|---|
| large | `MATRIX_LARGE_OBJS=10` | `MATRIX_LARGE_MIN=500` | `MATRIX_LARGE_MAX=100000` |
| small | `MATRIX_SMALL_OBJS=50` | `MATRIX_SMALL_MIN=5000` | `MATRIX_SMALL_MAX=300000` |

and never less than one object per thread. With the defaults the sets of all cells are ~2.9 million objects,
~1.4 TiB. `PLAN=1` (or the legacy alias `MATRIX_PLAN=1`) prints the cell table, the first cell's `elbencho` commands,
and the estimated time without touching the cluster or writing files. At 1024 pods and 300,000 objects, the uploaded
treefile is ~7 MiB per pod.

```bash
./benchmarks/s3/18-put-get-delete-matrix.sh $S PLAN=1                          # the plan only (no cluster/file writes)
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_PLAN=1                   # the plan only (alias for PLAN=1)
./benchmarks/s3/18-put-get-delete-matrix.sh $S                                 # all 216 tests, 10 min each
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_DELETE=end               # all PUT+GET first, all DELETEs at the end
./benchmarks/s3/18-put-get-delete-matrix.sh $S DURATION=300                    # 5 min each
./benchmarks/s3/18-put-get-delete-matrix.sh $S REST=1200                       # rest 20 min between tests (default 10 min, REST=0 = off)
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_MODE=count               # every object once per test, no time limit
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_PODS="1 4 16" MATRIX_THREADS="1 4 16"   # a smaller grid
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_SMALL_OBJS=200 MATRIX_LARGE_MAX=20000   # longer small / shorter large phases
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_RESUME=matrix-20261123-101500           # go on after an interruption
```

The order is pods (1 → 1024), then class, then threads, so that the StatefulSet only grows 6 times (with `MATRIX_DELETE=end`, Pass 2 runs DELETE in reverse pod order 1024 → 1 so it only scales down). A failed cell gets `failed` rows and the matrix goes on (`CONTINUE=0` stops it). `MATRIX_RESUME=<id>` reruns the same grid (from `matrix-<id>.grid`) and only the missing or failed cells/phases. `WAIT_TIMEOUT` defaults to `30m` for this test.

**The CSV.** One row per test, latencies in ms:

| Column | Meaning |
|---|---|
| `test_no`, `operation`, `size_class`, `object_size_range`, `pods`, `threads_per_pod`, `total_threads` | which test |
| `run_mode`, `dataset_objects` | `time` / `count`, and the number of objects in the set of the cell |
| `objects`, `total_mib`, `avg_object_kib`, `elapsed_s`, `ops_per_s`, `mib_per_s` | requests done (time mode: loops included), data, average object size, duration and rate (until last thread finished) |
| `lat_avg/min/max_ms`, `lat_p50/p90/p99/p99_9_ms` | **total latency per object** as the application sees it (elbencho "Objects latency") |
| `clat_avg/min/max_ms`, `clat_p50/p90/p99/p99_9_ms` | **completion latency per S3 request** (elbencho "IO latency"; for DELETE, `clat = lat`) |
| `storage_lat_avg/p50/p90/p99_ms` | **latency measured by the storage system itself** (see below); empty if not configured |
| `client_cpu_util_pct` | load generator node CPU (elbencho `--cpu`, `/proc/stat`) |
| `pod_cpu_avg_cores`, `pod_cpu_busiest_cores`, `pod_cpu_busiest_pct`, `pod_cpu_throttled_pct` | elbencho container cgroup CPU (sampled up to `CPU_SAMPLE_PODS=64` pods) |
| `verdict` | `ok`, `CLIENT-LIMITED`, or `failed` |
| `start_utc`, `end_utc`, `run_dir` | phase window and result folder |

`p50`, `p99` and `p99.9` come from elbencho's percentile line; `p90` comes from its latency histogram (`--lathisto`).

**Latency on the storage side.**

- `PROM_URL` (+ `PROM_TOKEN`, `PROM_INSECURE=1`): Prometheus/Thanos base URL (needs `curl`). `PROM_Q_AVG`, `PROM_Q_P50`, `PROM_Q_P90`, `PROM_Q_P99` support `%API%`, `%api%`, `%op%`, and `%range%` (`PROM_UNIT=s|ms|us`).
- `STORAGE_LAT_CMD`: custom command receiving `OP`, `S3_API`, `START_EPOCH`, `END_EPOCH`, `PODS`, `THREADS`, `OBJ_CLASS` and printing `avg p50 p90 p99` in ms (`-` = none).
- `STORAGE_LAT_WAIT=30`: seconds to wait after a cell before querying metrics.

```bash
# Ceph RGW (ceph-exporter): only averages exist (per-op latency sum / count)
PROM_Q_AVG='sum(increase(ceph_rgw_op_%op%_obj_lat_sum[%range%])) / sum(increase(ceph_rgw_op_%op%_obj_lat_count[%range%]))'
# MinIO / AIStor metrics v3: time to first byte as a histogram, per API
PROM_Q_P50='histogram_quantile(0.5, sum by (le) (increase(minio_api_requests_ttfb_seconds_distribution{name="%API%"}[%range%])))'
PROM_Q_P90='histogram_quantile(0.9, sum by (le) (increase(minio_api_requests_ttfb_seconds_distribution{name="%API%"}[%range%])))'
PROM_Q_P99='histogram_quantile(0.99, sum by (le) (increase(minio_api_requests_ttfb_seconds_distribution{name="%API%"}[%range%])))'

kubectl -n monitoring port-forward svc/prometheus-operated 9090 &
./benchmarks/s3/18-put-get-delete-matrix.sh $S PROM_URL=http://localhost:9090 PROM_Q_AVG="$PROM_Q_AVG" PROM_Q_P99="$PROM_Q_P99"
```

### 19 – Latency curve
S3 mixes (`05`–`07`) are two coordinated runs and cannot be limited together: use `01 02 03 04 08 09 16`. See [Latency vs. load](../README.md#latency-vs-load-test-19) for the sample table and methodology.

```bash
./benchmarks/s3/19-latency-curve.sh $S SWEEP_TEST=02 THREADS=32                       # GET 4k: latency at 10 25 50 75 90 % of the max
./benchmarks/s3/19-latency-curve.sh $S SWEEP_TEST=01 THREADS=32 CURVE_PCTS="25 50 75 90 95"  # PUT 4k, more points near the top
./benchmarks/s3/19-latency-curve.sh $S SWEEP_TEST=04 THREADS=8                        # large GETs (MiB/s)
```

### 12 – Sweeps
`SWEEP_PODS` defaults to `1 2 4 8` (pass it even for a fixed pod count); see [Sweeps](../README.md#sweeps-test-12).

```bash
./benchmarks/s3/12-scaling-sweep.sh $S SWEEP_TEST=02 SWEEP_PODS="8 4 2 1"                        # load generators
./benchmarks/s3/12-scaling-sweep.sh $S SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_THREADS="8 16 32 64"     # threads
./benchmarks/s3/12-scaling-sweep.sh $S SWEEP_TEST=04 SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8"             # parts in flight
./benchmarks/s3/12-scaling-sweep.sh $S SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g"  # where the cache ends
```

## Several tests, comparisons, by hand

```bash
# all basic tests (01..11, 16) on one deployment, one after the other
./benchmarks/run-suite.sh s3 $S PODS=auto
./benchmarks/run-suite.sh s3 $S TESTS="01 02 03 04" PODS=auto CONTINUE=1

# side-by-side comparison (ROUNDS=3 interleaves A/B/A/B)
./benchmarks/compare.sh s3 TARGETS="minio=http://minio:9000 ceph=http://rgw:8080" S3_SECRET_NAME=s3-creds ROUNDS=3

# bundle a run, sweep, or date with SHA-256 MANIFEST (refuses to bundle if S3_SECRET_KEY / PROM_TOKEN leaks)
./benchmarks/package.sh benchmarks/results/s3/02-read-iops/<timestamp>

# only deploy the pods and run elbencho yourself
./benchmarks/deploy.sh s3 $S PODS=auto

# remove the deployments of this protocol
./benchmarks/cleanup.sh s3
```

S3 data is not deleted by `cleanup.sh`; remove the buckets with your S3 tools.
