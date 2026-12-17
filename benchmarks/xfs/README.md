# XFS on block storage: how to run every test

Every daemon gets its own PVC from `STORAGE_CLASS`, formatted as XFS and mounted at `/data` (the runner checks that it really is XFS). For CSI drivers: `parameters: {csi.storage.k8s.io/fstype: xfs}` in the StorageClass.

All variables, what they change, and the background are in [../README.md](../README.md). Every value is `KEY=VALUE`,
as an argument or an environment variable; arguments win.

## Connection (needed by every command)

```bash
B="STORAGE_CLASS=my-xfs-sc"
```

| Key | Default | Meaning |
|---|---|---|
| `STORAGE_CLASS` | – (required) | formats volumes as XFS |
| `ACCESS_MODE` | ReadWriteOnce | `ReadWriteMany` lets tests 08/09 spread over nodes |
| `PVC_SIZE` | sized for the dataset | volume per daemon; larger existing volumes are reused |

## Defaults of every test

| | Default | Change with |
|---|---|---|
| load generators | 2 pods (test 17: one per node) | `PODS=4`, `PODS=auto` (one per node), `PODS_PER_NODE=2` |
| CPU per pod | none (with `PODS=auto`: 80% of the free CPU of the weakest node) | `CPU=16`, `CPU=auto`, `CPU_SHARE=90` |
| duration of every measured phase | 300 s (5 min) | `DURATION=60` (quick), `DURATION=1800` (steady state) |
| warmup before every timed measured phase | 30 s, not measured | `WARMUP=0` (quick), `WARMUP=300` (flash with a big write cache) |
| cooldown (write/prepare → read) | 0 s | `COOLDOWN=120`, or poll with `COOLDOWN_CMD=...` (see [../README.md](../README.md)) |
| preconditioning | `fill` (1× 1m sequential write) | `PRECOND=none`, `seq2x` (2× 128k), `steady` (SNIA SSS PTS random-write rounds; `PRECOND_BS`, `PRECOND_ROUND_S`, `PRECOND_MAX_ROUNDS`) |
| runs per test | 1 | `REPEATS=3`: median / min / max / CoV over 3 runs (see the main README, "Measurement quality") |
| steady-state / skew checks | unsteady > 10 % CoV/drift; skew > 125 % | `STEADY_COV=5 STEADY_DRIFT=5 SKEW_MAX_PCT=115` |
| dataset | 4t (4 TiB) in total; `FILE_SIZE=64g` files; files per pod = `DATASET_SIZE / PODS / 64g` | `DATASET_SIZE=10t`, `FILE_SIZE=16g` |
| latency target, avg/p99 ms | read `2/5`, write `2/10` (03, 04, 07: × 10) | `LAT_READ=1/4 LAT_WRITE=-/8` |

The dataset is written once per deployment (default `PRECOND=fill`: 1 MiB blocks, `-b 1m --direct --trunctosize`), by the first test that needs it; the
other tests reuse it after verifying the first and last file sizes (`/data/f1` and `/data/fN`) on the pods (sampled up to 32 pods). On mismatch the runner warns and re-prepares.
`PRECOND=seq2x` and `PRECOND=steady` are also supported on XFS (and write `precond.txt`); `PRECOND` is ignored by test 03 with `WRITE_MODE=fresh`.
Tests 08/09 use a second deployment with its own target and dataset.

Every run prints a summary with IOPS, MiB/s, read and write latency (avg, p99 ...), the CPU use of the busiest pod and a
`TARGET ... within / OVER the target` line, and appends one row per phase to `benchmarks/results/summary.csv`.

## The tests

### 01 – Max write IOPS

4k random writes (`--direct`) to the dataset files.  
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16` (256 IOs in flight per pod).

```bash
./benchmarks/xfs/01-write-iops.sh $B PODS=4
./benchmarks/xfs/01-write-iops.sh $B PODS=auto THREADS=16 IODEPTH=32
./benchmarks/xfs/01-write-iops.sh $B PODS=4 BS=8k DURATION=1800   # steady state of the flash
./benchmarks/xfs/01-write-iops.sh $B PODS=4 PRECOND=steady       # SNIA SSS PTS random-write preconditioning
```

### 02 – Max read IOPS

4k random reads of the prepared dataset.  
Defaults: `BS=4k` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/xfs/02-read-iops.sh $B PODS=4
./benchmarks/xfs/02-read-iops.sh $B PODS=auto IODEPTH=64
./benchmarks/xfs/02-read-iops.sh $B PODS=4 DATASET_SIZE=8t   # a dataset far beyond the cache
```

### 03 – Max write throughput

Sequential writes of large blocks.  
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4`.

```bash
./benchmarks/xfs/03-write-throughput.sh $B PODS=4
./benchmarks/xfs/03-write-throughput.sh $B PODS=auto BS=4m
./benchmarks/xfs/03-write-throughput.sh $B PODS=4 BLOCKVARPCT=50   # 2:1 compressible data
./benchmarks/xfs/03-write-throughput.sh $B PODS=4 WRITE_MODE=fresh  # new files (allocation) instead of rewriting the prepared ones
```

### 04 – Max read throughput

Sequential reads of large blocks from the dataset.  
Defaults: `BS=1m` `THREADS=8` `IODEPTH=4`.

```bash
./benchmarks/xfs/04-read-throughput.sh $B PODS=4
./benchmarks/xfs/04-read-throughput.sh $B PODS=auto BS=4m IODEPTH=8
```

### 05 – 70/30 mix, 32k-128k

70% reads / 30% writes, random, every IO 32k, 64k or 128k (`--rwmixpct`).  
Defaults: `BS_MIX=32k:1,64k:1,128k:1` `READ_PCT=70` `THREADS=16` `IODEPTH=8`.

```bash
./benchmarks/xfs/05-mix70-32k-128k.sh $B PODS=4
./benchmarks/xfs/05-mix70-32k-128k.sh $B PODS=4 READ_PCT=80 BS_MIX="16k:2,64k:1"
```

### 06 – 70/30 mix, 4k

The same with 4k IOs.  
Defaults: `BS_MIX=4k` `READ_PCT=70` `THREADS=16` `IODEPTH=16`.

```bash
./benchmarks/xfs/06-mix70-4k.sh $B PODS=4
./benchmarks/xfs/06-mix70-4k.sh $B PODS=4 READ_PCT=50
```

### 07 – 70/30 mix, 256k-1m

The same with large IOs.  
Defaults: `BS_MIX=256k:1,512k:1,1m:1` `THREADS=8` `IODEPTH=4`.

```bash
./benchmarks/xfs/07-mix70-256k-1m.sh $B PODS=4
```

### 08 – Read IOPS on one target

Like 02, but all pods on ONE PVC (ReadWriteOnce: on the same node; `ACCESS_MODE=ReadWriteMany` lets them spread). Shows whether one volume is a bottleneck. The whole `DATASET_SIZE` is on the one target.  
Defaults: as 02.

```bash
./benchmarks/xfs/08-single-target-read-iops.sh $B PODS=4
```

### 09 – Write IOPS on one target

Like 01, on the one shared target.  
Defaults: as 01.

```bash
./benchmarks/xfs/09-single-target-write-iops.sh $B PODS=4
```

### 10 – Latency at queue depth 1

4k random read, then 4k random write, one thread, one IO at a time on the first `LAT_PODS` (default `1`) daemon(s): the pure latency with p99, p99.9, p99.99. Keeps a multi-pod deployment in place without measuring N concurrent streams; set `LAT_PODS=all` for the old behaviour.  
Defaults: `BS=4k`, `LAT_PODS=1`, 1 thread, QD1, 5 min each phase.

```bash
./benchmarks/xfs/10-latency-qd1.sh $B PODS=4               # 1 active daemon (true QD1)
./benchmarks/xfs/10-latency-qd1.sh $B PODS=4 BS=16k
./benchmarks/xfs/10-latency-qd1.sh $B PODS=4 LAT_PODS=all  # 1 stream on every daemon
```

### 11 – Metadata

Create, stat and delete many empty files and directories (operations/s and latency).  
Defaults: `META_FILES=10000` files per thread, `THREADS=16`; `META_DIRS` = one directory per 1000 files.

```bash
./benchmarks/xfs/11-metadata.sh $B PODS=4
./benchmarks/xfs/11-metadata.sh $B PODS=4 META_FILES=10000 META_DIRS=1   # large directories
./benchmarks/xfs/11-metadata.sh $B PODS=4 META_FILES=10000 META_DIRS=1000   # many small directories
```

### 17 – Find the maximum within the latency target

A pod on every node (`PODS=auto`, `CPU=auto`), `SWEEP_TEST` with a growing load: IODEPTH `1 2 4 … 128` (03/04/07: `1 … 32`) at `THREADS` 16 (8), 5 min per step. It stops when
the latency target is missed, when two steps gain less than 3%, or when the pods run out of CPU, and prints
`BEST within target` with the settings of the best step. After a missed target it bisects between the last step
within it and the first over it (`FIND_REFINE`, 2 more steps). With `NET_GBPS` (Gbit/s of a node NIC) a full client
NIC stops it too (`NET-LIMITED`).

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

### 19 – Latency at fixed shares of the maximum (latency curve)

`SWEEP_TEST` (default 02) runs unlimited first (= 100 %), then once per `CURVE_PCTS` value (default `10 25 50 75 90`)
with every thread rate-limited to that share of the measured MiB/s. One table, `results/curve-<time>.txt`:
avg / p50 / p99 / p99.9 at every load. The load where p99 starts to climb (the knee) is the load to plan with.
Default here: `THREADS=32 IODEPTH=1`. Keep `IODEPTH=1` and raise `THREADS` for more load: with iodepth > 1 the rate limiter sends requests in bursts and elbencho drops some of them from the latency statistics (the run warns).

```bash
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=02 THREADS=32 IODEPTH=1            # 4k random read at 10 25 50 75 90 % of the max
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=01 THREADS=32 IODEPTH=1            # 4k random write
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=05 THREADS=16 IODEPTH=1 CURVE_PCTS="25 50 75 90 95"   # 70/30 mix
```

```
load%     target        ops/s      MiB/s    lat_avg        p50        p99      p99.9 steady    op
   25         38         9700         38       0.20       0.18       0.45       0.95 ok        READ
   50         77        19600         77       0.21       0.19       0.52       1.10 ok        READ
   90        138        35500        138       0.25       0.20       0.95       1.81 ok        READ
  100        154        39500        154       0.40       0.33       1.28       2.30 ok        READ
```

### 12 – Sweeps: one value at several steps, one table

`SWEEP_PODS` defaults to `1 2 4 8`, so give it for a fixed pod count too.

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

# the same tests on two systems, side by side (default: find-max on 01 02 03 04; ROUNDS=3 interleaves A/B/A/B)
./benchmarks/compare.sh xfs TARGETS="arrayA=sc-array-a arrayB=sc-array-b" ROUNDS=3

# bundle a run, sweep, or date with SHA-256 MANIFEST (checks for literal secrets)
./benchmarks/package.sh benchmarks/results/xfs/02-read-iops/<timestamp>

# only deploy the pods and run elbencho yourself (prints the commands)
./benchmarks/deploy.sh xfs $B PODS=auto

# remove the deployments and volumes of this protocol
./benchmarks/cleanup.sh xfs
```
