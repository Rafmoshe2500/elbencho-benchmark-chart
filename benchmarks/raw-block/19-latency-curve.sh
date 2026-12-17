#!/usr/bin/env bash
# RAW-BLOCK test 19: Latency curve: runs SWEEP_TEST (default 02 = read IOPS) unlimited (100 %), then at CURVE_PCTS % of that
#   rate (default 10 25 50 75 90), with every thread rate-limited (--limitread / --limitwrite). Prints ops/s, MiB/s and
#   avg / p50 / p99 / p99.9 latency per load level: the latency the storage gives below its maximum, and the knee.
#
# usage: ./19-latency-curve.sh [KEY=VALUE ...]      e.g.  ./19-latency-curve.sh STORAGE_CLASS=array-a SWEEP_TEST=01
# test tunables:     SWEEP_TEST CURVE_PCTS (+ all tunables of the swept test: PODS THREADS IODEPTH BS ...)
# general:           NAMESPACE CPU MEMORY NODE_SELECTOR PREPARE KEEP WARMUP EXTRA_ARGS NET_GBPS  (see ../README.md; REPEATS does not apply)
exec "$(dirname "$0")/../lib/run.sh" raw-block 19 "$@"
