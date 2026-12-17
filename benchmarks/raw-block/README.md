# Raw block devices (`volumeMode: Block`): how to run every test

Every daemon gets its own PVC from `STORAGE_CLASS` attached as a raw device at `/dev/elbencho` (no filesystem). **The tests overwrite the device.** Single tests (`08`, `09`) use a second deployment (`eb-blk-single`) sharing one device (same node for RWO; `ACCESS_MODE=ReadWriteMany` to spread). Test `11` (metadata) does not apply.

For shared defaults, profiles (`PROFILE=quick|standard|research`), dry runs (`PLAN=1`), symbolic `TESTS`, `--help`/`--help-adv`, parameter precedence, and result files, see [../README.md](../README.md#quick-start) and [Shared defaults](../README.md#shared-defaults).

## Connection (needed by every command)

```bash
B="STORAGE_CLASS=my-block-sc"
```

| Key | Default | Meaning |
|---|---|---|
| `STORAGE_CLASS` | – (required) | supports `volumeMode: Block` |
| `ACCESS_MODE` | ReadWriteOnce | `ReadWriteMany` lets tests 08/09 spread over nodes |
| `PVC_SIZE` | sized for the dataset | volume per daemon; larger existing volumes are reused |

## Protocol defaults and notes

Everything not listed here uses the [shared defaults](../README.md#shared-defaults).

| | Default | Change with |
|---|---|---|
| preconditioning | `fill` (1× 1m sequential write) | `PRECOND=none`, `seq2x` (2× 128k), `steady` (SNIA SSS PTS; `PRECOND_BS`, `PRECOND_ROUND_S`, `PRECOND_MAX_ROUNDS`) |
| dataset | `4t` total; tested range per device = `DATASET_SIZE / PODS` | `DATASET_SIZE=10t` |
| latency target, avg/p99 ms | read `2/5`, write `2/10` (03, 04, 07: × 10) | `LAT_READ=1/4 LAT_WRITE=-/8` |

- **Prepare & validation:** filled once per deployment (`-b 1m --direct`); reused after checking recorded PVC UIDs (`elbencho-bench/dataset-pvc-uids`) and `blockdev --getsize64 /dev/elbencho` (when present). `PRECOND=seq2x` and `PRECOND=steady` write `precond.txt`; a later default `PRECOND=fill` preserves an existing `seq2x`/`steady` marker.
- **`PROFILE=research`:** applies `WARMUP=60`, `DURATION=600`, `REPEATS=3`, `COOLDOWN=60`, `PRECOND=steady`, `CLIENT_CPU=1` (`raw-block` is the only protocol where `research` enables `PRECOND=steady` automatically; override with `PRECOND=fill` if desired).
- **`WRITE_MODE`:** `overwrite` only (raw devices have no filesystem allocation).

## Quick start and sample output

```bash
./benchmarks/raw-block/02-read-iops.sh --help                          # key options (--help-adv for all)
./benchmarks/raw-block/02-read-iops.sh $B PROFILE=quick PLAN=1         # preview without touching the cluster
./benchmarks/raw-block/02-read-iops.sh $B PROFILE=research PLAN=1      # includes PRECOND=steady, COOLDOWN=60, REPEATS=3
./benchmarks/run-suite.sh raw-block $B PROFILE=quick                   # sanity set (01 02 03 04 10), 10s/60s
```

Sample `run-suite.sh` output with `PROFILE=quick PLAN=1`:

```
[suite] profile 'quick': default TESTS=sanity
resolved tests (raw-block, 5): 01-write-iops 02-read-iops 03-write-throughput 04-read-throughput 10-latency-qd1
=== SUITE PLAN: raw-block (5 test(s), profile: quick) ===
...
Estimated suite total time: 7m (420s) + deploy/overhead
PLAN=1: plan only, nothing was run.
```

Sample `02-read-iops.sh` live `summary.txt` lines (2 pods, 4 GiB dataset):

```
PHASE          OP                 IOPS      RD-IOPS   TOTAL-IOPS      MiB/s   RD-MiB/s      LAT-us   RD-LAT-us  CPU%    COV%  DRIFT%  SKEW%
read-iops      READ              10127            -        10127         39          -       45508                 1       -       -  126.5
TARGET read-iops      read avg 45.51 / p99 155.65 ms, write avg - / p99 - ms  ->  OVER the target  (read avg <= 2, p99 <= 5; write avg <= 2, p99 <= 10 (ms))
```

## The tests

See [The tests](../README.md#the-tests) for the full overview.

### 01 – Max write IOPS
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16` (256 IOs in flight per pod, `--direct` on `/dev/elbencho`).

```bash
./benchmarks/raw-block/01-write-iops.sh $B PODS=4
./benchmarks/raw-block/01-write-iops.sh $B PODS=auto THREADS=16 IODEPTH=32
./benchmarks/raw-block/01-write-iops.sh $B PODS=4 BS=8k DURATION=1800   # steady state of the flash
./benchmarks/raw-block/01-write-iops.sh $B PODS=4 PRECOND=seq2x        # 2x sequential 128k preconditioning
./benchmarks/raw-block/01-write-iops.sh $B PODS=4 PRECOND=steady PRECOND_BS=4k PRECOND_ROUND_S=60 PRECOND_MAX_ROUNDS=25
```

### 02 – Max read IOPS
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/raw-block/02-read-iops.sh $B PODS=4
./benchmarks/raw-block/02-read-iops.sh $B PODS=auto IODEPTH=64
./benchmarks/raw-block/02-read-iops.sh $B PODS=4 DATASET_SIZE=8t   # a dataset far beyond the cache
./benchmarks/raw-block/02-read-iops.sh $B PODS=4 PREPARE=always COOLDOWN=120   # let write caches / SCM drain before reading
```

### 03 – Max write throughput
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4` (sequential).

```bash
./benchmarks/raw-block/03-write-throughput.sh $B PODS=4
./benchmarks/raw-block/03-write-throughput.sh $B PODS=auto BS=4m
./benchmarks/raw-block/03-write-throughput.sh $B PODS=4 BLOCKVARPCT=50   # 2:1 compressible data
```

### 04 – Max read throughput
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4` (sequential).

```bash
./benchmarks/raw-block/04-read-throughput.sh $B PODS=4
./benchmarks/raw-block/04-read-throughput.sh $B PODS=auto BS=4m IODEPTH=8
```

### 05 – 70/30 mix, 32k-128k
Defaults: `BS_MIX=32k:1,64k:1,128k:1` `READ_PCT=70` `THREADS=16` `IODEPTH=8` (`--rwmixpct`).

```bash
./benchmarks/raw-block/05-mix70-32k-128k.sh $B PODS=4
./benchmarks/raw-block/05-mix70-32k-128k.sh $B PODS=4 READ_PCT=80 BS_MIX="16k:2,64k:1"
```

### 06 – 70/30 mix, 4k
Defaults: `BS_MIX=4k` `READ_PCT=70` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/raw-block/06-mix70-4k.sh $B PODS=4
./benchmarks/raw-block/06-mix70-4k.sh $B PODS=4 READ_PCT=50
```

### 07 – 70/30 mix, 256k-1m
Defaults: `BS_MIX=256k:1,512k:1,1m:1` `THREADS=8` `IODEPTH=4`.

```bash
./benchmarks/raw-block/07-mix70-256k-1m.sh $B PODS=4
```

### 08 – Read IOPS on one target
All pods share one PVC (RWO: same node; `ACCESS_MODE=ReadWriteMany` to spread). Defaults: as 02.

```bash
./benchmarks/raw-block/08-single-target-read-iops.sh $B PODS=4
```

### 09 – Write IOPS on one target
Same as 08, for writes. Defaults: as 01.

```bash
./benchmarks/raw-block/09-single-target-write-iops.sh $B PODS=4
```

### 10 – Latency at queue depth 1
Defaults: `BS=4k`, `LAT_PODS=1` (set `LAT_PODS=all` for 1 stream per daemon), 1 thread, QD1.

```bash
./benchmarks/raw-block/10-latency-qd1.sh $B PODS=4               # 1 active daemon (true QD1)
./benchmarks/raw-block/10-latency-qd1.sh $B PODS=4 BS=16k
./benchmarks/raw-block/10-latency-qd1.sh $B PODS=4 LAT_PODS=all  # 1 stream on every daemon
```

### 17 – Find the maximum within the latency target
IODEPTH ladder `1 … 128` (03/04/07: `1 … 32`), `PODS=auto`, `CPU=auto`, `FIND_REFINE=2`; see [Finding the maximum](../README.md#finding-the-maximum).

```bash
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=01     # max write IOPS
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02     # max read IOPS
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=03     # max write throughput
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=04     # max read throughput
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02 LAT_READ=1/3 DURATION=120     # own target, 2-min steps
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=01 THREADS=32 SWEEP_IODEPTH="8 16 32 64 128 256"     # own ladder
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02 LAT_READ=1/3 FIND_REFINE=3        # 3 bisection steps after the target was missed
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=04 NET_GBPS=25                         # stop when a node's NIC (25 Gbit/s) is full
```

### 19 – Latency curve
Defaults here: `THREADS=32 IODEPTH=1` (keep `IODEPTH=1` to avoid rate-limiter bursts); see [Latency vs. load](../README.md#latency-vs-load-test-19) for the sample table and methodology.

```bash
./benchmarks/raw-block/19-latency-curve.sh $B SWEEP_TEST=02 THREADS=32 IODEPTH=1            # 4k random read at 10 25 50 75 90 % of the max
./benchmarks/raw-block/19-latency-curve.sh $B SWEEP_TEST=01 THREADS=32 IODEPTH=1            # 4k random write
./benchmarks/raw-block/19-latency-curve.sh $B SWEEP_TEST=05 THREADS=16 IODEPTH=1 CURVE_PCTS="25 50 75 90 95"   # 70/30 mix
```

### 12 – Sweeps
`SWEEP_PODS` defaults to `1 2 4 8` (pass it even for a fixed pod count); see [Sweeps](../README.md#sweeps-test-12).

```bash
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS="8 4 2 1"                        # load generators
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_THREADS="8 16 32 64"     # threads
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=01 SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8 16 32 64 128"   # queue depth
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g"  # where the cache ends
```

## Several tests, comparisons, by hand

```bash
# all basic tests (01..10) on one deployment, one after the other
./benchmarks/run-suite.sh raw-block $B PODS=auto
./benchmarks/run-suite.sh raw-block $B TESTS="01 02 03 04" PODS=auto CONTINUE=1

# side-by-side comparison (ROUNDS=3 interleaves A/B/A/B)
./benchmarks/compare.sh raw-block TARGETS="arrayA=sc-array-a arrayB=sc-array-b" ROUNDS=3

# bundle a run, sweep, or date with SHA-256 MANIFEST (checks for literal secrets)
./benchmarks/package.sh benchmarks/results/raw-block/02-read-iops/<timestamp>

# only deploy the pods and run elbencho yourself
./benchmarks/deploy.sh raw-block $B PODS=auto

# remove the deployments and volumes of this protocol
./benchmarks/cleanup.sh raw-block
```
