# elbencho Load-Test Suite (NFS · XFS · Raw Block · S3)

Ready-made storage load tests on Kubernetes, built on the Helm chart in [`../charts/elbencho`](../charts/elbencho)
and the image `rafmoshe2500/elbencho:3.3-3` (built from ../Dockerfile, see the main README).

Each test deploys N elbencho daemons (a StatefulSet) plus a small controller pod, prepares a dataset when needed,
runs the measured phase from the controller with `elbencho --hosts ...`, and saves the results on your machine.

A visual guide (in Hebrew) with the flow diagram and recommended commands per protocol:
[`docs/benchmarks-guide.html`](../docs/benchmarks-guide.html).

**Requirements:** `bash`, `kubectl` (pointing at the cluster), `helm`. Nothing else, not even python.
On Windows, use WSL or Git Bash.

```
benchmarks/
├── nfs/  xfs/  raw-block/  s3/      one folder per protocol
│   ├── README.md                    every test of the protocol with its defaults and commands
│   ├── profile.env                  protocol defaults (nconnect, StorageClass, endpoint, ...)
│   └── 01-write-iops.sh ... 18-put-get-delete-matrix.sh   (tests that don't apply to a protocol are not there)
├── run-suite.sh                     run several tests in a row
├── compare.sh                       the same tests on two or more storage systems, side by side (optional ROUNDS)
├── package.sh                       bundle a run, sweep, or date into a .tar.gz with SHA-256 MANIFEST (checks secrets)
├── deploy.sh                        only deploy the daemons, for elbencho runs by hand
├── cleanup.sh                       remove deployments / PVCs
├── profiles/                        named run profiles (quick.env, standard.env, research.env)
├── lib/                             entry point (run.sh), wrap.sh, params.txt, and sourced modules:
│                                    profile, plan, help, params, summary, sweeps, deploy, exec,
│                                    metrics, dataset, provenance, tests-{file,block,s3,ai}.sh
└── results/                         created on first run (git-ignored)
```

## Quick start

Pick a protocol connection string, preview with `PLAN=1`, and run with a profile:

```bash
B="STORAGE_CLASS=array-a"                                  # raw-block / xfs
N="NFS_SERVER=10.0.0.10 NFS_PATH=/export/bench"            # nfs
S="S3_ENDPOINT=http://s3-1:9000,http://s3-2:9000 S3_SECRET_NAME=s3-creds"

# 1. Inspect options (-h / --help for the key parameters, --help-adv for the full catalogue)
./benchmarks/raw-block/02-read-iops.sh --help
./benchmarks/run-suite.sh nfs --help
./benchmarks/lib/run.sh --help-adv

# 2. Preview without touching the cluster (no helm install, no PVC changes, no kubectl exec, no results written)
./benchmarks/raw-block/02-read-iops.sh $B PROFILE=quick PLAN=1
./benchmarks/run-suite.sh raw-block $B PROFILE=quick PLAN=1

# 3. Run a quick smoke suite (01, 02, 03, 04, 10 with 10s warmup / 60s duration)
./benchmarks/run-suite.sh raw-block $B PROFILE=quick

# 4. Run a single test with the research profile (or override any single parameter)
./benchmarks/raw-block/02-read-iops.sh $B PROFILE=research PODS=4
./benchmarks/nfs/02-read-iops.sh       $N PROFILE=quick DURATION=120 WARMUP=15
```

### Profiles (`PROFILE`)

Stored as pure `KEY=VALUE` files under `benchmarks/profiles/{quick,standard,research}.env` (distinct from `benchmarks/<proto>/profile.env`, which holds protocol connection/target defaults). Default is unset (today's behaviour; `PROFILE` is omitted from `params.env` and `env.json` when unset).

| Profile | `WARMUP` | `DURATION` | `REPEATS` | Extra settings |
|---|---|---|---|---|
| `quick` | `10` | `60` | `1` | `TESTS=sanity` (used by `run-suite.sh` when `TESTS` is not explicitly set), `REST=0` (no rest between tests) |
| `standard` | `30` | `300` | `1` | matches today's default timing |
| `research` | `60` | `600` | `3` | `COOLDOWN=60`, `CLIENT_CPU=1`, `PRECOND=steady` (**`raw-block` only** — skipped on `nfs`, `xfs` and `s3` unless explicitly passed) |

Each run logs which profile values were applied, kept explicit, or skipped, and records `PROFILE` in `params.env` and `env.json`. `run-suite.sh` and `compare.sh` (including `ARGS_<label>`) validate and forward `PROFILE` automatically.

### Parameter precedence

From highest to lowest:

1. Explicit CLI `KEY=VALUE` arguments (e.g. `DURATION=120`)
2. Explicit environment variables (e.g. `DURATION=120 ./benchmarks/...`)
3. Named profile (`PROFILE=quick|standard|research` → `benchmarks/profiles/<name>.env`)
4. Protocol defaults (`benchmarks/<proto>/profile.env`) and per-test defaults
5. Global defaults (`benchmarks/lib/run.sh`)

Profiles are parsed line by line (not blindly `source`d), so explicit CLI arguments and environment variables always win (e.g. `WARMUP=0` or `COOLDOWN=0` overrides `PROFILE=research`).

Two exceptions are applied by the profile loader (and logged as `skipped`): `PRECOND=steady` of `research` is set on
raw-block only, and the S3 matrix (test 18 / `pgd`) keeps its own timing defaults (`DURATION=600` per cell,
`WARMUP=0`) under every profile.

### Dry-run preview (`PLAN=1`)

Add `PLAN=1` to any test wrapper, `run.sh`, `deploy.sh`, `run-suite.sh` or `compare.sh` (for S3 test 18, `MATRIX_PLAN=1` stays as an alias). It resolves parameters, `PODS=auto` / `CPU=auto` (read-only `kubectl get nodes` / `pods`), `size_dataset`, `cache_check`, read-only PVC state, and rendered Helm values, then prints the deployment, dataset size, prepare decision, every `elbencho` command in order (`eb_show` form, secrets masked), and an estimated total time — then exits 0 with **no** `helm install`, PVC creation/deletion, `kubectl scale`, `kubectl exec`, Secret creation, or `RESULTS_DIR` writes. Read-only `kubectl` lookups are guarded with timeouts and skipped if `kubectl` is unavailable (when `PODS` is explicit). Sweeps (`12`/`17`), latency curves (`19`), the S3 matrix (`18`), and `REPEATS` list the planned steps and expand the first step in full.

Sample output (`./benchmarks/raw-block/02-read-iops.sh STORAGE_CLASS=local-block PODS=2 PVC_SIZE=5Gi DATASET_SIZE=4g PROFILE=research KEEP=0 PLAN=1`):

```
=== PLAN: raw-block 02-read-iops (REPEATS=3, profile: research) ===
--- Repeat 1 of 3 ---
=== PLAN: raw-block 02-read-iops (profile: research) [repeat 1] ===
Deployment:
  namespace:       elbencho-bench
  release:         eb-blk (layout: multi, instances/pod: 1)
  pods:            2 (spread: preferred, tolerate_all: 0)
  cpu / memory:    <unset> (limit: 0) / <unset>
  StorageClass:    local-block (access: ReadWriteOnce)
  PVC size:        5Gi (reuse existing 5Gi on 'local-block')
  AIO:             auto (not probed in PLAN=1; assumes native)
  keep:            1
  rendered values: ok (17 lines)
Dataset:
  size:            4.0 GiB (2048m per daemon)
  mode:            PREPARE=auto  PRECOND=steady  WRITE_MODE=overwrite
  prepare:         yes (base marker matches dev=2048m, precond=fill, requested PRECOND=steady)
Commands:
   1. [precond-r1] (unmeasured, 60s) elbencho --hosts "$ELBENCHO_HOSTS" -w --rand -b 4k -t 16 --iodepth 16 --direct --timelimit 60 --infloop -s 2048m --nosvcshare /dev/elbencho
      ... plus 4..24 more random-write round(s) of 60s each (total 5..25 rounds; stops early on SNIA SSS PTS steady state)
   2. [cooldown] (cooldown, 60s) wait 60s after 'precond-r1' before 'read-iops'
   3. [read-iops-warmup] (warmup, 60s) elbencho --hosts "$ELBENCHO_HOSTS" -r --rand -b 4k -t 16 --iodepth 16 --direct -s 2048m --nosvcshare --timelimit 60 --infloop /dev/elbencho
   4. [read-iops] (measured, 600s) elbencho --hosts "$ELBENCHO_HOSTS" --lat --latpercent --latpercent9s 2 -r --rand -b 4k -t 16 --iodepth 16 --direct -s 2048m --nosvcshare --timelimit 600 --infloop /dev/elbencho
Estimated step time:  17m to 37m (1020s..2220s) + deploy/overhead
--- Repeats 2..3 (2 more identical repeat(s); dataset reused, KEEP=1 between repeats) ---
[cleanup] KEEP=0: would remove release eb-blk after the last repeat
Estimated total time: 39m to 59m (2340s..3540s) + deploy/overhead
```

### Selecting tests in `run-suite.sh` (`TESTS`)

`TESTS` accepts space-separated numbers (`01 02`), wrapper names (`read-iops`, `02-read-iops`), shell globs matched against wrapper names (`"read-*"`, `"*read*"`, `"ai-*"`, `"0[1-4]"` — always quote so your shell does not expand them), and built-in aliases:

| Selector | Resolves to |
|---|---|
| `all` *(default)* | Standard suite: `01..11` (plus `16` on S3; excludes standalone `12`, `14`, `15`, `17`, `18`, `19`) |
| `sanity` | `01 02 03 04 10` (default when `PROFILE=quick` and `TESTS` is unset) |
| `iops` | `01 02 08 09` |
| `bw`, `throughput` | `03 04` |
| `latency` | `10` (excludes `19-latency-curve`; name `latency-curve` or `latency-*` to include it) |
| `mixed` | `05 06 07` |

Duplicates are removed while preserving first-seen order. `run-suite.sh` prints the resolved list before running, and exits with an error listing all valid aliases and protocol tests if any selector does not match.

### Built-in help (`--help` / `-h` / `--help-adv`)

Every entry point (`run.sh`, every protocol wrapper, `run-suite.sh`, `compare.sh`, `cleanup.sh`, `package.sh`, `deploy.sh`) supports `-h` / `--help` (usage, the ~12 most important parameters with defaults, precedence, and 3 examples) and `--help-adv` (the full parameter catalogue grouped by area). All help output is rendered from a single source of truth: [`lib/params.txt`](lib/params.txt) (`name|default|group|description`), without needing `kubectl` or `helm` on `PATH`.

## Examples: every kind of run

Every protocol folder also has its own README with every test, its defaults and ready commands:
[raw-block](raw-block/README.md) · [xfs](xfs/README.md) · [nfs](nfs/README.md) · [s3](s3/README.md).

Every parameter is `KEY=VALUE`, as an argument or as an environment variable (see [Parameter precedence](#parameter-precedence) above). Every example works the same way on every protocol;
only the connection settings differ:

| protocol | connection settings |
|---|---|
| `raw-block` | `STORAGE_CLASS=<a StorageClass with volumeMode: Block>` |
| `xfs` | `STORAGE_CLASS=<a StorageClass that formats XFS>` (CSI: `parameters.csi.storage.k8s.io/fstype: xfs`) |
| `nfs` | `NFS_SERVER=10.0.0.10 NFS_PATH=/export/bench`, or `NFS_STORAGE_CLASS=<an RWX StorageClass>` |
| `s3` | `S3_ENDPOINT=http://s3-1:9000,http://s3-2:9000 S3_SECRET_NAME=s3-creds` (Secret: see below) |

```bash
B="STORAGE_CLASS=array-a"                                  # raw block / xfs
N="NFS_SERVER=10.0.0.10 NFS_PATH=/export/bench"            # nfs
S="S3_ENDPOINT=http://s3-1:9000,http://s3-2:9000 S3_SECRET_NAME=s3-creds"

# S3 credentials, once
kubectl create namespace elbencho-bench
kubectl -n elbencho-bench create secret generic s3-creds \
  --from-literal=AWS_ACCESS_KEY_ID=... --from-literal=AWS_SECRET_ACCESS_KEY=...
```

### 1. One test at a fixed load
```bash
./benchmarks/raw-block/01-write-iops.sh       $B PODS=4 THREADS=16 IODEPTH=32    # 4k random write
./benchmarks/raw-block/02-read-iops.sh        $B PODS=4 THREADS=16 IODEPTH=32    # 4k random read
./benchmarks/raw-block/03-write-throughput.sh $B PODS=4 BS=1m                    # sequential write
./benchmarks/raw-block/04-read-throughput.sh  $B PODS=4 BS=4m                    # sequential read
./benchmarks/xfs/05-mix70-32k-128k.sh         $B PODS=4 READ_PCT=80              # 80/20 random mix
./benchmarks/nfs/02-read-iops.sh              $N PODS=8 NCONNECT=16 RSIZE=65536
./benchmarks/s3/02-read-iops.sh               $S PODS=8 THREADS=64 OBJ_SIZE=64k
./benchmarks/xfs/08-single-target-read-iops.sh $B PODS=4      # all pods on ONE volume (same node for RWO)
./benchmarks/raw-block/10-latency-qd1.sh      $B PODS=4                           # pure QD1 latency on 1 daemon (LAT_PODS=1 default)
./benchmarks/raw-block/10-latency-qd1.sh      $B PODS=4 LAT_PODS=all              # 1 thread on every daemon (4 concurrent streams)
./benchmarks/nfs/11-metadata.sh               $N PODS=4 META_FILES=10000          # create / stat / delete
```

### 2. The maximum within the latency target (test 17)
A load generator on every node (`PODS=auto`, `CPU=auto`), growing load, stops at the latency target of the
protocol (see "Latency targets"). One run per direction and kind:
```bash
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=01     # max write IOPS   (IODEPTH 1 -> 128)
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02     # max read IOPS
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=03     # max write MiB/s  (IODEPTH 1 -> 32, 1m blocks)
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=04     # max read MiB/s
./benchmarks/xfs/17-find-max.sh       $B SWEEP_TEST=01
./benchmarks/nfs/17-find-max.sh       $N SWEEP_TEST=02 NCONNECT=16
./benchmarks/s3/17-find-max.sh        $S SWEEP_TEST=02     # THREADS 8 -> 256

# own targets, shorter steps (2 min instead of 5), two daemons per node, only worker nodes
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=01 LAT_WRITE=1/5 \
  DURATION=120 PODS_PER_NODE=2 NODE_SELECTOR=node-role.kubernetes.io/worker= TOLERATE_ALL=0
# own ladder: more threads per pod and deeper queues
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02 THREADS=32 SWEEP_IODEPTH="8 16 32 64 128 256"
```

### 3. Compare two storage systems (same tests, same pods, same dataset)
```bash
# two distributed block arrays: max write/read IOPS and MiB/s on each, then a table side by side
./benchmarks/compare.sh raw-block TARGETS="arrayA=sc-array-a arrayB=sc-array-b"
# the same on XFS, with fixed-load tests too
./benchmarks/compare.sh xfs TARGETS="arrayA=sc-array-a arrayB=sc-array-b" ITEMS="max:01 max:02 03 04 05"
# two NFS servers with different export paths
./benchmarks/compare.sh nfs TARGETS="old=10.0.0.10 new=10.0.0.20" ARGS_old="NFS_PATH=/vol1" ARGS_new="NFS_PATH=/exports/bench"
# two S3 systems
./benchmarks/compare.sh s3 TARGETS="minio=http://minio:9000 ceph=http://rgw:8080" S3_SECRET_NAME=s3-creds
# interleaved A/B/A/B (3 rounds): median, CoV, and "not significant" when diff < combined CoV
./benchmarks/compare.sh raw-block TARGETS="arrayA=sc-array-a arrayB=sc-array-b" ROUNDS=3
```
See "Comparing storage systems" below.

### 4. Sweeps: how a value changes the result (test 12)
Test 12 runs another test (`SWEEP_TEST`, default 02) once per step and prints one table, with a latency verdict
per step. Each `SWEEP_*` variable is one dimension; give one or several, and every combination runs.
See "Sweeps" below for all kinds.
```bash
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS="8 4 2 1"                   # load generators
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=01 SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8 16 32 64 128"  # queue depth
./benchmarks/xfs/12-scaling-sweep.sh       $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_THREADS="4 8 16 32"   # threads
./benchmarks/nfs/12-scaling-sweep.sh       $N SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_NCONNECT="1 4 8 16"   # nconnect
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g"  # cache
```

### 5. A whole suite on one deployment
```bash
./benchmarks/run-suite.sh raw-block $B PODS=auto                           # 01..10 (11 needs a filesystem)
./benchmarks/run-suite.sh xfs $B TESTS="01 02 03 04" PODS=8 CONTINUE=1     # continue after a failed test
./benchmarks/run-suite.sh s3 $S TESTS="01 02 05" PODS=8
./benchmarks/run-suite.sh nfs $N PROFILE=quick                             # sanity set (01 02 03 04 10), 10s/60s
./benchmarks/run-suite.sh s3 $S TESTS="read-* latency" PODS=8 PLAN=1       # symbolic names + globs, dry run
```

### 6. Datasets, data content and cache
```bash
./benchmarks/raw-block/02-read-iops.sh $B DATASET_SIZE=10t                 # 10 TiB in total, split over the pods
./benchmarks/xfs/02-read-iops.sh       $B DATASET_SIZE=2t FILE_SIZE=16g    # 2 TiB in files of 16 GiB
./benchmarks/s3/02-read-iops.sh        $S DATASET_SIZE=200g OBJ_SIZE=64k   # 200 GiB in 64 KiB objects
./benchmarks/s3/04-read-throughput.sh  $S DATASET_SIZE=8t OBJ_SIZE=1g      # 8 TiB in 1 GiB objects
./benchmarks/nfs/02-read-iops.sh       $N STORAGE_CACHE=1t CACHE_CHECK=fail   # stop if the dataset < 2 x cache
./benchmarks/xfs/03-write-throughput.sh $B BLOCKVARPCT=50                  # 2:1 compressible data
./benchmarks/raw-block/01-write-iops.sh $B DURATION=1800                   # steady state of the flash
./benchmarks/raw-block/02-read-iops.sh $B PREPARE=always                   # write the dataset again
```

### 7. Pods, CPU and the cluster
```bash
./benchmarks/raw-block/02-read-iops.sh $B PODS=auto                         # a pod on every node, CPU=auto
./benchmarks/raw-block/02-read-iops.sh $B PODS=auto CPU=16 CPU_LIMIT=1      # 16 dedicated cores per pod
./benchmarks/raw-block/02-read-iops.sh $B PODS=6 SPREAD=required NODE_SELECTOR=role=bench MEMORY=8Gi
./benchmarks/xfs/01-write-iops.sh $B HELM_ARGS="--set securityContext.seccompProfile.type=Unconfined"
./benchmarks/raw-block/01-write-iops.sh $B IMAGE_REPO=registry.local/elbencho IMAGE_TAG=3.3-3
```

### 8. AI workloads (nfs, s3)
```bash
./benchmarks/nfs/14-ai-training.sh  $N TRAIN_PRESET=unet3d CKPT_MODE=async PODS=8 TRAIN_REQUIRED_MIBS=1500
./benchmarks/s3/15-ai-inference.sh  $S MODEL_SIZE=140g MODEL_SHARDS=30 PODS=16
./benchmarks/s3/16-range-read.sh    $S OBJ_SIZE=512m PODS=8
```

### 9. S3 PUT / GET / DELETE matrix (test 18)
```bash
./benchmarks/s3/18-put-get-delete-matrix.sh $S PLAN=1               # objects, data, first cell commands, nothing runs (alias: MATRIX_PLAN=1)
./benchmarks/s3/18-put-get-delete-matrix.sh $S                      # 216 tests, 10 min each -> results/matrix-<date>.csv
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_DELETE=end    # all PUT+GET first, all DELETEs at the end
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_MODE=count    # every object once per test instead of 10 min
./benchmarks/s3/18-put-get-delete-matrix.sh $S MATRIX_RESUME=matrix-20261123-101500   # go on after an interruption
./benchmarks/s3/18-put-get-delete-matrix.sh $S REST=1200              # rest 20 min between tests (default 10 min)
./benchmarks/s3/18-put-get-delete-matrix.sh $S REST=0                 # no rest between tests
```
Pods `1 … 1024` × threads `1 … 32` × PUT / GET / DELETE × large (1–4 MiB) and small (3–4 KiB) objects of random
size, one CSV row per test. Columns, sizes and the storage-side latency (Prometheus or your own command):
[s3/README.md](s3/README.md#18--put--get--delete-matrix-216-tests-one-csv).
Between two tests the matrix rests `REST` seconds (default 600 = 10 min; not before the very first test), so the
storage can finish the background work of the previous one (metadata updates, garbage collection, the deletes)
before the next one is measured. `REST=0` turns it off; `PLAN=1` shows the pauses and counts them in the time.

### 10. elbencho by hand, without the test scripts
```bash
./benchmarks/deploy.sh raw-block $B PODS=auto       # only deploy: daemons on every node + controller pod
kubectl -n elbencho-bench exec -it deploy/eb-blk-elbencho-ctl -- bash
elbencho --hosts "$ELBENCHO_HOSTS" -w --direct --rand -t 16 --iodepth 32 -b 4k -s 100g --nosvcshare \
  --timelimit 120 --lat --latpercent /dev/elbencho
```
- `deploy.sh` uses the same settings as the tests (`PODS`, `CPU`, volumes, ...) and prints the exact commands for
  the protocol. After any test (`KEEP=1`, the default) the deployment stays, so you can also exec in right away.
- The controller pod has `ELBENCHO_HOSTS` (all daemons, port 1611) and `ELBENCHO_HOSTS_2` (port 1612, nfs/s3,
  for a second run at the same time). On S3, `$ELBENCHO_S3` holds `--s3endpoints/--s3key/--s3secret`: elbencho
  3.3-3 does **not** read the endpoint from `AWS_ENDPOINT_URL` (verified), so pass it on every run.
- Targets: `/dev/elbencho` (raw block), `/data` (nfs, xfs; the suite's dataset is `/data/f1..fN`), bucket names (s3).
- On per-pod volumes (raw block, xfs, nfs multi) add `--nosvcshare`, so every daemon works on its whole volume.
  Never on shared targets (one bucket, one export dir): see "Which data does each host work on?" in the main README.
- Without the suite at all, the chart itself has `mode=standalone` (a shell pod), `mode=job` and a coordinator Job:
  see the main [README](../README.md).

### 11. Long runs and cleanup
```bash
DETACH=1 ./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=01   # default: survives a lost VPN/SSH connection
./benchmarks/cleanup.sh raw-block                          # remove deployments + volumes of a protocol
./benchmarks/cleanup.sh raw-block RELEASE_PREFIX=cmp-arraya  # remove one system of a comparison
./benchmarks/cleanup.sh all DELETE_NAMESPACE=1
```

### 12. Numbers you can trust: warmup, steady state, repeats
```bash
# 3 runs of the same test: median / min / max and the spread between them (the dataset is written once)
./benchmarks/raw-block/02-read-iops.sh $B PODS=4 REPEATS=3
# -> results/rep-<date>-raw-block-02.txt:
#    phase   runs  ops/s(med)  min     max     cov%  MiB/s(med) rd_avg rd_p99 ... steady
#    read-iops  3     412000  405100  415800   1.3     1609      0.62   1.90       ok

# flash with a large write cache: 5 min warmup, 30 min measured, unsteady above 5 %
./benchmarks/xfs/01-write-iops.sh $B WARMUP=300 DURATION=1800 STEADY_COV=5 STEADY_DRIFT=5

# find-max where every step is the median of 3 runs (the ladder stops on the median, not on one lucky run)
./benchmarks/nfs/17-find-max.sh $N SWEEP_TEST=02 REPEATS=3

# a quick look: no warmup, 1 min per phase
./benchmarks/s3/02-read-iops.sh $S WARMUP=0 DURATION=60
```

### 13. New data vs. overwrite (`WRITE_MODE`)
```bash
./benchmarks/xfs/03-write-throughput.sh $B WRITE_MODE=fresh       # new files: the filesystem allocates while writing
./benchmarks/xfs/03-write-throughput.sh $B                        # default overwrite: rewrites the prepared files
./benchmarks/s3/01-write-iops.sh $S WRITE_MODE=fresh              # every PUT creates a new key (removed afterwards)
./benchmarks/s3/03-write-throughput.sh $S WRITE_MODE=fresh DATASET_SIZE=2t   # big enough to last DURATION
```

### 14. Latency at the load you will really run (test 19)
```bash
# read IOPS: first unlimited (100 %), then every thread rate-limited to 10 25 50 75 90 % of that
./benchmarks/raw-block/19-latency-curve.sh $B SWEEP_TEST=02 PODS=4
# -> results/curve-<date>.txt:
#    load%   target   ops/s   MiB/s  lat_avg   p50    p99   p99.9 steady  op
#       10     15.4    3950    15.4     0.21  0.19   0.45    0.90 ok      READ
#       50     77.0   19700    77.0     0.24  0.21   0.60    1.30 ok      READ
#       90    138.6   35400   138.3     0.31  0.25   1.10    2.20 ok      READ
#      100    154.3   39500   154.3     0.40  0.33   1.28    2.30 ok      READ

# write throughput, own points on the curve
./benchmarks/xfs/19-latency-curve.sh $B SWEEP_TEST=03 CURVE_PCTS="20 40 60 80 90 95"

# S3 GET of 4k objects
./benchmarks/s3/19-latency-curve.sh $S SWEEP_TEST=02 THREADS=32
```

### 15. Is the client network the limit? (`NET_GBPS`)
```bash
# the load generator nodes have 25 Gbit/s NICs: a node above 80 % of that makes the result NET-LIMITED
./benchmarks/nfs/04-read-throughput.sh $N PODS=auto NET_GBPS=25
# -> [bench] network (node NICs, all traffic of the nodes): busiest node 21.30 Gbit/s (85% of NET_GBPS=25), all 63.10 Gbit/s
#    WARNING: NET-LIMITED: ... spread the load over more nodes

# find-max on S3 throughput stops when a node's NIC is full, not when the storage is
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=04 NET_GBPS=100 NET_MAX_PCT=70
```

### 16. Find-max: a finer answer, and how many load generators a node needs
```bash
# the ladder doubles the load (IODEPTH 1 2 4 8 ...). After the first step over the target, 2 more steps bisect
# between the last good and the first bad step (default in test 17): IODEPTH 16 ok, 32 over -> tries 24, then 20 or 28
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02 LAT_READ=1/3
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02 LAT_READ=1/3 FIND_REFINE=3    # one step more (1/8 of the gap)
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=02 FIND_REFINE=0                 # plain ladder

# a whole ladder with 1, 2 and 4 daemons on every node: does a node need more than one load generator?
./benchmarks/s3/17-find-max.sh $S SWEEP_TEST=01 PODS=auto SWEEP_PODS=auto SWEEP_PODS_PER_NODE="1 2 4"
```

### 17. Preconditioning flash / block storage (`PRECOND`, raw-block and XFS)
```bash
./benchmarks/raw-block/01-write-iops.sh $B PRECOND=seq2x                    # 2x sequential 128k writes before testing
./benchmarks/raw-block/01-write-iops.sh $B PRECOND=steady                   # 4k random-write rounds until SNIA SSS PTS steady state
./benchmarks/raw-block/01-write-iops.sh $B PRECOND=steady PRECOND_BS=8k PRECOND_ROUND_S=120 PRECOND_MAX_ROUNDS=30
./benchmarks/xfs/01-write-iops.sh       $B PRECOND=seq2x                    # also works on XFS
./benchmarks/raw-block/02-read-iops.sh  $B PRECOND=none                     # skip preconditioning completely
```
See "Preconditioning (`PRECOND`, SNIA SSS PTS)" below for the `precond.txt` format and criteria.

### 18. Cooldown between writes and reads, rest between tests (`COOLDOWN`, `COOLDOWN_CMD`, `REST`)
```bash
# wait 120 s after prepare (or a preceding write phase) before starting a read phase
./benchmarks/raw-block/02-read-iops.sh $B PREPARE=always COOLDOWN=120

# wait across sequential tests in a suite (01 writes -> cooldown -> 02 reads)
./benchmarks/run-suite.sh raw-block $B TESTS="01 02" PODS=4 COOLDOWN=120

# poll a vendor CLI on the operator host until write cache is flushed (or 600 s timeout)
./benchmarks/raw-block/02-read-iops.sh $B PREPARE=always COOLDOWN=600 \
  COOLDOWN_CMD='test "$(array-cli cache-dirty-pct)" -lt 2'

# run-suite.sh rests 10 min between two tests by default (REST=600, storage background work); change or turn off:
./benchmarks/run-suite.sh raw-block $B TESTS="01 02 03" REST=300
./benchmarks/run-suite.sh raw-block $B TESTS="01 02 03" REST=0
```

### 19. Pure single-stream latency on a multi-pod deployment (`LAT_PODS`)
```bash
# keeps the 8-pod deployment up, but runs test 10 on only the first daemon (1 stream, QD1)
./benchmarks/raw-block/10-latency-qd1.sh $B PODS=8
./benchmarks/nfs/10-latency-qd1.sh       $N PODS=auto         # default LAT_PODS=1
./benchmarks/s3/10-latency-qd1.sh        $S PODS=8 LAT_PODS=all   # old behaviour: 1 stream per daemon
# -> [bench] test 10 (latency): using the first 1 of 8 daemon(s) (LAT_PODS=1; set LAT_PODS=all for all daemons)
```

### 20. Packaging results for sharing (`package.sh`)
```bash
./benchmarks/package.sh benchmarks/results/raw-block/02-read-iops/20261217-103418   # one run
./benchmarks/package.sh sweep-20261217-030428                                       # sweep + all its runs
./benchmarks/package.sh compare-20261217-103832                                     # comparison + all rounds
./benchmarks/package.sh 2026-12-17 OUT=/tmp/bench-20261217.tar.gz                   # whole day
# verify after extracting:
tar -xzf benchmarks/results/package-raw-block-02-read-iops-20261217-103418.tar.gz \
  && (cd package-raw-block-02-read-iops-20261217-103418 && sha256sum -c MANIFEST)
```
For S3 runs the secret value to scan for is also read from the run's Kubernetes Secret
(`existingSecret` in the run's `values.yaml`; only if its uid / resourceVersion still match `s3-secret.id`, saved at
the deploy and set as pod annotation `elbencho.io/s3-secret-version`, so a rotated Secret restarts the pods; a Secret that
changed during the run drops the record), and every file is checked for generic leaks too
(`Authorization: Bearer|Basic ...` headers, `user:password@` URLs). If the S3 secret value cannot be found
(no `S3_SECRET_KEY` / `AWS_SECRET_ACCESS_KEY` and the Secret is not readable), the bundle is refused:
pass `S3_SECRET_KEY=<secret>` as an argument (used only for the scan; an environment variable does not count, and one
value covers only runs of one Secret), or `ALLOW_UNSCANNED=1` to bundle with only the generic checks. Runs made before
`s3-secret.id` existed need one of the two.

## The tests

| # | Test | NFS / XFS (files) | Raw block | S3 |
|---|---|---|---|---|
| 01 | Max write IOPS | 4k random write, `--direct`, threads × iodepth | same, on `/dev/elbencho` | PUT of 4k objects |
| 02 | Max read IOPS | 4k random read | same | GET of 4k objects (`--s3fastget`) |
| 03 | Max write throughput | 1m sequential write | same | multipart PUT, 256m objects, 16m parts |
| 04 | Max read throughput | 1m sequential read | same | GET with 16m ranges |
| 05 | 70/30 mix, 32k–128k | `--rwmixpct 70 --rand -b 32k:1,64k:1,128k:1` | same | 70% reader / 30% writer threads, objects of 32k/64k/128k |
| 06 | 70/30 mix, ≤4k | `-b 4k` (change with `BS_MIX`) | same | objects of 1k/2k/4k |
| 07 | 70/30 mix, 256k–1m | `-b 256k:1,512k:1,1m:1` | same | objects of 256k/512k/1m |
| 08 | Max read IOPS on ONE target | all pods on one PVC / one export dir | all pods on one device (same node) | all pods on one bucket |
| 09 | Max write IOPS on ONE target | same as 08, write | same | same |
| 10 | Latency at QD1 *(extra)* | 1 thread, iodepth 1 on the first `LAT_PODS` (default 1) daemon(s), 4k random read + write, p99/p99.9/p99.99 | same | 1 thread PUT + GET on the first `LAT_PODS` (default 1) daemon(s) |
| 11 | Metadata *(extra)* | create / stat / delete of many empty files | n/a | PUT / LIST / HEAD / DELETE |
| 12 | Sweep *(extra)* | runs another test once per step of `SWEEP_PODS` / `SWEEP_THREADS` / `SWEEP_IODEPTH` / `SWEEP_NCONNECT` / `SWEEP_DATASET_SIZE` and prints a table (see "Sweeps") | same | same |
| 14 | AI training | NFS: MLPerf-style epochs over a sample dataset + checkpoint + restore (see below) | n/a | same on S3 |
| 15 | AI inference | NFS: model load at cold start + lookups + KV-cache offload (see below) | n/a | same on S3 |
| 16 | Range reads | n/a | n/a | random byte-range GETs (`RANGE_BS`, default `64k:1,1m:2,8m:1`) at random offsets of large objects (`OBJ_SIZE`, 256m). This is the Parquet/ORC pattern of Trino/Spark |
| 17 | Find max | load ladder on `SWEEP_TEST` (IODEPTH `1 … 128`, throughput `1 … 32`) that stops at the latency target, at saturation, or when the daemons run out of CPU | same | same, with a THREADS ladder (`8 … 256`) |
| 18 | PUT / GET / DELETE matrix | n/a | n/a | 216 tests in a row: pods `1 4 16 64 256 1024` × threads `1 2 4 8 16 32` × PUT, GET, DELETE × objects of random size, large (1–4 MiB) and small (3–4 KiB), 10 minutes each (`MATRIX_MODE=time`, `DURATION=600`) or every object once (`MATRIX_MODE=count`). One CSV row per test with total and per-request (clat) latency, p50/p90/p99, storage-side latency and client CPU (see [s3/README.md](s3/README.md#18--put--get--delete-matrix-216-tests-one-csv)) |
| 19 | Latency curve | `SWEEP_TEST` (default 02) unlimited, then every thread rate-limited to `CURVE_PCTS` % (`10 25 50 75 90`) of that maximum: avg / p50 / p99 / p99.9 at every load (see "Latency vs. load") | same | same (01 02 03 04 08 09 16; not the mixes) |

`compare.sh` runs any of these on two or more storage systems and prints them side by side.

Test 13 (iodepth sweep) is now test 12 with `SWEEP_IODEPTH`, see "Sweeps".

**Two layouts:**
- **Tests 01–07 (multi):** every daemon has its **own** target, and the result is the total for the whole system.
  - XFS / raw block: one PVC per pod.
  - NFS: a private directory per pod on the export (`subPathExpr`).
  - S3: load spread over `BUCKETS` buckets.
  - File and block tests use `--nosvcshare`, so every daemon works on its full own part of the dataset.
- **Tests 08–09 (single):** **one** target shared by all daemons. The dataset is split between them, which shows
  whether a single volume or bucket becomes the bottleneck.
  - A RWO volume (XFS / raw block) can only be shared by pods on the **same node**, so the runner adds the
    pod affinity for that. For multi-node sharing you need RWX: `ACCESS_MODE=ReadWriteMany`.

## Shared defaults

These defaults apply across **all four protocols** (each protocol README only lists what differs — connection settings, dataset size, latency targets, and protocol-specific notes):

| | Default | Change with |
|---|---|---|
| profile | none | `PROFILE=quick`, `standard`, `research` (see [Profiles](#profiles-profile)) |
| load generators | 2 pods (test 17, `compare.sh`: `auto`) | `PODS=4`, `PODS=auto` (one per node), `PODS_PER_NODE=2` |
| CPU per pod | none (with `PODS=auto`: 80% of free CPU of weakest node) | `CPU=16`, `CPU=auto`, `CPU_SHARE=90` |
| duration of every measured phase | 300 s (5 min; test 18: 600 s) | `DURATION=60` (quick), `DURATION=1800` (steady state) |
| warmup before every timed measured phase | 30 s, not measured (test 18: 0 s) | `WARMUP=0` (quick), `WARMUP=300` (flash with a big write cache) |
| cooldown (write/prepare → read) | 0 s | `COOLDOWN=120`, or poll with `COOLDOWN_CMD=...` |
| runs per test | 1 | `REPEATS=3`: median / min / max / CoV over 3 runs (see [Measurement quality](#measurement-quality)) |
| steady-state / skew checks | unsteady > 10 % CoV/drift; skew > 125 % | `STEADY_COV=5 STEADY_DRIFT=5 SKEW_MAX_PCT=115` |
| dataset prepare | `auto` (marker + cheap verification) | `PREPARE=always`, `PREPARE=never` |
| keep deployment | `1` (reused between tests) | `KEEP=0` (removes release + volumes afterwards) |
| dry run | `0` | `PLAN=1` (prints plan without touching the cluster) |

Every run prints a summary with IOPS, MiB/s, read and write latency (avg, p99, …), the CPU use of the busiest pod, daemon skew (`SKEW%`), and a `TARGET ... within / OVER the target` line, writes `params.env`, `values.yaml`, `env.json`, and `commands.sh` (masked), and appends one row per phase to `benchmarks/results/summary.csv` (see [Results](#results)).

## Parameters

The machine-readable single source of truth for all parameters is [`lib/params.txt`](lib/params.txt) (`name|default|group|description`), printed by `--help-adv`.
"What changing it does" is the effect on the measurement. Concurrency = requests in flight = `PODS × THREADS ×
IODEPTH` (S3 IOPS tests: `PODS × THREADS`).

### Load and test shape (all protocols)
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `PODS` | 2 (test 17, compare: `auto`) | elbencho daemons (load generators). `auto` = `PODS_PER_NODE` on every Ready node | More pods = more concurrency **and** more client CPU and network. Raise it when a result is `CLIENT-LIMITED` or one node's network is full. Changes the dataset split (one dataset in total) |
| `PODS_PER_NODE` | 1 | `PODS=auto`: daemons per node | 2+ uses more of each node's CPU; helps when one pod per node is CPU-bound. NFS: pods on one node share the mount's connections, so it helps less |
| `TOLERATE_ALL` | 1 with `PODS=auto`, else 0 | tolerate every taint | 1 = control-plane / tainted nodes generate load too. 0 = only untainted nodes |
| `NODE_SELECTOR` | – | `key=value` node label | Limits the load generators (and `PODS=auto`) to these nodes, e.g. keep them off the storage nodes |
| `SPREAD` | preferred | `preferred`, `required`, `none` (with `PODS=auto` it is set automatically) | `required` = at most one pod per node (fails if there are more pods than nodes); `none` = may pile up on one node and hit its CPU/network |
| `THREADS` | 16 (IOPS), 8 (throughput); S3 32 / 16 | I/O threads per daemon | More threads = more concurrency and more CPU. On S3 IOPS tests it is the only per-pod concurrency knob |
| `IODEPTH` | 16 (IOPS), 4 (throughput) | async queue depth per thread (libaio) | Raises concurrency at low CPU cost: IOPS grow until the storage saturates, then only latency grows. No effect on S3 whole-object requests |
| `BS` | 4k (IOPS), 1m (throughput) | block size per IO (S3: object size / part size) | Bigger blocks = fewer IOPS, more MiB/s, higher latency per IO. 4k shows the IO path, 1m+ the bandwidth |
| `BS_MIX` | per test 05/06/07 | weighted sizes, e.g. `16k:2,64k:1` | Makes the mix look like a real application |
| `READ_PCT` | 70 | read share in tests 05–07 | Higher = more reads; writes are usually the costlier side on flash with protection (RAID/EC/replication) |
| `DURATION` | 300 (5 min, every test; S3 matrix 18: 600) | seconds per measured phase (every step of a sweep / find-max too) | Longer = steadier numbers; 1800 for flash steady state; shorter (60) for a quick look (garbage collection, write cache full) |
| `EXTRA_ARGS` | – | extra elbencho args for the measured phases (not the dataset prepare). The `phase '...': elbencho ...` log line shows the full command with them, ready to paste into the controller pod | Anything elbencho supports, e.g. `--lathisto`, `--s3fastput --cpu` |

### Latency targets
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `LAT_READ` | block, xfs, nfs: `2/5`; S3: `30/90` | read target, `avg/p99` in ms | Every run prints `TARGET ... within / OVER`; test 17 stops at the first step over it. Higher = test 17 goes to a higher load (more IOPS, worse latency). `-/5` = only p99, `2` = only average, empty = no target |
| `LAT_WRITE` | block, xfs: `2/10`; nfs: `5/15`; S3: `30/90` | write target, `avg/p99` in ms | Same, for writes. In a mix both are checked, each on its own direction |
| `TPUT_LAT_FACTOR` | 10 (S3: 1) | multiplier of the targets for 03, 04, 07 | A 1 MiB IO takes longer than a 4k IO. Lower = throughput ladders stop earlier |
| `SWEEP_TEST` | 02 | the test a sweep / test 17 runs | 01 write IOPS, 02 read IOPS, 03 / 04 write / read throughput, any of 01–11, 16 |
| `SWEEP_PODS` / `SWEEP_THREADS` / `SWEEP_IODEPTH` / `SWEEP_NCONNECT` / `SWEEP_DATASET_SIZE` | see "Sweeps" | the steps of a sweep | Defines the ladder; finer steps = a more precise maximum, more runs |

### Datasets (all protocols)
Give the total size and the size of one file / object; the runner computes the rest (files per daemon, objects
per thread, the volume size). See "Datasets" below.
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `DATASET_SIZE` | nfs, xfs, raw block: 4t; S3: 16g (IOPS tests, mixes), 4t (03, 04, 16) | total size of all daemons together | Bigger = more than any cache holds and longer until the same data is hit again; longer first prepare (4 TiB at 5 GiB/s ≈ 14 min) |
| `FILE_SIZE` | 64g | nfs, xfs: size of one dataset file | Files per daemon = dataset per daemon / `FILE_SIZE`. Smaller = more files (more parallel files, more metadata) |
| `OBJ_SIZE` | 4k (01 02 08 09), 256m (03 04 16) | S3: size of one object | Objects per thread = `DATASET_SIZE / (OBJ_SIZE × PODS × THREADS)`. Bigger = fewer ops/s, more MiB/s |
| `BS_MIX` | per test 05/06/07 | S3 mixes: object sizes; files/block: IO sizes | S3 mixes: number of objects = `DATASET_SIZE / average size` |
| `IOPS_COVER_MIN` | 20 | minutes the random IO of an IOPS test should need to go once through the dataset | After every IOPS test the runner prints the real time at the measured rate and warns below this, with the `DATASET_SIZE` needed |
| `PVC_SIZE` | sized for the dataset | volume per daemon (xfs, raw block) | Existing volumes that are large enough are reused; smaller ones (or another StorageClass) are deleted and created again, and the dataset is prepared again |
| `PREPARE` | auto | `auto`, `always`, `never` | `auto` checks the StatefulSet marker and then verifies the dataset cheaply (first/last file size, PVC UIDs + `blockdev --getsize64`, or first/last S3 object `--stat`), warning and re-preparing on mismatch. `never` skips both prepare and validation |
| `PRECOND` | fill | raw-block and XFS only: `none`, `fill`, `seq2x`, `steady` | `fill` = single 1m sequential write (default); `none` = skip; `seq2x` = 2× sequential 128k writes; `steady` = random-write rounds until SNIA SSS PTS steady state. Recorded in `elbencho-bench/dataset-precond`; `fill` preserves an existing `seq2x`/`steady` state |
| `PRECOND_BS` | 4k | `PRECOND=steady`: random-write block size (≥ 512 bytes) | Match the random-write test block size (e.g. `4k` or `8k`). Recorded in the marker |
| `PRECOND_ROUND_S` | 60 | `PRECOND=steady`: length of each random-write round in seconds | Longer rounds smooth out short bursts (SNIA PTS commonly uses 60 s or 1–5 min) |
| `PRECOND_MAX_ROUNDS` | 25 | `PRECOND=steady`: maximum number of rounds before giving up | Steady state needs a 5-round window; if not reached, the run warns and marks `steady-unreached` |
| `STORAGE_CACHE` | – | cache of the storage system, e.g. `512g` | Warns when the dataset is smaller than 2 × the cache |
| `BLOCKVARPCT` | – (100) | random share of every written block | 100 = incompressible (worst case), 50 ≈ 2:1 compressible, 0 = dedupable. Lower values make arrays with data reduction look faster |

### Measurement quality (all protocols, see "Measurement quality" below)
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `WARMUP` | 30 (S3 matrix 18: 0) | seconds of the same load before every timed measured phase, not measured | Gets the storage out of its idle state (empty write cache, cold read cache, idle CPUs, new S3 connections). 0 = off. Longer (120–300) for flash with large write caches |
| `COOLDOWN` | 0 | seconds to wait between a write phase (or `prepare`/`precond`) and a following read/mixed phase (0 = off) | Lets write caches / NVRAM / SCM tiers flush asynchronously before reads start. Also applies across consecutive tests in `run-suite.sh` and `REPEATS` |
| `COOLDOWN_CMD` | – | shell command polled on the operator host during `COOLDOWN` until it exits 0 or `COOLDOWN` times out (requires `COOLDOWN > 0`). Not saved in the results (it may hold credentials): `params.env` / `env.json` only record `COOLDOWN_CMD_SET=1`; its output goes to `cooldown-cmd.log`, which `package.sh` never bundles | Gets `PROTO`, `TEST`, `PREV_PHASE`, `NEXT_PHASE`, `PODS`, `NAMESPACE`, `REL`, `STORAGE_CLASS`, `NFS_SERVER`, `S3_ENDPOINT`. Stops waiting early once the array reports idle/drained |
| `REST` | 600 (test 18, `run-suite.sh`; `PROFILE=quick`: 0) | seconds to pause between two tests: before every measured PUT / GET / DELETE of test 18 except the first, and between the tests of `run-suite.sh` (0 = off) | Lets the storage finish the background work of the previous test (metadata, garbage collection, deletes, dedup) before the next one is measured. `PLAN=1` shows the pauses and adds them to the time |
| `SKEW_MAX_PCT` | 125 | `PODS > 1`: warn when fastest/slowest daemon IOPS (`--svcminmax`) exceeds this % (125 = 1.25×) | Catches straggler nodes, uneven placement, or noisy neighbours. Must be ≥ 100 |
| `REPEATS` | 1 | the measured part runs N times (the dataset is prepared once) | Prints median / min / max and the spread (CoV) between the runs. 3 = enough to see whether one number can be trusted. Works for single tests and for every step of 12 / 17. The deployment stays between the runs (`KEEP=0` removes it once, after the last run); `PREPARE=always` prepares before the first run only |
| `STEADY_COV` | 10 | % variation of the per-interval rate inside a phase above which it is `unsteady` | Lower = stricter. Also the limit for the spread between `REPEATS` |
| `STEADY_DRIFT` | 10 | % change between the first and the last third of a phase above which it is `unsteady` | Catches a rate that keeps falling (write cache filling up, garbage collection starting) or rising (cache warming up) |
| `LIVE_INT` | ~30 samples per phase (1000–5000 ms) | interval of the live line and of the `<phase>.live` time series | Shorter = finer time series (more samples for the steady-state check) |
| `WRITE_MODE` | overwrite | write tests 01 03 09: `overwrite` = rewrite an existing dataset, `fresh` = write data that did not exist before | Two different costs: `fresh` measures allocation (xfs / nfs 03: new files; S3 01 03 09: new keys), `overwrite` rewrites (S3: replaces objects, old versions / GC). Raw block: overwrite only |
| `SWEEP_S3_DATASET` | same | S3 read sweeps over `THREADS`: `same` = every step reads the whole dataset; `subset` = written once for the highest step, smaller steps read a part of it | `same` is fair (the same working set at every step) but writes the dataset again when the thread count changes; `subset` is faster |

### Client resources and measurement
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `CPU` | – (`auto` with `PODS=auto`) | CPU request per daemon pod; `auto` = `CPU_SHARE` % of the free CPU of the weakest node, split between its daemons; `none` | More CPU = more requests per pod before it becomes `CLIENT-LIMITED` |
| `CPU_SHARE` | 80 | share used by `CPU=auto` | Higher = more CPU for the pods, less for the rest of the node |
| `CPU_LIMIT` | 0 | 1 = limit = request (Guaranteed, exclusive cores with the static CPU manager) | 1 avoids noisy neighbours; but CFS throttling then shows up as storage latency (the runner warns) |
| `MEMORY` | – | memory request = limit per daemon | Needed for S3 throughput: `THREADS × IODEPTH × BS` per pod |
| `CLIENT_CPU_MAX` | 80 | % of its CPU above which a daemon makes the result `CLIENT-LIMITED` | Lower threshold = stricter: fewer results accepted as storage results |
| `NET_GBPS` | – | NIC speed of a load generator node, Gbit/s (e.g. `25`) | Unset: the network traffic is shown, not judged. Set: a node above `NET_MAX_PCT` % of it (one direction) makes the result `NET-LIMITED`. Measured on the nodes (kubelet stats, `kubectl get --raw`, needs `get` on `nodes/proxy`): the busiest interface of every node, so NFS / iSCSI / NVMe-oF traffic of the node counts too. Without that permission, or in phases shorter than the kubelet refresh (~10–15 s): the daemon pods' own traffic (S3 only) |
| `NET_IFACE` | – | the node interface to measure, e.g. `bond0` or `ens2f0` | Only when the busiest interface is not the one to judge (e.g. a 100G storage NIC next to a busier 10G one) |
| `NET_MAX_PCT` | 80 | % of `NET_GBPS` above which a node counts as the limit | Lower = stricter. TCP rarely gets more than ~90 % of a link |

### Deployment and operation
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `PROFILE` | – | `quick`, `standard`, or `research` | Loads timing/quality defaults from `benchmarks/profiles/<name>.env` before global/protocol defaults; explicit args/env always win |
| `PLAN` | 0 | 1 = dry run (no cluster writes or `kubectl exec`) | Prints deployment, dataset, prepare decision, `eb_show` commands and estimated time, then exits 0 (`MATRIX_PLAN=1` is an alias) |
| `NAMESPACE` | elbencho-bench | namespace of everything | Separate namespaces = independent deployments |
| `RELEASE_PREFIX` | eb | helm release prefix (`eb-blk`, `eb-xfs-single`, ...) | Another prefix = another deployment with its own volumes/dataset (compare.sh uses `cmp-<label>`) |
| `KEEP` | 1 | keep the deployment after the test | 0 = remove it (and its volumes!) after the test: the next test prepares again |
| `IMAGE_REPO` / `IMAGE_TAG` | chart default | | e.g. a mirror in an air-gapped cluster |
| `HELM_ARGS` | – | extra helm args | e.g. `"--set tolerations[0].operator=Exists"` |

### NFS ([nfs/profile.env](nfs/profile.env))
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `NFS_SERVER`, `NFS_PATH` | – , `/` | the chart creates the NFS PV and mounts it | |
| `NFS_STORAGE_CLASS` | – | alternative: an existing RWX StorageClass | Mount options then come from the StorageClass, not from the keys below |
| `NFS_VERS` | 4.1 | `3`, `4.0`, `4.1`, `4.2` | v4.1+ limits requests in flight per node by session slots (Linux client default 64); v3 has no sessions |
| `NCONNECT` | 8 | TCP connections per mount (0 = off) | More connections = more parallel requests per node; vendors report ~3× for 4k reads from 1 to 8–16. Restarts the daemons |
| `RSIZE` / `WSIZE` | 1048576 | max bytes per NFS READ/WRITE | 65536 can help small random IO; 1M is best for throughput. Measure both |
| `NFS_EXTRA_OPTS` | hard | extra mount options | e.g. `hard,noatime,actimeo=0` |

### XFS ([xfs/profile.env](xfs/profile.env)) and raw block ([raw-block/profile.env](raw-block/profile.env))
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `STORAGE_CLASS` | – (required) | XFS: formats volumes as XFS (checked); block: `volumeMode: Block` | The system under test. A different class = new volumes |
| `ACCESS_MODE` | ReadWriteOnce | | `ReadWriteMany` lets tests 08/09 spread over nodes (if the storage supports it) |

### S3 ([s3/profile.env](s3/profile.env))
| Key | Default | What it is | What changing it does |
|---|---|---|---|
| `S3_ENDPOINT` | – (required) | comma separated endpoints | Several endpoints spread the threads over them (avoid one gateway as the limit) |
| `S3_SECRET_NAME` | – | Secret with `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` (recommended) | |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | – | alternative: the runner creates the Secret | Keys are never written to the results |
| `S3_REGION` | – | | |
| `BUCKET_PREFIX`, `BUCKETS` | elbencho, 4 | multi tests use `elbencho-1..4`, single `elbencho-single`, mixes `elbencho-mix` | More buckets spread the load if the system shards by bucket |
| `OBJ_SIZE`, `DATASET_SIZE` | see "Datasets (all protocols)" | | |
| `RANGE_BS` | `64k:1,1m:2,8m:1` | test 16: size of every ranged GET | |

### Advanced (the defaults fit almost always)
These work well as they are; change them only for the reason in the last column.
| Key | Default | What it is | When to change it |
|---|---|---|---|
| `LAT_PODS` | 1 | test 10: run on the first N daemons only (`all` = every daemon) | Keeps `PODS=auto` deployments untouched while measuring true single-stream QD1 latency (instead of N concurrent streams). Set `LAT_PODS=all` for the old behaviour |
| `LAT_THREADS` / `LAT_IODEPTH` | 1 / 1 | load of test 10 | Only to see latency at a little more load; above 1 it is no longer single-request latency |
| `MIN_GAIN` | 3 | % a step of test 17 must gain over the best so far | Higher = "saturated" sooner, fewer steps |
| `FIND_STOP` | 1 (test 17), 0 (12) | stop a ladder at over-target / client-limited / 2 flat steps | 0 in test 17 = run the whole ladder anyway |
| `FIND_REFINE` | 2 (test 17), 0 (12) | extra steps after a ladder missed the latency target: bisect between the last step within it and the first over it | Every step halves the uncertainty (2 = a quarter of the gap). 0 = the plain ladder |
| `SWEEP_PODS_PER_NODE` | – | with `SWEEP_PODS=auto` (required): the whole sweep / ladder once per value of daemons per node, e.g. `"4 2 1"` | Shows whether one load generator per node is enough (the result grows with more daemons per node = it was not). File / block: largest first, then the dataset is written once |
| `CURVE_PCTS` | `10 25 50 75 90` | test 19: the loads, in % of the unlimited maximum | More points around the knee, e.g. `"50 70 80 85 90 95"` |
| `CACHE_FACTOR` / `CACHE_CHECK` | 2 / warn | with `STORAGE_CACHE`: dataset must be ≥ factor × cache | `CACHE_CHECK=fail` stops before deploying, `off` silences it |
| `LAT` | 1 | latency + percentiles | 0 only for runs where latency does not matter (no target check then) |
| `CLIENT_CPU` | 1 | measure the daemons' CPU | 0 only if `kubectl exec` into the daemons is not allowed |
| `LIVE` | 1 | a progress line every 5 s | 0 = quieter logs |
| `AIO` / `AIO_MAX_THREADS` | auto / 1024 | async IO check and fallback (nfs, xfs, raw block) | `native` / `emulate` to force a mode; see "Async IO blocked" |
| `PREP_THREADS` | 8 | threads per daemon that write the dataset | Higher if the first prepare is slow and the storage can take more |
| `DETACH` / `POLL` / `RECONNECT_TIMEOUT` | 1 / 5 / 3600 | run detached in the controller pod; poll interval (s); give up after (s) offline | 0 = the run stops when kubectl loses the connection |
| `HEARTBEAT` | 30 | after this many seconds without new output a status line says which phase is still running and why it is quiet (connect, treefile upload to every daemon, waiting for the common start) | 0 = off |
| `START_DELAY` | auto | seconds until the common start of two runs at once (S3 05-07, test 14 with `CKPT_MODE=async`); auto = 2 × the setup time from a dry run + 10 s | Only if the dry run itself is a problem; see "How the 70/30 mixes work" |
| `MIX_MODE` | auto | S3 mixes 05-07: `tree` = one object list (exact size mix per request, ~100 B RAM per object in every daemon), `split` = one run per object size (for large datasets), `auto` = `tree` up to `MIX_TREE_MAX` (2,000,000) objects | See "How the 70/30 mixes work" |
| `WAIT_TIMEOUT` | 10m | how long to wait for the pods | Longer for slow image pulls or volume provisioning |
| `RESULTS_DIR` | benchmarks/results | where results are written | |
| `CONTINUE` | 0 (test 18: 1) | run-suite.sh and the S3 matrix (18): continue after a failed test / cell | 1 for unattended suites |
| `PVC_SIZE` (nfs) | 500Gi | nominal size of the NFS volume | Never: NFS does not enforce it |

## Latency targets

Every run compares its latency with the target of its protocol and prints `TARGET ... within the target` or
`OVER the target`; test 17 stops there and reports the best step within it. Reads and writes have separate targets.

| protocol | read avg / p99 | write avg / p99 | large-block tests (03, 04, 07) |
|---|---|---|---|
| raw block, XFS (NVMe/TCP class) | 2 / 5 ms | 2 / 10 ms | × 10 (`TPUT_LAT_FACTOR`) |
| NFS | 2 / 5 ms | 5 / 15 ms | × 10 |
| S3 | 30 / 90 ms | 30 / 90 ms | × 1 |

Where the numbers come from (published figures; vendor numbers are best cases at their own load):
- NVMe/TCP adds about 0.1 ms per 4k write over the network (Western Digital, TCP vs RoCE); 0.3–0.5 ms is typical
  end to end, < 0.2 ms on tuned paths (simplyblock). Local NVMe with XFS: p99 ≈ 0.6 ms for 4k random writes.
- Audited SPC-1 results of all-flash arrays: 0.26–0.96 ms average response time at 100% load. Vendor guidance for
  databases on all-flash: ≤ 1 ms average.
- All-flash NFS systems in SPECstorage 2020: 1.0–1.4 ms average response time at their peak load (mixed workloads
  with metadata).

The write targets are the "lenient" level: well above what a healthy array shows, so test 17 stops where the
system is clearly overloaded rather than at the first sign of queueing.

**Setting them:** `LAT_READ` and `LAT_WRITE`, each `avg/p99` in ms.

```bash
./benchmarks/raw-block/17-find-max.sh $B SWEEP_TEST=01 LAT_WRITE=1/5      # strict: avg <= 1 ms and p99 <= 5 ms
./benchmarks/nfs/17-find-max.sh       $N SWEEP_TEST=02 LAT_READ=-/3       # only p99 <= 3 ms, no average target
./benchmarks/xfs/05-mix70-32k-128k.sh $B LAT_READ=1/4 LAT_WRITE=3/12      # a mix checks both, each on its own IOs
./benchmarks/raw-block/04-read-throughput.sh $B TPUT_LAT_FACTOR=5         # 03/04/07: 5 x the targets instead of 10
./benchmarks/raw-block/02-read-iops.sh $B LAT_READ= LAT_WRITE=            # no target, no verdict
```

What the verdict means:
- `within the target`: both average and p99 of every direction the test does are at or below the target.
- `OVER the target`: one of them is above. In test 17 the step before is the result.
- `CLIENT-LIMITED`: the load generators ran out of CPU first; the number says nothing about the storage.
- A read test only checks `LAT_READ`, a write test only `LAT_WRITE`, a mix both.

## Datasets

You give the **total size** (`DATASET_SIZE`) and the size of one **file / object**; the runner computes the rest:

| protocol | from `DATASET_SIZE` and | it computes |
|---|---|---|
| nfs, xfs | `FILE_SIZE` (64g) | files per daemon = `DATASET_SIZE / PODS / FILE_SIZE` (at least 1; the file size is rounded so the total fits exactly). xfs: the volume size |
| raw block | – | the tested range of every device = `DATASET_SIZE / PODS`, and the volume size |
| S3, 01–04 08 09 16 | `OBJ_SIZE` (4k / 256m) | objects per thread = `DATASET_SIZE / (OBJ_SIZE × PODS × THREADS)` |
| S3, mixes 05–07 | `BS_MIX` | objects in total = `DATASET_SIZE / average size of the mix` |

Single-target tests (08, 09) put the whole `DATASET_SIZE` on the one shared target.

Examples (4 pods): `DATASET_SIZE=4t` on nfs = 16 files of 64 GiB per pod; on raw block = 1 TiB of every device;
on S3 with `OBJ_SIZE=4k THREADS=32` = 8.4 million objects per thread... so S3 IOPS tests default to 16g.

- **nfs, xfs, raw block** keep **one** dataset per deployment for all tests (default 4 TiB), so switching tests
  does not write it again. It is written by the first test that needs it, and again only when its size changes
  or a run needs more daemons than have data. Sweeps size it for their largest pod count.
- **S3** keeps one dataset per kind (IOPS objects, throughput objects, mixes, range objects), each under its own
  prefix. In a `SWEEP_THREADS` ladder (test 17) the read dataset is prepared once for the highest step; fewer
  threads read a part of it.
- **IOPS tests** print how long the random IO needed to go once through the dataset at the measured rate, and warn
  when that is below `IOPS_COVER_MIN` (20 min), with the `DATASET_SIZE` needed. Example: 500,000 IOPS of 4k for
  20 minutes = 2.3 TiB.
- **Validation before skipping `prepare`.** With `PREPARE=auto`, matching the StatefulSet annotation
  (`elbencho-bench/*`) is only the fast path. Before skipping `prepare`, the runner runs a cheap, bounded check:
  - **file (NFS / XFS):** `kubectl exec` `stat -c %s` of the first and last file (`/data/f1` and `/data/fN`) against
    the expected byte size (`prepare` uses `--trunctosize` so shrinking `DATASET_SIZE` resets file sizes cleanly).
    With `LAYOUT=multi` and more than 32 pods, 32 evenly spaced pods (always including `0` and `PODS-1`) are sampled.
  - **raw block:** records each active PVC's UID in `elbencho-bench/dataset-pvc-uids` on prepare, re-checks every
    active pod's PVC UID on reuse (scaling down in sweeps matches the subset), and verifies `blockdev --getsize64
    /dev/elbencho` ≥ `DEV_SIZE` when `blockdev` is present in the image (sampled up to 32 pods).
  - **S3:** runs a tiny `elbencho --stat` probe (via the controller, 30 s timeout) on the first and last object
    under the prefix (separate calls so multi-bucket layouts work; covers IOPS, throughput, range, latency, mix, and
    AI prefixes).
  On any mismatch, the runner logs a warning with the exact reason and re-prepares automatically:
  ```
  [bench] WARNING: dataset validation failed (eb-nfs-elbencho-0: /data/f1 is 33554432 bytes, expected 16777216) - preparing again
  [bench] WARNING: device validation failed (pod 0 PVC UID changed (0000... -> 5070...)) - preparing again
  [bench] WARNING: S3 dataset 'iops-multi' validation failed (missing or unreadable object 'ebval-2/iops/r3/d0/r3-f9') - preparing again
  ```

## Comparing storage systems

`compare.sh` runs the same list of tests on two or more systems, one after the other, with the same load
generators (default `PODS=auto`, `CPU=auto`), the same dataset size and the same latency targets:

```bash
./benchmarks/compare.sh raw-block TARGETS="arrayA=sc-array-a arrayB=sc-array-b"
```
The output looks like this (layout only, the numbers are made up):
```
COMPARISON (raw-block, STORAGE_CLASS): best result within the latency target per test (latencies in ms)
test     system             ops/s     MiB/s   rd_avg   rd_p99   wr_avg   wr_p99 pods/thr/qd    verdict        vs arrayA
max:01   arrayA            412000      1609        -        -     1.21     6.80 8/16/16        ok             -
max:01   arrayB            498000      1945        -        -     1.65     8.90 8/16/32        ok             +21%
...
```

| Key | Default | What it does |
|---|---|---|
| `TARGETS` | – (required) | `<label>=<value>` per system; the value goes into `COMPARE_VAR` |
| `COMPARE_VAR` | `STORAGE_CLASS` (raw-block, xfs), `NFS_SERVER` (nfs), `S3_ENDPOINT` (s3) | the setting that differs between the systems |
| `ARGS_<label>` | – | extra settings for one system only, e.g. `ARGS_b="NFS_PATH=/vol2"` |
| `ITEMS` | `max:01 max:02 max:03 max:04` | `max:NN` = test 17 on test NN (best within the target); `NN` = one fixed run of test NN |
| `ROUNDS` | 1 | interleaved rounds: `1` = A then B (existing behaviour); `N > 1` = A, B, A, B, ... with median, CoV, and significance note |

With **`ROUNDS > 1`**, `compare.sh` alternates systems on every round so slow drift or noisy-neighbour shifts hit
both systems equally instead of biasing whichever ran second. `PREPARE=always` is downgraded to `PREPARE=auto` after
round 1 so datasets are reused across rounds. For each test and system it reports the median and sample CoV (`cov%`)
of the deciding metric (`ops/s` for IOPS tests, `MiB/s` for 03/04), and marks a difference as **`not significant`**
whenever `|diff%| < sqrt(cov_A^2 + cov_B^2)`:

```
COMPARISON (s3, BUCKET_PREFIX, 2 interleaved rounds): median across rounds per test (latencies in ms)
test     system        runs  ops/s(med) MiB/s(med)   cov%   rd_avg   rd_p99   wr_avg   wr_p99 verdict        vs a
02       a              2/2         908          3   15.9     2.19     3.85        -        - ok             -
02       b              2/2         903          3    7.7     2.17     4.10        -        - ok             -0.6% (not significant, comb CoV 17.6%)
(ops/s decides for IOPS tests, MiB/s for 03/04; cov% = sample std dev / mean of the deciding metric across rounds;
 combined CoV = sqrt(cov_A^2 + cov_B^2); difference smaller than combined CoV is marked 'not significant')
```

- Every system gets its own deployment (`cmp-<label>-...`) and its own dataset on its own volumes. Before a
  system runs, the pods of the others are scaled to 0, so they do not take CPU or network from it.
- Each system writes its full dataset once (4 TiB by default), so plan time for two prepares.
- Volumes are kept, so a second comparison reuses the datasets. Remove a system with
  `./benchmarks/cleanup.sh raw-block RELEASE_PREFIX=cmp-<label>` (lower case).
- The table and the raw rows are saved as `results/compare-<time>.txt` / `.tsv`; every system's steps are in
  `results/sweep-<time>-<label>-<test>.txt`.

## Sweeps (test 12)

`12-scaling-sweep.sh` runs `SWEEP_TEST` once per step and prints a table: ops/s, MiB/s, read and write latency,
daemon CPU, and a verdict against the latency target. It always runs every step (`FIND_STOP=1` stops it like
test 17). Each `SWEEP_*` variable is one dimension; with several, every combination runs (pods × nconnect ×
dataset × threads × iodepth). All other variables (`THREADS`, `IODEPTH`, `BS`, `DATASET_SIZE` ...) stay fixed.

| Sweep | Variable | Protocols | Example | What it shows |
|---|---|---|---|---|
| load generators | `SWEEP_PODS` (default `1 2 4 8`) | all | `SWEEP_PODS="1 2 4 8"` | How the total grows with clients. Flat = the storage is the limit; growing = one client was |
| threads | `SWEEP_THREADS` | all | `SWEEP_PODS=4 SWEEP_THREADS="4 8 16 32 64"` | Concurrency per pod; on S3 the only per-pod knob |
| queue depth (the old test 13) | `SWEEP_IODEPTH` | nfs, xfs, raw block (S3 throughput 03/04) | `SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8 16 32 64 128"` | The queue-depth curve: IOPS vs. latency at a fixed pod count. With `THREADS=1` the pure device curve |
| nconnect | `SWEEP_NCONNECT` | nfs (with `NFS_SERVER`) | `SWEEP_PODS=4 SWEEP_NCONNECT="1 4 8 16"` | TCP connections per mount; restarts the daemons per step |
| dataset size | `SWEEP_DATASET_SIZE` | all | `SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g 6t"` | Where the storage cache ends: the drop shows its size. Every step prepares its dataset |
| combination | several | all | `SWEEP_PODS="4 8" SWEEP_IODEPTH="8 32 128"` | 6 runs: every pod count with every depth |

```bash
B="STORAGE_CLASS=array-a"
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS="1 2 4 8"
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=01 SWEEP_PODS=4 SWEEP_IODEPTH="1 2 4 8 16 32 64 128"
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 THREADS=1 SWEEP_IODEPTH="1 4 16 64 256"
./benchmarks/xfs/12-scaling-sweep.sh       $B SWEEP_TEST=04 SWEEP_PODS=4 SWEEP_THREADS="1 2 4 8" BS=4m
./benchmarks/nfs/12-scaling-sweep.sh       NFS_SERVER=10.0.0.10 NFS_PATH=/export SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_NCONNECT="1 4 8 16"
./benchmarks/s3/12-scaling-sweep.sh        $S SWEEP_TEST=01 SWEEP_PODS="2 4 8" SWEEP_THREADS="32 64 128"
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="100g 400g 1600g 6t" STORAGE_CACHE=1t
./benchmarks/raw-block/12-scaling-sweep.sh $B SWEEP_TEST=02 SWEEP_PODS="4 8" SWEEP_IODEPTH="8 32 128"
```

- `SWEEP_PODS` is required for a fixed pod count too (`SWEEP_PODS=4`), because its default is `1 2 4 8`.
  `SWEEP_PODS=auto` = a pod on every node.
- Put the largest pod count first (`"8 4 2 1"`): the dataset is then written once, the smaller steps use a part.
- The table is saved as `results/sweep-<time>.txt`; every step also has its own result folder.
- Test 17 is the same engine with a stop rule; see "Finding the maximum".

## Finding the maximum

elbencho is a closed loop: every thread sends a request and waits for the answer. So the number of requests in
flight and the latency set the ceiling, whatever the storage could do:

```
concurrency = PODS × THREADS × IODEPTH          (S3 IOPS tests 01/02/08/09: PODS × THREADS)
IOPS        = concurrency × 1000 / latency_ms
MiB/s       = IOPS × block_size_MiB
concurrency needed = target_IOPS × latency_ms / 1000
```

Measured with elbencho 3.3-3 against a server that answers immediately, on one virtual core (orders of magnitude;
https and other hardware differ):

| | requests in flight | per daemon core |
|---|---|---|
| S3, 4k objects | PODS × THREADS. `--iodepth` changes nothing for whole-object PUT/GET: 4 threads at iodepth 8 put exactly 4 requests on the wire | ~5,000 PUT/s, ~4,500 GET/s |
| S3, multipart / ranged | PODS × THREADS × IODEPTH | ~600 MiB/s PUT, ~2,000 MiB/s GET |
| files / block, 4k `--direct` | PODS × THREADS × IODEPTH | ~175,000–260,000 IOPS (libaio) |
| NFS | as files, but at most the NFSv4.1 session slots per node (Linux client default 64, `nfs.max_session_slots`). Pods on one node usually share the connections and the session, so more nodes help, more pods per node hardly do | |

**A saturated load generator looks exactly like slow storage:** the result stops growing and the measured latency
rises. In the measurement above the server answered in 0.2 ms, and 16 threads on one core reported 3–4 ms. So every
measured phase reads the CPU time of the daemon containers from their cgroup counters. The summary has a `CPU%`
column (busiest daemon, in % of its CPU request, or of the node's cores without a request), and a run above
`CLIENT_CPU_MAX` is marked `CLIENT-LIMITED`: add `PODS` or `CPU`, not threads.

`17-find-max.sh` automates the search:

```bash
./benchmarks/s3/17-find-max.sh S3_ENDPOINT=... S3_SECRET_NAME=s3-creds SWEEP_TEST=01   # write IOPS
./benchmarks/s3/17-find-max.sh S3_ENDPOINT=... S3_SECRET_NAME=s3-creds SWEEP_TEST=02   # read IOPS
./benchmarks/s3/17-find-max.sh S3_ENDPOINT=... S3_SECRET_NAME=s3-creds SWEEP_TEST=03   # write throughput
./benchmarks/s3/17-find-max.sh S3_ENDPOINT=... S3_SECRET_NAME=s3-creds SWEEP_TEST=04   # read throughput
./benchmarks/nfs/17-find-max.sh NFS_SERVER=... NFS_PATH=/export SWEEP_TEST=02
./benchmarks/raw-block/17-find-max.sh STORAGE_CLASS=array-a SWEEP_TEST=01
```

- It deploys a daemon on every node (`PODS=auto`, `CPU=auto`) and runs `SWEEP_TEST` with a growing load:
  `SWEEP_THREADS` for S3 (default `8 16 32 64 128 256`, throughput `2 … 64`), `SWEEP_IODEPTH` for the others.
- It stops at the first step that misses the latency target of the protocol (`over target`, see "Latency targets"), that is `CLIENT-LIMITED`, or after two
  steps that gain less than `MIN_GAIN` % (3) over the best so far (saturated). `FIND_STOP=0` runs the whole ladder.
- It prints every step and `BEST within target`: the best step that met the target, with its `PODS` and `THREADS`.
  The table is saved as `results/sweep-<time>.txt`. Test 12 prints the same verdict column.

- With the AIO emulation (async IO blocked, see below) `THREADS × IODEPTH` is capped at `AIO_MAX_THREADS` per pod.
  A step whose total load equals the step before is marked `same load (thread cap)` and the ladder stops: it is not
  a new data point, and it is no sign of saturation either. Add `PODS`.
- `REPEATS=3` makes every step the median of three runs; the table then has the spread (`cov%`) and the steady-state
  check (`steady`) of every step.
- **Refinement:** the ladder doubles the load, so the real limit lies somewhere between the last step within the
  target and the first step over it - up to a factor of 2. After that step, test 17 runs `FIND_REFINE` (2) more
  steps that bisect the interval (IODEPTH 16 ok, 32 over -> 24 -> 20 or 28). They appear in the table like the
  other steps, `BEST` considers them, and the `stopped:` line says
  `refined between 16 and 32: the highest load within the target is IODEPTH=24`.
- **Network:** with `NET_GBPS` set, a step where a load generator node moved `NET_MAX_PCT` % (80) of its NIC is
  `NET-LIMITED` and stops the ladder like `CLIENT-LIMITED`. The `netGb` column shows the busiest node's Gbit/s in
  any case.
- **Pods per node:** `SWEEP_PODS=auto SWEEP_PODS_PER_NODE="1 2 4"` runs the whole ladder with 1, 2 and 4 daemons
  on every node. When the best result grows with more daemons per node, one daemon per node was a limit (CPU, a
  single TCP session, NFS session slots). It needs `SWEEP_PODS=auto`. On file / block give the largest value first
  (`"4 2 1"`): the dataset is then written once and the smaller steps use a part of it. The `stopped:` lines are per
  value.

S3 datasets are per thread: a run reads only the objects of its own threads. In a read ladder over `THREADS`,
`SWEEP_S3_DATASET=same` (default) keeps the working set the same at every step: the objects per thread follow
the thread count, and a step with another count writes the dataset again. `SWEEP_S3_DATASET=subset` writes it
once for the highest step; the smaller steps then read only `THREADS / highest` of it - faster, but a smaller,
cache-friendlier working set (the `dataset` column shows it).

Give `S3_ENDPOINT` all VIPs / nodes of the storage, comma separated: elbencho spreads the threads over them.

`CPU` is the request of the whole pod. S3 and NFS pods run two elbencho containers; the second one gets a share
only in the tests that use it (S3 mixes, async checkpoints).

## Latency vs. load (test 19)

elbencho is a closed loop: a thread sends its next request when the last one is answered. At full load that gives
the maximum, but the latency it reports is the latency **at** the maximum, with every request queued behind the
others. Production runs far below the maximum.

`19-latency-curve.sh` measures the latency at fixed shares of the maximum:

1. `SWEEP_TEST` (default 02) runs unlimited: that is 100 %, its rate the reference (ops/s × block size when the
   block size is one number, so small S3 objects are exact; MiB/s otherwise).
2. The same test runs again for every `CURVE_PCTS` value (default `10 25 50 75 90`), with every thread limited to
   its share of that rate (elbencho `--limitread` / `--limitwrite`, bytes/s per thread). The threads now pause
   between requests, and the requests no longer queue behind each other.
3. One table, `results/curve-<time>.txt` (and `.tsv`): target and reached MiB/s, ops/s, avg / p50 / p99 / p99.9,
   and the steady-state check of every point.

File and block run at `THREADS=32 IODEPTH=1` unless you set them: the concurrency comes from threads, because the
rate limiter paces a thread, and with a deeper queue it sends bursts that elbencho partly drops from the latency
statistics (the run warns when `IODEPTH` > 1). S3 keeps the defaults of `SWEEP_TEST`.

```bash
./benchmarks/raw-block/19-latency-curve.sh $B SWEEP_TEST=02 PODS=4                       # 4k random read, 4 x 32 threads
./benchmarks/raw-block/19-latency-curve.sh $B SWEEP_TEST=01 PODS=4 THREADS=64            # 4k random write, more load
./benchmarks/xfs/19-latency-curve.sh       $B SWEEP_TEST=05 CURVE_PCTS="25 50 75 90 95" # 70/30 mix (limit = read + write)
./benchmarks/nfs/19-latency-curve.sh       $N SWEEP_TEST=04 THREADS=16                   # sequential read
./benchmarks/s3/19-latency-curve.sh        $S SWEEP_TEST=02 THREADS=32                   # GET 4k
```

Reading it:
- **The knee** - the load where p99 starts to climb - is the load to plan with, not 100 %. A system whose p99 is
  flat up to 90 % has headroom; one whose p99 doubles at 50 % has not.
- **What it is, and what it is not:** the latency of the storage at a steady, sub-saturation load (service time
  vs. utilisation). Every thread is still a closed loop with one request in flight: during a stall of the storage it
  waits and sends nothing, so the requests that would have arrived meanwhile are not measured (*coordinated
  omission* is smaller at low load, not gone), and evenly paced requests queue less than real, bursty traffic. Read
  each point as a lower bound of the latency at that load.
- **The reference must be the storage:** when the 100 % run was `CLIENT-LIMITED`, `NET-LIMITED` or `unsteady`, the
  run warns and writes it under the table - every point is then a share of the wrong maximum. Add `PODS` / `CPU`
  (or `PODS=auto`), or a longer `DURATION`, and run again.
- `NOTE: at 25% only 16.0 of 38.6 MiB/s were reached`: the limit is per thread, so a thread that is slower than its
  share cannot catch up with the others. The point is then measured at a lower load than its label says. Usually
  the storage was unsteady (look at `steady`) - repeat with a longer `DURATION`.
- The pods, threads and iodepth are the same at every point; only the rate changes. Every point has its own
  warmup (at its own rate) and its own result folder. The deployment stays between the points (`KEEP=0` removes it
  once at the end, `PREPARE=always` prepares before the first point only).
- S3 mixes (05–07) are two coordinated runs and cannot be limited together; use 01 / 02 / 03 / 04 / 08 / 09 / 16.
  File and block mixes work: the write limit is the limit for read + write.
- `REPEATS` does not apply (every point runs once); `compare.sh` with `ITEMS=19` is not supported - run test 19 on
  each system with `SWEEP_TAG=<name>` and compare the two tables.

## Dataset vs. storage cache

If the dataset fits into the storage system's cache, you measure the cache, not the disks. Every run prints the
dataset size of its measured phase. With `STORAGE_CACHE` set, it compares the dataset with the cache: it warns, or
with `CACHE_CHECK=fail` stops before deploying, when the dataset is smaller than `CACHE_FACTOR` × cache.
Without `STORAGE_CACHE`, the read tests (02 04 05–08 14 16) print a warning that their result may come from the
cache; the S3 IOPS and mix datasets in particular are small by default (16g). `CACHE_CHECK=off` silences it.

To find the cache size:
- **Vendor arrays:** controller memory of all controllers, plus the SSD cache tier.
- **Linux NFS server:** its RAM (`free -g`).
- **Ceph:** `osd_memory_target` × number of OSDs.
- **MinIO:** the RAM of its nodes.
- **Cloud disks:** no relevant cache.

Or measure it, by sweeping the dataset size. The point where IOPS drop is where the cache ends:

```bash
./benchmarks/nfs/12-scaling-sweep.sh NFS_SERVER=... SWEEP_TEST=02 SWEEP_PODS=4 SWEEP_DATASET_SIZE="128g 512g 2t 8t"
```

## Data reduction (`BLOCKVARPCT`)

`BLOCKVARPCT` is applied to every write phase, prepare included. Measured on the written files:

| `BLOCKVARPCT` | compression | dedup | looks like |
|---|---|---|---|
| unset (= 100) | 1:1 | none | encrypted / already compressed data: no help from data reduction (worst case) |
| 50 | ~2:1 | none | typical databases, logs, documents |
| 0 | 1:1 | very high (one block per thread, repeated) | clones, VM images, backups |

Arrays with inline compression/dedup report very different numbers for the three settings, and the gap shows how
much the array's data reduction contributes.

The value is part of the dataset: changing `BLOCKVARPCT` writes the dataset again (the next read test does not
read data that was written with another setting).

## Metadata (test 11)

Test 11 creates, reads the attributes of (stat / HEAD), lists (S3) and deletes many empty files or objects, and
reports operations per second and their latency. It measures the metadata path of the storage, not its data path.

| Key | Default | Meaning |
|---|---|---|
| `META_FILES` | nfs, xfs: 10000; S3: 2000 | files / objects **per thread** (the same meaning on every protocol) |
| `META_DIRS` | one directory per 1000 files | nfs, xfs only: directories per thread the files are spread over (files per directory are rounded up, e.g. 2500 files = 3 x 834) |
| `THREADS` | 16 | threads per daemon; total files = `PODS × THREADS × META_FILES` |
| `META_NOCACHE` | 1 | nfs (`NFS_SERVER` mode): mount with `actimeo=0,lookupcache=none` for test 11 only |

**The client cache.** The NFS client keeps file attributes and name lookups in the pod's RAM. A stat right after
the create of the same file is then answered without asking the server (measured on this suite: 1.7 million
"stats"/s from the cache vs. ~2,000/s from the server). With `META_NOCACHE=1` test 11 mounts without these caches,
so every stat and lookup is a server round trip; the daemons restart for test 11 and again for the next test (the
mount options are part of the pod). With `NFS_STORAGE_CLASS` the options come from the StorageClass: add
`actimeo=0,lookupcache=none` to its `mountOptions` for test 11. Local filesystems (xfs) always answer a stat from
the kernel's inode cache - their test 11 measures the create and delete path, the stat numbers are RAM.

The latency of every metadata operation (per file / directory / object) is in `summary.txt` and `summary.csv`
(`lat_avg_us`, `p50_us`, `p99_us`, `p999_us`).

Without `META_DIRS` the runner spreads the files itself, so you only say how many files you want:
```bash
./benchmarks/nfs/11-metadata.sh $N PODS=4 META_FILES=10000
#   -> 10 directories x 1000 files per thread; 4 pods x 16 threads x 10000 = 640,000 files in 640 directories
```
With `META_DIRS` you choose the directory layout, which changes what is measured:
```bash
./benchmarks/nfs/11-metadata.sh $N PODS=4 META_FILES=10000 META_DIRS=1
#   -> 1 directory with 10000 files per thread: large directories. Shows how the storage handles many entries
#      in one directory (directory locks, lookups in big directories): mail spools, image stores
./benchmarks/nfs/11-metadata.sh $N PODS=4 META_FILES=10000 META_DIRS=1000
#   -> 1000 directories with 10 files each: many small directories. More directory creates and deletes:
#      source trees, build outputs, home directories
```
On S3 there are no directories: `META_FILES` objects per thread under one prefix, and `META_DIRS` is ignored.

## AI workloads (tests 14, 15)

Both tests use **one shared dataset** for all pods, like a real training cluster or inference fleet: the NFS
export (no per-pod sub dirs), or the bucket `<BUCKET_PREFIX>-ai`.

### 14 – Training (MLPerf Storage / DLIO style)
1. **Dataset:** `TRAIN_SAMPLES` files, one sample per file, written once.
2. **Every epoch:** all pods read the **whole dataset in a new random order** (`--treerand`). The samples are
   split between the pods (data parallel), with `TRAIN_THREADS` data-loader workers per pod.
3. **Checkpoint** every `CKPT_EVERY` epochs: every pod writes its shard (`CKPT_SIZE` per pod, `CKPT_THREADS`
   files) at the same time.
   - `CKPT_MODE=sync`: training waits for the checkpoint.
   - `CKPT_MODE=async`: the next epoch's reads run during the checkpoint write. This shows how much a background
     checkpoint slows the data loading.
4. **Restore:** all pods read the last checkpoint back (resume after a failure).
5. **Optional accelerator emulation:** `TRAIN_REQUIRED_MIBS` = MiB/s that one pod's GPUs consume. The readers are
   rate-limited to that, and the result shows the **keep-up %**. Below ~100% means the storage is the bottleneck.
   This is the same idea as MLPerf's accelerator-utilization threshold.

| Key | Default | Meaning |
|---|---|---|
| `TRAIN_PRESET` | resnet50 | `resnet50` (115k samples), `cosmoflow` (2.8m), `unet3d` (147m): average MLPerf sample sizes. `custom` |
| `TRAIN_SAMPLES` | per preset (100000 / 4000 / 80) | number of samples. **Make the dataset larger than the RAM/cache of the storage** |
| `TRAIN_SAMPLE_SIZE` / `TRAIN_SIZE_MIX` | preset | fixed size, or a weighted mix like `64k:1,128k:2,256k:1` |
| `EPOCHS` | 3 | |
| `TRAIN_THREADS` | 8 | readers (data-loader workers) per pod |
| `TRAIN_BS` | 1m (S3: 16m) | read request size |
| `TRAIN_DIRECT` | 1 | O_DIRECT for NFS (no client cache) |
| `TRAIN_REQUIRED_MIBS` | – | accelerator demand per pod → keep-up % |
| `CKPT_SIZE`, `CKPT_THREADS`, `CKPT_BS` | 8g, 8, 4m (S3: 16m) | checkpoint shard per pod |
| `CKPT_EVERY`, `CKPT_MODE`, `RESTORE` | 1, sync, 1 | |
| `CKPT_CLEANUP` | 1 | the checkpoints (`ckpt/` in the bucket, `/data/ai-ckpt` on NFS) are removed at the end, not measured; 0 = keep them |

### 15 – Inference
`INF_PHASES` (default `load lookup kvcache`) selects the phases:
- **load (cold start):** every replica reads the **full model** (`MODEL_SIZE` in `MODEL_SHARDS` shards) at the same
  time with `LOAD_THREADS` parallel readers, like model streamers do. Reports the **load time of the slowest
  replica** and MiB/s per replica. The model is written once by a single pod.
- **lookup:** small random reads at queue depth 1 in a shared index (RAG / embeddings / feature store).
  - Files: block sizes from `LOOKUP_BS_MIX` (default `4k:1,16k:1,64k:1`) in `INDEX_SIZE`.
  - S3: GETs of `LOOKUP_OBJ_SIZE` objects.
  - Reports latency percentiles.
- **kvcache:** KV-cache offload, 50/50 read/write of `KV_BS` (default 2m) chunks.

| Key | Default |
|---|---|
| `MODEL_SIZE`, `MODEL_SHARDS`, `LOAD_THREADS`, `LOAD_BS`, `LOAD_DIRECT` | 16g, 4, 16, 4m (S3: 16m), 1 |
| `INDEX_SIZE`, `LOOKUP_BS_MIX`, `LOOKUP_THREADS` | 8g, `4k:1,16k:1,64k:1`, 8 |
| `LOOKUP_OBJ_SIZE`, `LOOKUP_OBJECTS` (S3) | 64k, 2000 per thread |
| `KV_SIZE`, `KV_BS`, `KV_THREADS`, `KV_IODEPTH` | 16g, 2m, 8, 4 |
| `KV_OBJECTS` (S3) | 200 per thread |

The NFS daemons run two elbencho services per pod (ports 1611/1612), so that async checkpoints and S3 mixes can
run two coordinated benchmarks at once.

## Results

### The final report (end of every run)

Every run ends with one table: the measured numbers of every phase, every quality check with a status, and a
single verdict. It is also saved as `report.txt` in the run directory (plain text; on a terminal the status words
are coloured, `NO_COLOR=1` turns that off). Steps of sweeps and latency curves (12 / 17 / 19) write it to the file
only - those tests print their own table at the end.

```
========================================================================================================
  RESULT  raw-block / 02-read-iops    run 20261217-121324
  setup   2 pod(s) x 16 thread(s) x iodepth 16, block 4k, multi layout, dataset 4.0 GiB, 15 s measured after 3 s warmup
--------------------------------------------------------------------------------------------------------
  PHASE             OP              OPS/s     MiB/s    AVG ms    P50 ms    P99 ms  P99.9 ms  STEADY     SKEW
--------------------------------------------------------------------------------------------------------
  read-iops         read           18,980        74     24.50     15.36    139.26    241.66  NO         4.0x
--------------------------------------------------------------------------------------------------------
  CHECKS
  [FAIL] latency target  read-iops: read avg 24.50 / p99 139.26 ms  (target: read avg <= 2, p99 <= 5; write avg <= 2, p99 <= 10 (ms))
  [WARN] steady state    read-iops CoV 16.1%, drift -9.4%  (limits: CoV 10%, drift 10%)
  [WARN] daemon skew     fastest pod 4.0x the slowest (read-iops: 15415 vs 3847 IOPS)  (limit 1.25x)
  [ OK ] client CPU      busiest pod 4% of its CPU  (limit 80%)
  [ -- ] client network  busiest node 0.00 Gbit/s (set NET_GBPS=<NIC Gbit/s> to check the limit)
  [WARN] dataset reuse   the same data is hit again after 0.9 min. For 20 min at this rate: DATASET_SIZE=87g
  [WARN] storage cache   unknown - set STORAGE_CACHE=<size> to know if the reads came from cache (dataset 4.0 GiB)
--------------------------------------------------------------------------------------------------------
  VERDICT  OVER THE LATENCY TARGET
           caution: steady state, daemon skew, dataset reuse, storage cache - see CHECKS
  files    results/raw-block/02-read-iops/20261217-121324  (report.txt summary.txt env.json commands.sh)
========================================================================================================
```

How to read it:
- **Phase table** - per measured phase: operations/s, MiB/s and the latency distribution in ms (avg, p50, p99,
  p99.9). A 70/30 mix shows its write half, read half and total. `STEADY NO` = the rate moved during the phase,
  `SKEW` = fastest / slowest daemon.
- **CHECKS** - `[ OK ]` passed, `[WARN]` the number is real but needs care, `[FAIL]` the result is not what it
  claims to be, `[ -- ]` not checked (with what to set to check it):

  | check | FAIL / WARN when | fix |
  |---|---|---|
  | latency target | a phase is over `LAT_READ` / `LAT_WRITE` (FAIL) | lower the load (test 17 finds the most within target) |
  | steady state | CoV > `STEADY_COV` or drift > `STEADY_DRIFT` (WARN) | longer `WARMUP` / `DURATION`, `PRECOND` |
  | daemon skew | fastest / slowest daemon > `SKEW_MAX_PCT` (WARN) | slow node / NIC, uneven placement, noisy neighbours |
  | client CPU | busiest daemon ≥ `CLIENT_CPU_MAX` % of its CPU (FAIL: CLIENT-LIMITED) | more `PODS` or `CPU` |
  | client network | busiest node ≥ `NET_MAX_PCT` % of `NET_GBPS` (FAIL: NET-LIMITED) | spread over more nodes |
  | dataset reuse | IOPS tests go through the dataset faster than `IOPS_COVER_MIN` min (WARN) | the `DATASET_SIZE` it prints |
  | storage cache | dataset < `CACHE_FACTOR` x `STORAGE_CACHE`, or the cache size unknown (WARN) | larger dataset / set `STORAGE_CACHE` |
  | mix ratio (05-07) | the real share of read requests is more than 5 points off `READ_PCT` (WARN; S3 only - file / block mix every thread exactly) | the `READ_PCT` the S3 NOTE suggests |
- **VERDICT** - `CLIENT-LIMITED` / `NET-LIMITED` (not a storage result), else `OVER THE LATENCY TARGET` /
  `WITHIN THE LATENCY TARGET` / `MEASURED (no latency target set)`; `caution` lists the checks that warned.

### Files

Each run writes `results/<protocol>/<NN-test>/<timestamp>/`:
- `report.txt`: the final report above (phase table, checks, verdict)
- `summary.txt`: the table printed at the end (IOPS, read IOPS, MiB/s, avg latency, percentiles, the `TARGET`
  verdict and, for IOPS tests, how long the IO needs to go through the dataset)
- `*.csv` / `*.txt`: elbencho result files for each phase (`prepare`, measured phases)
- `console.log`: full output
- `params.env` + `values.yaml`: exactly what was run, so you can repeat it
- `env.json`: machine-readable provenance written with `printf`/`awk` (no `jq`/`python`): UTC timestamp, git SHA
  (or `"unknown"`), protocol/test, all `params.env` keys, `kubectl` client/server version, `elbencho --version`,
  container image, StorageClass, PVCs + PV reclaim policy/capacity, daemon node info (name, kernel, OS image, CPU
  and memory capacity), `/proc/mounts` for `/data` on file protocols (sampled up to 16 pods, with parsed `vers`,
  `nconnect`, `rsize`, `wsize`, `proto`, `addr`), and per-node clock skew (`pod date +%s` minus local midpoint)
- `commands.sh`: executable log of every `elbencho` command shown (`eb_show` output), ready to paste into the
  controller pod; S3 credentials stay as `$ELBENCHO_S3` and any `--s3secret` flag or literal
  `S3_SECRET_KEY`/`AWS_SECRET_ACCESS_KEY`/`PROM_TOKEN` is masked as `<REDACTED>`
- `precond.txt`: written by `PRECOND=seq2x` and `PRECOND=steady` with every pass/round and the SNIA verdict

- `<phase>.live`: time series of every measured phase, one row per `LIVE_INT` ms (rate, latency, CPU of all
  daemons together). This is where you see a write cache filling up or garbage collection starting
- `<phase>.cpu`: CPU used by the daemons during the phase, and the network of the busiest node and of all nodes (Gbit/s)

With `REPEATS=N` there is also `results/rep-<date>-<protocol>-<test>.txt`: median, min, max and CoV over the runs.

All runs are also appended to **`results/summary.csv`**, one row per phase, for comparing runs in Excel or Sheets.
It includes `nconnect`, iodepth, the elapsed time of the slowest pod, the CPU use of the busiest daemon
(`client_cpu_pct`), and:

| column | meaning |
|---|---|
| `lat_avg_us`, `p50_us`, `p99_us`, `p999_us` (+ `read_*` for the read half of a mix) | latency per IO (S3: per request). Operations without IO (metadata: mkdir, stat, delete) get their latency per file / dir / object |
| `steady_cov_pct`, `steady_drift_pct`, `steady` | the steady-state check of the phase (see "Measurement quality") |
| `repeat_id` | the runs of one `REPEATS` series share it |
| `warmup_s`, `write_mode` | how the phase was run (`warmup_s` = 0 when the phase had no warmup) |
| `net_gbps_node`, `net_pct` | the busiest load generator node in Gbit/s, and in % of `NET_GBPS` (empty without it) |
| `cooldown_s` | actual seconds waited in `COOLDOWN` immediately before this phase (`0` when no cooldown ran) |
| `svc_iops_min`, `svc_iops_max`, `svc_skew_pct` | slowest and fastest daemon IOPS from `--svcminmax` (`PODS > 1` IO phases), and `100 × max / min` (empty when absent, e.g. 1 daemon or metadata, or when `min = 0`) |

The percentiles are elbencho's histogram buckets (`99%<=5120` = at most 5120 µs), so they are upper bounds with
a few % resolution, not exact values.

Numbers are elbencho's **"first done"** values: the rate while all workers were still running (no tail effect).
This is the right value for aggregate IOPS and throughput.

## Methodology notes

These come from elbencho's own examples, VAST Data's elbencho guides and the NFS tuning guides of Azure NetApp
Files and Google Cloud:

- **Bypass the client cache.** All file and block tests use `--direct`. Server-side caches still count, so the
  dataset is several TB by default (see "Datasets"); check it against the storage cache with `STORAGE_CACHE`.
- **IOPS need concurrency:** threads × iodepth per pod × pods (S3 IOPS: threads × pods). Raise it until IOPS stop
  growing while latency keeps rising. That is the saturation point. Test 17 automates the search.
- **Throughput:** large sequential blocks (1m–4m) with fewer threads. For S3, use large objects with 16m+ parts.
- **Reads come from a prepared dataset.** Reads from never-written (thin) blocks are unrealistically fast, so raw
  devices are preconditioned with one full sequential write.
- **Steady state:** for SSD/flash write tests, use long runs (`DURATION=1800`) to get past write caches and garbage
  collection. The runner checks every phase (see "Measurement quality").
- **NFS:** `nconnect` has a big effect on IOPS (vendors report ~3× for 4k random reads). Compare with
  `./nfs/12-scaling-sweep.sh SWEEP_TEST=02 SWEEP_NCONNECT="1 4 8 16" SWEEP_PODS="4"`.
  Opinions differ on `rsize`/`wsize` (1M vs 64k), so measure both.
- **Spread the daemons over nodes** (`SPREAD=required`) so that the network and CPU of a single node don't
  become the limit.

## Measurement quality

One run of a storage benchmark gives one number. Three things decide whether that number means anything:

**1. Warmup (`WARMUP`, default 30 s).** An idle storage system is not in the state it is in under load: its write
cache is empty (the first seconds of writes land in RAM/NVRAM at full speed), its read cache is cold, its CPUs
sleep, and an S3 client still opens connections. Before every timed measured phase the runner runs the **same
command** for `WARMUP` seconds and throws the result away; the measured phase follows right after it. Phases that
run once instead of in a loop (`WRITE_MODE=fresh`, metadata, the S3 matrix DELETE) have no warmup.

**2. Steady state (every phase).** Every measured phase writes a time series (`<phase>.live`, one row per
`LIVE_INT`). After the run the runner computes, over the full intervals:

| value | how | unsteady when |
|---|---|---|
| CoV | standard deviation / mean of the per-interval IOPS | > `STEADY_COV` (10 %) |
| drift | (mean of the last third − mean of the first third) / mean | more than ± `STEADY_DRIFT` (10 %) |

An `UNSTEADY` line after the results means: the number is the average of a rate that kept moving. Typical causes
and what to do:
- **negative drift on writes**: a write cache filled up, or garbage collection started. Longer `WARMUP` / `DURATION`
  (flash: `WARMUP=300 DURATION=1800`), until the drift is gone: that is the sustained rate.
- **positive drift on reads**: a cache is warming up. A larger `DATASET_SIZE`, or a longer `WARMUP`.
- **high CoV, no drift**: the rate jumps (noisy neighbours, network, a throttle). Look at `<phase>.live`.

This follows the SNIA Solid State Storage PTS idea (steady state = the rate varies within a narrow band and has no
trend), checked on one phase instead of a series of rounds.

**3. Repeats (`REPEATS=N`).** Two runs of the same test rarely give the same number. `REPEATS=3` runs the
measured part three times (the dataset is written once) and reports the **median** and the CoV between the runs.
A CoV above `STEADY_COV` is printed as a warning: a difference between two systems smaller than that spread is not
a difference. With `REPEATS` in test 12 / 17, every step is the median of its runs, so a ladder does not stop (or
go on) because of one noisy run.

Rules of thumb: a quick look `WARMUP=0 DURATION=60`; a normal result the defaults (30 s + 5 min); a result to
publish or to decide on `REPEATS=3`, `DURATION` ≥ 600, and no `UNSTEADY` line.

**4. Preconditioning (`PRECOND`, SNIA SSS PTS — raw-block and XFS).** A brand-new or freshly sequentially-filled
SSD or all-flash array is in a *fresh-out-of-box* state: free erase blocks and SLC write caches are empty, so
random writes run several times faster than they can sustain once garbage collection begins.

| `PRECOND` | What it does |
|---|---|
| `none` | Skip preconditioning (on XFS, existing dataset files are required) |
| `fill` *(default)* | One sequential 1 MiB write (`prepare`) across the dataset |
| `seq2x` | Two full sequential 128 KiB passes across the dataset range (`DEV_SIZE` on raw-block — match `DATASET_SIZE` to total `PVC_SIZE` to cover the entire device) |
| `steady` | Initial sequential fill (only if the dataset is not yet valid), then up to `PRECOND_MAX_ROUNDS` (25) random-write rounds of `PRECOND_ROUND_S` (60 s) at `PRECOND_BS` (4k) until SNIA SSS PTS steady state over the last 5 rounds |

**SNIA SSS PTS steady-state criteria** (computed in `awk` over the last 5 rounds' IOPS):
1. **Max data excursion:** the highest minus the lowest round of the 5-round window is **≤ 20 %** of the 5-round
   mean (`range% <= 20`). Note: max − min, not the distance of each round from the mean (that would allow 40 %).
2. The least-squares linear-regression excursion across the 5-round window is **≤ 10 %** of the mean
   (`|slope × 4| / mean × 100 <= 10`).

Every round and the verdict are written to `$RUN_DIR/precond.txt` (temporary per-round CSVs are removed so
`summary.csv` stays clean), and the state is stored in `elbencho-bench/dataset-precond` (`fill`, `seq2x`,
`steady,bs=<bs>`, or `steady-unreached,bs=<bs>`). A later default `PRECOND=fill` run keeps an existing
`seq2x` or `steady` dataset intact instead of re-filling it. If steady state is not reached, the runner warns and
continues:

```
PRECOND: steady (raw-block 01-write-iops, 32m device per daemon, bs=4k, round_s=1, max_rounds=6, threads=1, iodepth=1)
criteria: SNIA SSS PTS over last 5 rounds: range% (max - min) <= 20% of mean, slope% (|regression span across 5 rounds| / mean) <= 10%
round   elapsed_s       IOPS      MiB/s        mean5    range%    slope% status
1             2.0      34618      135.0            -         -         - need5
2             2.0      23673       92.0            -         -         - need5
3             2.0      35163      137.0            -         -         - need5
4             2.0      26042      101.0            -         -         - need5
5             2.0      32077      125.0      30314.6      37.9       3.6 no
6             2.0      18223       71.0      27035.6      62.7      20.7 no
verdict: steady state NOT reached after 6 round(s) (last mean5=27035.6, range=62.7%, slope=20.7%)
```

**5. Cooldown (`COOLDOWN`, `COOLDOWN_CMD`).** Storage arrays absorb writes in volatile/battery-backed caches
(DRAM, NVRAM) or fast SCM/SLC tiers and destage them asynchronously to backing flash or disk. Reading immediately
after `prepare` or a write phase can therefore be served straight from the fast tier (inflating read throughput
and hiding latency) or contend with background destaging. Setting `COOLDOWN=<seconds>` pauses between any write
phase (or `prepare`/`precond`) and the following read or mixed phase — inside a single run (e.g. `prepare` →
`read-iops`, S3 `lat-put` → `lat-get`, `ckpt` → `restore`), between `REPEATS`, and across consecutive tests in
`run-suite.sh`. Add `COOLDOWN_CMD` to poll a readiness check on the operator host (exits `0` when drained) instead
of sleeping the full timeout:

```
[bench] cooldown: polling COOLDOWN_CMD after 'prepare' before 'read-iops' (timeout 60s)
[bench] cooldown: COOLDOWN_CMD exited 0 after 12s (before 'read-iops')
COOLDOWN  after prepare before read-iops: 12s (ready)
```

**6. Daemon skew (`SKEW_MAX_PCT`).** When more than one daemon runs a measured IO phase, the runner passes
`--svcminmax` and parses `Svc IOPS` from `<phase>.txt` into `svc_iops_min`, `svc_iops_max`, and `svc_skew_pct`
(and the `SKEW%` column in `summary.txt`). If `max / min × 100 > SKEW_MAX_PCT` (default `125`, i.e. 1.25×), or if
one daemon reports `0` IOPS while another is active, the runner warns and names the slowest and fastest pods:

```
SKEW:     daemon skew in read-iops (READ): min=15838 (eb-blk-elbencho-1) max=15880 (eb-blk-elbencho-0) IOPS, max/min=100.3% (limit SKEW_MAX_PCT=100%) (check slow nodes, uneven placement, or noisy neighbours)
```

Phases without `Svc IOPS` (single daemon, test 10 with `LAT_PODS=1`, or metadata) leave the columns empty (`-`).

**7. Provenance and packaging (`env.json`, `commands.sh`, `package.sh`).** Every run writes `env.json` and
`commands.sh` automatically. Sample `env.json` excerpt (NFS):

```json
{
  "timestamp": "2026-12-17T08:36:41Z",
  "git_sha": "6d89bac6c404907db7ec4cda9e5d9457bb79d164",
  "protocol": "nfs",
  "test": "11",
  "kubectl_version": "v1.34.1",
  "server_version": "v1.32.2",
  "elbencho_version": "3.3-3",
  "image": "rafmoshe2500/elbencho:3.3-3",
  "mounts": [
    {"pod": "eb-nfs-elbencho-0", "node": "eb-worker2", "fstype": "nfs4", "vers": "4.1", "nconnect": "8", "rsize": "1048576", "wsize": "1048576", "proto": "tcp", "addr": "10.96.214.235"}
  ],
  "clock_skew_s": [
    {"node": "eb-worker2", "pod": "eb-nfs-elbencho-0", "skew_s": 0}
  ]
}
```

Sample `commands.sh` excerpt (S3, credentials kept as `$ELBENCHO_S3`):

```bash
#!/usr/bin/env bash
# elbencho commands shown for s3 02-read-iops (20261217-103753)
# phase: read-iops (2026-12-17T08:38:11Z)
elbencho $ELBENCHO_S3 --hosts "$ELBENCHO_HOSTS" --lat --latpercent --latpercent9s 2 -r --s3fastget -t 2 --iodepth 1 -n 1 -N 10 -s 4k -b 4k --s3objprefix iops/ --timelimit 1 --infloop ebval-\[1-2\]
```

`benchmarks/package.sh <run dir | sweep id | date>` copies the matching files (plus a filtered `summary.csv`),
skips bulky job/tree files (`job-*`, `pgd-tree-*.txt`, `train-tree.txt`, `tree.txt`, temp dotfiles), scans every
staged file for literal `S3_SECRET_KEY`, `AWS_SECRET_ACCESS_KEY`, `PROM_TOKEN` (from environment, args, or staged
`*.env`/`*.grid`/`values.yaml`, and for S3 runs the run's Kubernetes Secret), literal `--s3secret` flags, `Authorization`
headers and `user:password@` URLs (refuses S3 results whose secret is unknown unless `ALLOW_UNSCANNED=1`), writes `MANIFEST` with `sha256sum`, and creates
`package-<label>.tar.gz` (or leaves a staging directory with a warning if `tar` is not installed). If a literal
secret is found, it aborts without writing the archive or printing the secret value:

```
[package] created /c/Users/.../results/package-compare-20261217-103832.tar.gz (16K, 63 file(s) + MANIFEST)
# or, when a literal secret is detected:
[package] SECRET LEAK: s3/02-read-iops/20261217-222222/console.log contains literal S3_SECRET_KEY
[package] ERROR: refusing to bundle: 1 secret leak(s) detected (secret values are not printed)
```

### New data vs. overwrite (`WRITE_MODE`)

Writing new data and overwriting existing data are different operations for most storage systems:
a filesystem allocates blocks for a new file (and a thin volume its backing store), an object store adds an index
entry for a new key but has to retire the old version (garbage collection, versioning) for an overwrite.
Before, test 03 measured whichever happened to be the case (new files when it ran first, an overwrite after a read
test). Now it is chosen:

| | `overwrite` (default) | `fresh` |
|---|---|---|
| nfs / xfs 03 | prepares the dataset, then rewrites it in a loop | deletes the dataset files (not measured), then writes them as new files **once**, at most `DURATION` s |
| raw block 01 03 09 | rewrites the preconditioned device | not possible (a device has nothing to allocate) |
| S3 01 03 09 | writes the dataset first, then PUTs replace those objects in a loop | every PUT goes to a new key under `fresh/<run>/`, once, at most `DURATION` s; the keys are deleted afterwards (not measured) |

A `fresh` run that finishes the whole dataset before `DURATION` says so: raise `DATASET_SIZE` for a longer
measurement.

**S3 cleanup of a `fresh` run.** A fresh run can leave millions of objects, and one list + delete process
manages only a few thousand objects/s, so the delete would take hours. Instead it runs inside the daemon pods:
every thread's keys (`fresh/<run>/r<rank>/d0/r<rank>-f<i>`) are split 10 ways by the first digit of `<i>`, these key
ranges are dealt to all pods, and every pod deletes `CLEANUP_PAR` (16) ranges at a time (list + DeleteObjects,
1000 keys per request). More pods delete faster. The job runs detached in the pods (a dropped `kubectl` connection
does not stop it; Ctrl+C does), and every 5 s a line shows how far it is:
```
fresh-cleanup: 1280 key ranges under <bucket>/fresh/20261220-210418/ on 4 pod(s), 16 parallel deletes per pod
fresh-cleanup: 630 of 1280 key ranges done, 76238 objects deleted (7641/s), ~15s left, 15s
fresh-cleanup: 244606 objects deleted in 41s
fresh-cleanup: nothing left under <bucket>/fresh/20261220-210418/
```
At the end a listing checks that nothing is left (if something is, one more pass over the whole prefix).
`FRESH_CLEANUP=0` skips the delete; `FRESH_CLEANUP=parallel` deletes key by key (`-F`) on all pods, for S3
without DeleteObjects (slow: it tries every key of the dataset). The read tests prepare their dataset again after an nfs / xfs `fresh` run.

## How the 70/30 mixes work

**Any ratio, not only 70/30:** `READ_PCT=<1..99>` sets the share of reads (default 70), e.g. 50/50 or 90/10:
```
./benchmarks/raw-block/06-mix70-4k.sh STORAGE_CLASS=fast-block READ_PCT=50
./benchmarks/s3/05-mix70-32k-128k.sh S3_ENDPOINT=https://s3.example READ_PCT=90
```
The test names keep "70" (they name the default); the ratio of the run is in `params.env`, in the command
(`--rwmixpct 50`) and in the `mix ratio` line of the final report, which shows the share that was really reached.

- **Files / block devices:** `--rwmixpct 70` makes every thread do 70% reads and 30% writes, at random offsets.
  `-b 32k:1,64k:1,128k:1` picks the size of every I/O from the weighted list (needs elbencho ≥ 3.2.1).
- **S3:** elbencho does not allow `--rwmixpct` with S3, and `--rwmixthr` cannot be combined with mixed object
  sizes. So the S3 runner runs **two coordinated elbencho runs** that start at the same second:
  - readers (70% of `THREADS`) GET a prepared dataset of mixed-size objects;
  - writers (30%) PUT objects of the same size mix under another prefix.
  
  The chart runs two elbencho services per pod for this (ports 1611 and 1612). The summary prints the
  **combined** result and the real read share that was achieved. elbencho's custom tree mode supports only one
  bucket, so the mixes use the bucket `<BUCKET_PREFIX>-mix`.

  **Large datasets: `MIX_MODE`.** Mixed object sizes in one elbencho run need an object list (treefile) with one
  line per object, and every elbencho run loads it into every daemon: ~100 bytes of RAM per object and ~5 s per
  million objects, each time. At `DATASET_SIZE=500g` test 06 (1k/2k/4k) has ~225 million objects: ~21 GiB of RAM
  per daemon instance and ~19 min of loading per run - it never starts. So there are two modes:

  | `MIX_MODE` | how | when |
  |---|---|---|
  | `tree` | one reader and one writer run over the object list: every request picks its size from `BS_MIX` | small datasets |
  | `split` | one reader and one writer run **per object size** (`-n 1 -N <n> -s <size>`, no list: setup and memory do not grow with the dataset), all started in the same second, on 2 × <sizes> service instances per pod (6 for 1k/2k/4k). The threads are split by the weights of `BS_MIX` | large datasets |
  | `auto` (default) | `tree` up to `MIX_TREE_MAX` (2,000,000) objects, `split` above | |

  In `split` mode every size has its own dataset `mix-NN/r/c<size>/`, prepared with async PUTs
  (`--iodepth PREP_IODEPTH`, default 16) and `[x% of N objects, ~ETA]` progress. The summary adds the share of
  the requests each size got (it follows the threads, but a faster size makes more requests):
  ```
  SIZES     share of the requests: 1k=33.4% 2k=33.5% 4k=33.1%  (BS_MIX=1k:1,2k:1,4k:1)
  ```

  **The request mix is not the thread split.** `READ_PCT` splits the threads; how many requests each side makes
  depends on its latency. GETs are usually faster than PUTs, so 70 % reader threads give more than 70 % GETs.
  The summary prints the real share and, when it is off by more than 5 points, the `READ_PCT` that gives the
  wanted request mix (from the measured per-thread rates):
  ```
  COMBINED  ops/s read=1794 write=410 total=2204  (read share 81.4%) ...
  NOTE      the request mix is 81/19, not the 70/30 thread split ... For a 70% request mix set READ_PCT=55 (estimate)
  ```

  **The common start.** elbencho checks `--start` only after its setup: it connects to every daemon and uploads the
  treefile (one line per object, millions for test 06) to every daemon, which parses it. A fixed lead time of a few
  seconds is not enough then (`Defined start time has already passed. Aborting.`). So the runner first times this
  setup with a dry run of both commands (`--dryrun`: the same setup, no I/O), and sets the common start
  2 × that + 10 s ahead (log: `setup of both runs ... takes 9s -> common start in 28s`). The waiting time is not
  counted in the daemon CPU. If one run still misses the start, its partner is stopped - one half of a mix must not
  run alone - and both are retried with a longer lead time (up to 3 times). `START_DELAY=<seconds>` sets the lead
  time by hand and skips the dry run.

  **What you see while it sets up.** The object list of test 06 at the default `DATASET_SIZE=16g` has ~7 million
  entries (~140 MB); every daemon instance needs ~100 bytes of RAM per entry (~700 MB) and ~5 s per million entries
  to load it, before every elbencho run of the test (prepare, dry run, warmup, measured run). The runner prints
  this estimate at the start (and warns when `MEMORY` is too small for it), a `... still running (<phase>): Ns so
  far, no new output for Ns - <why>` line every `HEARTBEAT` (30) s while elbencho is quiet, a `common start in Ns`
  countdown before the two runs start, and `[x% of N objects, ~Ns left]` behind every live line of the prepare.
  A smaller `DATASET_SIZE` (or larger objects in `BS_MIX`) shortens all of it.

  **Cleanup.** The writers create new objects under `<BUCKET_PREFIX>-mix/mix-NN/w/`. They are removed after the
  run (list + DeleteObjects, not measured, with a check that nothing is left), so that every run writes new keys.
  In `split` mode the delete runs in all pods at the same time, with progress (as for `WRITE_MODE=fresh`).
  `MIX_CLEANUP=0` keeps them. The read dataset (`mix-NN/r/`) stays for the next run.

## Async IO blocked (`io_getevents failed ... Operation not permitted`)

```
ERROR: Getting async IO events (io_getevents) failed. NumPending: 16; ReturnCode: -1; ... SysErr: Operation not permitted
```

elbencho uses libaio for `--iodepth` > 1. The libaio in the official `breuner/elbencho` image (Ubuntu 24.04+) needs the
`io_pgetevents` syscall, which the CRI-O/OpenShift default seccomp profile denies. The `prepare` phase still works,
because it is plain synchronous IO.

- **Fix:** use the chart's default image `rafmoshe2500/elbencho:3.3-3` (static binary, see the main README and the
  `Dockerfile`), which works under that profile with any iodepth. If you set `IMAGE_REPO=breuner/elbencho`, you get
  this error again.
Check whether a filter is active in a pod: `grep Seccomp /proc/1/status` shows `2` when it is.

- **Nothing to do:** with `AIO=auto` (default) the runner detects this before the measured phase, prints a warning and
  runs with `THREADS × IODEPTH` threads at `IODEPTH=1`. This gives the same concurrency per pod and is the
  normal way to load NFS. The summary then shows the real thread count and `iodepth 1`.
  In an iodepth sweep (`SWEEP_IODEPTH`) the steps become thread counts. Only for a true libaio queue-depth curve you
  need the permanent fix.
- **Permanent fix:** run the pods without a seccomp filter. The chart supports it:
  `HELM_ARGS="--set securityContext.seccompProfile.type=Unconfined"`. On OpenShift the pods' service account needs an
  SCC that allows it (for example `oc adm policy add-scc-to-user privileged -z default -n elbencho-bench`, or a narrower custom
  SCC with `seccompProfiles: ["*"]`), which is a cluster admin decision.
- Check the result: the pod should then show `Seccomp: 0`, and the log line `async IO (libaio) works in the pods`.

## Only some of the pods come up

After a change of pod settings (`HELM_ARGS`, `CPU`, `NCONNECT`, ...) a plain StatefulSet replaces its pods one at a time and stops
at the first one that cannot start, so you see one new pod and the rest unchanged. The runner avoids this: when
the settings change, it restarts all daemons at once. If pods still do not become ready within `WAIT_TIMEOUT`
(default 10m), it prints the pod states and the latest warning events, which name the reason:

| Event | Meaning |
|---|---|
| `FailedCreate` on the StatefulSet: `unable to validate against any security context constraint` | OpenShift SCC. The service account of the pods may not use what they ask for (for example `seccompProfile: Unconfined`). Grant a suitable SCC to the account the pods run as |
| `FailedScheduling` | `SPREAD=required` needs one node per daemon; also `NODE_SELECTOR`, taints, CPU/memory requests |
| `FailedMount` / pending PVC | StorageClass or NFS mount problem |

By hand: `oc -n elbencho-bench get events --sort-by=.lastTimestamp | tail -20` and `oc -n elbencho-bench describe sts eb-nfs-elbencho`.
`oc -n elbencho-bench delete pod -l app.kubernetes.io/name=elbencho` restarts all daemons at once.

## Daemons not reachable (port 1611)

elbencho runs in the controller pod and talks to every daemon over the pod network: port 1611, and 1612 for the
second service instance (S3, NFS). No Route or LoadBalancer is involved, so these ports cannot be reached from
outside the cluster: run elbencho by hand only in the controller pod (`deploy.sh` prints the command).

After every deploy the runner asks each daemon port for `GET /status` from the controller pod (elbencho itself
waits only 5 s and names just the first host it cannot reach). If one does not answer, the run stops with a table:

| PROBLEM | Meaning |
|---|---|
| `dns` | The name does not resolve: the pod does not exist (`PODS` changed, an old controller pod), or cluster DNS fails |
| `refused` | The pod is reachable but nothing listens: the elbencho container is restarting or crashed (see restarts and last exit, `OOMKilled` → raise `MEMORY`) |
| `timeout` | Packets are dropped: a NetworkPolicy in the namespace, or a firewall between the controller's node and that pod's node. A pod is "Ready" when the kubelet on its own node reaches the port, so ready-but-timeout means the path between the nodes |
| `noroute` | The pod network to that node is broken |

By hand, in the controller pod: `timeout 5 bash -c 'exec 3<>/dev/tcp/eb-s3-elbencho-0.eb-s3-elbencho/1611' && echo open`.
With `PODS=auto` the daemons run on every node (control plane and infra nodes too): if only those fail, use
`NODE_SELECTOR` or `TOLERATE_ALL=0`.

## Caveats
- **Dataset validation and stale markers.** With `PREPARE=auto`, the suite verifies markers before skipping
  `prepare` (first/last file size on file, PVC UIDs and `blockdev --getsize64` on block, first/last object
  `--stat` on S3). It is intentionally cheap, so if only middle files/objects were deleted or overwritten in place
  without changing size, run once with `PREPARE=always`.
- **Raw block tests overwrite the whole device** of every PVC they create.
- **RWO sharing:** tests 08/09 on XFS or raw block put all pods on the same node (a RWO limit). Use `ACCESS_MODE=ReadWriteMany` with a
  storage that supports multi-node block/filesystem sharing.
- **S3 data is never deleted** by `cleanup.sh`. Use your S3 tools, or
  `elbencho --s3endpoints ... -D -F -n 1 -N <n> -t <t> bucket` from the controller pod.
- **Live progress** prints a line every 5 s (`LIVE=0` turns it off).
