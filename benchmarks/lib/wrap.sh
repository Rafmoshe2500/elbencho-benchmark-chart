#!/usr/bin/env bash
# Shared entry stub for benchmarks/<protocol>/NN-name.sh wrappers.
set -euo pipefail
src=${1:?usage: wrap.sh <wrapper-path> [KEY=VALUE ...]}; shift
dir=$(cd "$(dirname "$src")" && pwd)
proto=$(basename "$dir")
base=$(basename "$src")
test_id=${base%%-*}
exec "$dir/../lib/run.sh" "$proto" "$test_id" "$@"
