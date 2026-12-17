#!/usr/bin/env bash
# Package benchmark results into a self-contained tarball (or staging directory if tar is unavailable)
# with a SHA-256 MANIFEST, excluding bulky job files and refusing to bundle literal secrets.
#
#   usage: ./package.sh <run dir | sweep id | date> [OUT=<path>] [RESULTS_DIR=<dir>]
#
#   <run dir>   path to a single run directory (e.g. benchmarks/results/raw-block/02-read-iops/20261217-101500)
#   <sweep id>  sweep-*, curve-*, rep-*, matrix-*, or compare-* ID under RESULTS_DIR
#   <date>      YYYYMMDD, YYYY-MM-DD, or YYYYMMDD-HHMMSS prefix matching runs under RESULTS_DIR
#
# Secret check: scans all staged files for literal values of S3_SECRET_KEY, AWS_SECRET_ACCESS_KEY, and
# PROM_TOKEN (from the environment, KEY=VALUE args, or staged params.env / values.yaml / *.grid files),
# as well as literal --s3secret flags. Refuses to write the bundle if any match is found.
set -euo pipefail

BENCH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
log()  { printf '[package] %s\n' "$*" >&2; }
warn() { printf '[package] WARNING: %s\n' "$*" >&2; }
die()  { printf '[package] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  die "usage: package.sh <run dir | sweep id | date> [OUT=<path>] [RESULTS_DIR=<dir>]"
}

# shellcheck source=benchmarks/lib/help.sh
source "$BENCH_DIR/lib/help.sh"
_HELP_MODE=$(help_flag_in "$@")
if [ -n "$_HELP_MODE" ]; then
  help_package "$_HELP_MODE"
  exit 0
fi
[ $# -ge 1 ] || usage
TARGET=$1; shift
RESULTS_DIR=${RESULTS_DIR:-$BENCH_DIR/results}
OUT=${OUT:-}
ARG_S3_SECRET=0   # 1 = an S3 secret was given as a KEY=VALUE argument (an ambient environment variable does not count)
ARG_S3_VALS=()
for kv in "$@"; do
  case "$kv" in
    OUT=*) OUT=${kv#OUT=} ;;
    RESULTS_DIR=*) RESULTS_DIR=${kv#RESULTS_DIR=} ;;
    S3_SECRET_KEY=*) S3_SECRET_KEY=${kv#S3_SECRET_KEY=}; ARG_S3_SECRET=1; ARG_S3_VALS+=("$S3_SECRET_KEY") ;;
    AWS_SECRET_ACCESS_KEY=*) AWS_SECRET_ACCESS_KEY=${kv#AWS_SECRET_ACCESS_KEY=}; ARG_S3_SECRET=1; ARG_S3_VALS+=("$AWS_SECRET_ACCESS_KEY") ;;
    PROM_TOKEN=*) PROM_TOKEN=${kv#PROM_TOKEN=} ;;
    *) die "unknown argument '$kv' (expected OUT=..., RESULTS_DIR=...)" ;;
  esac
done

[ -d "$RESULTS_DIR" ] || [ -d "$TARGET" ] || die "RESULTS_DIR '$RESULTS_DIR' does not exist"
RESULTS_DIR_ABS=""
if [ -d "$RESULTS_DIR" ]; then
  RESULTS_DIR_ABS=$(cd "$RESULTS_DIR" && pwd -P)
fi

if command -v sha256sum >/dev/null 2>&1; then
  HASH_CMD=(sha256sum --)
elif command -v shasum >/dev/null 2>&1; then
  HASH_CMD=(shasum -a 256 --)
else
  die "sha256sum not found"
fi

sanitize() {
  printf '%s' "$1" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/^-+//; s/-+$//'
}

# Staging root inside the output directory so moving it (when tar is missing) stays on one filesystem.
STAGE_BASE=${RESULTS_DIR_ABS:-$(pwd -P)}
if [ -n "$OUT" ]; then
  out_parent=$(dirname "$OUT")
  mkdir -p "$out_parent"
  STAGE_BASE=$(cd "$out_parent" && pwd -P)
fi
STAGE_PARENT=$(mktemp -d "$STAGE_BASE/.pkg-tmp-XXXXXX")
cleanup() {
  if [ -n "${STAGE_PARENT:-}" ] && [ -d "$STAGE_PARENT" ]; then
    rm -rf "$STAGE_PARENT"
  fi
}
trap cleanup EXIT INT TERM

LABEL=""
MODE=""
ID=""
DATE_NORM=""
if [ -d "$TARGET" ]; then
  MODE=dir
  TARGET_DIR=$(cd "$TARGET" && pwd -P)
elif [ -n "$RESULTS_DIR_ABS" ] && [ -d "$RESULTS_DIR_ABS/$TARGET" ]; then
  MODE=dir
  TARGET_DIR=$(cd "$RESULTS_DIR_ABS/$TARGET" && pwd -P)
else
  base=$(basename "$TARGET")
  id=${base%.txt}; id=${id%.tsv}; id=${id%.csv}; id=${id%.plan}; id=${id%.grid}
  case "$id" in
    sweep-*|curve-*|rep-*|matrix-*|compare-*)
      MODE=id; ID=$id; LABEL=$(sanitize "$id") ;;
    *)
      norm=$TARGET
      if [[ $norm =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})([-_]([0-9]{2,6}))?$ ]]; then
        norm="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
        if [ -n "${BASH_REMATCH[5]:-}" ]; then norm="$norm-${BASH_REMATCH[5]}"; fi
      fi
      if [[ $norm =~ ^[0-9]{8}(-[0-9]{2,6})?$ ]]; then
        MODE=date; DATE_NORM=$norm; LABEL=$(sanitize "$norm")
      else
        die "target '$TARGET' is not an existing directory, sweep/curve/rep/matrix/compare id, or date (YYYYMMDD[-HHMMSS])"
      fi ;;
  esac
fi

if [ "$MODE" = dir ]; then
  if [ -n "$RESULTS_DIR_ABS" ] && [[ $TARGET_DIR == "$RESULTS_DIR_ABS/"* ]]; then
    LABEL=$(sanitize "${TARGET_DIR#"$RESULTS_DIR_ABS/"}")
  else
    LABEL=$(sanitize "$(basename "$TARGET_DIR")")
  fi
fi
: "${LABEL:=results}"
BUNDLE_NAME="package-$LABEL"
STAGE="$STAGE_PARENT/$BUNDLE_NAME"
mkdir -p "$STAGE"

FILE_COUNT=0
INCLUDED_RUN_DIRS=()
SEEN_DIRS=""
SEEN_FILES=""

mark_seen_dir() {
  case "$SEEN_DIRS" in
    *"|$1|"*) return 1 ;;
    *) SEEN_DIRS="$SEEN_DIRS|$1|"; return 0 ;;
  esac
}
mark_seen_file() {
  case "$SEEN_FILES" in
    *"|$1|"*) return 1 ;;
    *) SEEN_FILES="$SEEN_FILES|$1|"; return 0 ;;
  esac
}

is_excluded_name() {
  case "$1" in
    job-*|cooldown-cmd.log|pgd-tree-*.txt|train-tree.txt|tree.txt|*.tar.gz|*.tgz|*.tmp|.cpu0|.cpu1|.net0|.net1|.env-*|.ds-verify-err|.skew-warn|.pkg-tmp-*)
      return 0 ;;
    *) return 1 ;;
  esac
}

copy_one_file() {   # copy_one_file <src> <rel-dest>
  local src=$1 rel=$2 bname
  [ -f "$src" ] && [ ! -L "$src" ] || return 0
  bname=$(basename "$src")
  if is_excluded_name "$bname"; then return 0; fi
  if ! mark_seen_file "$rel"; then return 0; fi
  mkdir -p "$STAGE/$(dirname "$rel")"
  cp -p -- "$src" "$STAGE/$rel"
  FILE_COUNT=$((FILE_COUNT + 1))
}

copy_run_dir() {   # copy_run_dir <dir>
  local d=$1 abs rel_root f rel
  if [ ! -d "$d" ]; then
    warn "referenced run directory not found, skipping: $d"
    return 0
  fi
  abs=$(cd "$d" && pwd -P)
  if ! mark_seen_dir "$abs"; then return 0; fi
  INCLUDED_RUN_DIRS+=("$d")
  if [ "$abs" != "$d" ]; then INCLUDED_RUN_DIRS+=("$abs"); fi
  if [ -n "$RESULTS_DIR_ABS" ] && [[ $abs == "$RESULTS_DIR_ABS/"* ]]; then
    rel_root="${abs#"$RESULTS_DIR_ABS/"}"
    INCLUDED_RUN_DIRS+=("$rel_root")
  else
    rel_root="runs/$(sanitize "$(basename "$abs")")"
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel=${f#"$abs/"}
    if [ "$rel" = "MANIFEST" ] && [ "$rel_root" = "." ]; then continue; fi
    copy_one_file "$f" "$rel_root/$rel"
  done < <(find "$abs" -type f | LC_ALL=C sort)
}

csv_run_dirs_by_col() {   # csv_run_dirs_by_col <col-name> <value>
  local col=$1 val=$2 cf
  [ -n "$RESULTS_DIR_ABS" ] || return 0
  for cf in "$RESULTS_DIR_ABS/summary.csv" "$RESULTS_DIR_ABS"/summary-old-*.csv; do
    [ -f "$cf" ] || continue
    awk -F, -v col="$col" -v val="$val" '
      NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next }
      (col in h) && ("run_dir" in h) && $(h[col]) == val && $(h["run_dir"]) != "" { print $(h["run_dir"]) }
    ' "$cf" | tr -d '\r'
  done | awk '!seen[$0]++'
}

resolve_run_dir() {   # map a summary.csv run_dir path to an existing local path if possible
  local d=$1
  if [ -d "$d" ]; then echo "$d"; return 0; fi
  if [ -n "$RESULTS_DIR_ABS" ]; then
    case "$d" in
      */results/*)
        local cand="$RESULTS_DIR_ABS/${d#*/results/}"
        if [ -d "$cand" ]; then echo "$cand"; return 0; fi ;;
    esac
  fi
  echo "$d"
}

if [ "$MODE" = dir ]; then
  copy_run_dir "$TARGET_DIR"
elif [ "$MODE" = id ]; then
  [ -n "$RESULTS_DIR_ABS" ] || die "RESULTS_DIR '$RESULTS_DIR' does not exist"
  for ext in txt tsv csv plan grid; do
    if [ -f "$RESULTS_DIR_ABS/$ID.$ext" ]; then
      copy_one_file "$RESULTS_DIR_ABS/$ID.$ext" "$ID.$ext"
    fi
  done
  for f in "$RESULTS_DIR_ABS/$ID"-s*.txt; do
    [ -f "$f" ] || continue
    copy_one_file "$f" "$(basename "$f")"
  done
  case "$ID" in
    sweep-*|curve-*)
      while IFS= read -r rd; do
        [ -n "$rd" ] || continue
        copy_run_dir "$(resolve_run_dir "$rd")"
      done < <(csv_run_dirs_by_col sweep_id "$ID") ;;
    rep-*)
      while IFS= read -r rd; do
        [ -n "$rd" ] || continue
        copy_run_dir "$(resolve_run_dir "$rd")"
      done < <(csv_run_dirs_by_col repeat_id "$ID") ;;
    matrix-*)
      if [ -f "$RESULTS_DIR_ABS/$ID.csv" ]; then
        while IFS= read -r rd; do
          [ -n "$rd" ] || continue
          copy_run_dir "$(resolve_run_dir "$rd")"
        done < <(awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; next } ("run_dir" in h) && $(h["run_dir"]) != "" { print $(h["run_dir"]) }' "$RESULTS_DIR_ABS/$ID.csv" | tr -d '\r' | awk '!seen[$0]++')
      fi ;;
    compare-*)
      for f in "$RESULTS_DIR_ABS"/sweep-*-"$ID"-*; do
        [ -f "$f" ] || continue
        copy_one_file "$f" "$(basename "$f")"
        case "$f" in
          *.tsv)
            sid=$(basename "$f" .tsv)
            while IFS= read -r rd; do
              [ -n "$rd" ] || continue
              copy_run_dir "$(resolve_run_dir "$rd")"
            done < <(csv_run_dirs_by_col sweep_id "$sid") ;;
        esac
      done ;;
  esac
elif [ "$MODE" = date ]; then
  [ -n "$RESULTS_DIR_ABS" ] || die "RESULTS_DIR '$RESULTS_DIR' does not exist"
  for d in "$RESULTS_DIR_ABS"/*/*/"$DATE_NORM"*; do
    [ -d "$d" ] || continue
    copy_run_dir "$d"
  done
  for f in "$RESULTS_DIR_ABS"/*-"$DATE_NORM"*; do
    [ -f "$f" ] || continue
    bn=$(basename "$f")
    case "$bn" in package-*|summary-old-*) continue ;; esac
    copy_one_file "$f" "$bn"
  done
fi

# Include a filtered summary.csv for the bundled run directories if summary.csv has matching rows.
if [ -n "$RESULTS_DIR_ABS" ] && [ -f "$RESULTS_DIR_ABS/summary.csv" ] && [ "${#INCLUDED_RUN_DIRS[@]}" -gt 0 ]; then
  want_file="$STAGE_PARENT/.want-dirs"
  printf '%s\n' "${INCLUDED_RUN_DIRS[@]}" > "$want_file"
  sum_tmp="$STAGE_PARENT/.summary.csv"
  awk -F, '
    FNR == NR { w[$0] = 1; next }
    FNR == 1 { for (i = 1; i <= NF; i++) h[$i] = i; hdr = $0; next }
    ("run_dir" in h) {
      rd = $(h["run_dir"]); gsub(/\r/, "", rd)
      rel = rd; sub(/^.*\/results\//, "", rel)
      if ((rd in w) || (rel in w)) {
        if (!printed) { print hdr; printed = 1 }
        print $0
      }
    }
  ' "$want_file" "$RESULTS_DIR_ABS/summary.csv" > "$sum_tmp"
  if [ -s "$sum_tmp" ]; then
    cp -p -- "$sum_tmp" "$STAGE/summary.csv"
    FILE_COUNT=$((FILE_COUNT + 1))
  fi
  rm -f "$want_file" "$sum_tmp"
fi

[ "$FILE_COUNT" -gt 0 ] || die "nothing found to package for '$TARGET' in ${RESULTS_DIR_ABS:-$TARGET}"

# ------------------------------------------------------------- secret scan ---
# Collect literal S3 secret and PROM token values (never access keys: e.g. 'bench' collides with 'elbencho').
SECRET_NAMES=()
SECRET_VALS=()
is_placeholder() {   # only exact placeholders: empty, a variable reference ($NAME / ${NAME}), <REDACTED>, empty quotes
  [ -n "$1" ] || return 0
  if [[ $1 =~ ^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?$ ]]; then return 0; fi
  case "$1" in '<REDACTED>'|'""'|"''") return 0 ;; esac
  return 1
}
add_secret() {   # add_secret <label> <value>
  local lbl=$1 val=$2 existing
  if is_placeholder "$val"; then return 0; fi
  for existing in ${SECRET_VALS[@]+"${SECRET_VALS[@]}"}; do
    if [ "$existing" = "$val" ]; then return 0; fi
  done
  SECRET_NAMES+=("$lbl")
  SECRET_VALS+=("$val")
}

add_secret "S3_SECRET_KEY" "${S3_SECRET_KEY:-}"
add_secret "AWS_SECRET_ACCESS_KEY" "${AWS_SECRET_ACCESS_KEY:-}"
add_secret "PROM_TOKEN" "${PROM_TOKEN:-}"
# a secret given on the command line counts for coverage only when it is a real value that is scanned for
if [ "$ARG_S3_SECRET" = 1 ]; then
  for sv in ${ARG_S3_VALS[@]+"${ARG_S3_VALS[@]}"}; do
    if is_placeholder "$sv"; then die "the S3 secret given on the command line is a placeholder, not a value to scan for"; fi
  done
fi

while IFS= read -r f; do
  [ -n "$f" ] || continue
  bn=$(basename "$f")
  case "$bn" in
    *.env|*.grid|values.yaml)
      while IFS= read -r line; do
        line=${line%$'\r'}
        if [[ $line =~ ^[[:space:]]*(S3_SECRET_KEY|AWS_SECRET_ACCESS_KEY|PROM_TOKEN)[[:space:]]*=[[:space:]]*(.+)$ ]]; then
          k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
          v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
          add_secret "$k (from $bn)" "$v"
        elif [ "$bn" = "values.yaml" ] && [[ $line =~ ^[[:space:]]*secretKey[[:space:]]*:[[:space:]]*(.+)$ ]]; then
          v=${BASH_REMATCH[1]}
          v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
          add_secret "secretKey (from $bn)" "$v"
        fi
      done < "$f" ;;
  esac
done < <(find "$STAGE" -type f | LC_ALL=C sort)

# S3 runs keep the secret in a Kubernetes Secret (existingSecret in the run's values.yaml),
# never in the result files. To scan for it, read it from the cluster (read-only). Fail closed: an S3 bundle whose
# secret could not be scanned for is refused unless ALLOW_UNSCANNED=1 (checked per run: another run's secret does not count).
S3_RUNS=0
UNSCANNED=()
UNRESOLVED=()      # runs whose own Secret could not be read (or changed since the run)
UNRESOLVED_IDS=""  # their distinct namespace/Secret names
while IFS= read -r f; do
  [ -n "$f" ] || continue
  ns=""; sn=""; pr=""; d=$(dirname "$f")
  while IFS= read -r line; do
    line=${line%$'\r'}
    case "$line" in
      PROTO=*) pr=${line#PROTO=} ;;
      NAMESPACE=*) ns=${line#NAMESPACE=} ;;
    esac
  done < "$f"
  [ "$pr" = s3 ] || continue
  S3_RUNS=$((S3_RUNS + 1))
  # the Secret name the run really used: existingSecret in its rendered values.yaml (no guessing)
  if [ -f "$d/values.yaml" ]; then
    sn=$(awk '/^[[:space:]]*existingSecret[[:space:]]*:/ { v = $0; sub(/^[^:]*:[[:space:]]*/, "", v); gsub(/["'\''[:space:]]/, "", v); print v; exit }' "$d/values.yaml" | tr -d '\r')
  fi
  # the Secret must still be the one the run used: its uid / resourceVersion were saved in s3-secret.id at the run
  # (a recreated or rotated Secret holds another value, so scanning for it would prove nothing)
  v=""; why="Secret not recorded"
  rec=""; [ -f "$d/s3-secret.id" ] && rec=$(tr -d '\r\n' < "$d/s3-secret.id")
  if [ -z "$rec" ]; then
    why="the run did not record its Secret identity (s3-secret.id)"
  elif ! [[ $ns =~ ^[a-z0-9.-]+$ && $sn =~ ^[a-z0-9.-]+$ ]]; then
    why="Secret name / namespace not recorded"
  elif ! command -v kubectl >/dev/null 2>&1; then
    why="kubectl not found"
  else
    cur=$(kubectl -n "$ns" get secret "$sn" --request-timeout=15s -o 'jsonpath={.metadata.uid}/{.metadata.resourceVersion}' 2>/dev/null || true)
    if [ -z "$cur" ]; then
      why="Secret $ns/$sn not readable"
    elif [ "$cur" != "$rec" ]; then
      why="Secret $ns/$sn changed since the run (recreated or rotated)"
    else
      v=$(kubectl -n "$ns" get secret "$sn" --request-timeout=15s -o 'jsonpath={.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)
      [ -n "$v" ] || why="Secret $ns/$sn has no AWS_SECRET_ACCESS_KEY"
    fi
  fi
  if [ -n "$v" ]; then
    add_secret "AWS_SECRET_ACCESS_KEY (Secret $ns/$sn)" "$v"
  else
    UNRESOLVED+=("${d#"$STAGE/"}: $why")
    # distinct Secret versions: a run with an unknown identity gets its own key (unknown identities never merge)
    if [ -n "$rec" ] && [ -n "$ns" ] && [ -n "$sn" ]; then key="$ns/$sn@${rec//[[:space:]]/_}"; else key="unknown#${#UNRESOLVED[@]}"; fi
    case " $UNRESOLVED_IDS " in *" $key "*) ;; *) UNRESOLVED_IDS="$UNRESOLVED_IDS $key" ;; esac
  fi
done < <(find "$STAGE" -type f -name params.env | LC_ALL=C sort)
# A secret given on the package.sh command line (not from the environment) covers the unresolved runs only when
# they all used the same Secret: one value cannot stand for several different Secrets.
if [ "${#UNRESOLVED[@]}" -gt 0 ]; then
  n_ids=$(wc -w <<< "$UNRESOLVED_IDS")
  if [ "$ARG_S3_SECRET" = 1 ] && [ "$n_ids" -eq 1 ]; then
    for u in "${UNRESOLVED[@]}"; do warn "S3 run scanned with the secret given on the command line: $u"; done
  else
    UNSCANNED=("${UNRESOLVED[@]}")
  fi
fi
if [ "${#UNSCANNED[@]}" -gt 0 ]; then
  for u in "${UNSCANNED[@]}"; do warn "S3 run without a known secret value to scan for: $u"; done
  if [ "${ALLOW_UNSCANNED:-0}" = 1 ]; then
    warn "${#UNSCANNED[@]} S3 run(s) were not scanned for their literal secret (ALLOW_UNSCANNED=1); only the generic patterns were checked"
  else
    die "${#UNSCANNED[@]} S3 run(s) whose secret value is unknown (see above). Pass S3_SECRET_KEY=<secret> on the command line (only used for the scan; one value covers runs of one Secret only), or ALLOW_UNSCANNED=1 to bundle without the literal scan"
  fi
fi
# every secret is also searched in its shell-escaped (%q) and JSON-escaped forms
n_sec=${#SECRET_VALS[@]}
for ((i = 0; i < n_sec; i++)); do
  sv=${SECRET_VALS[$i]}
  q=$(printf '%q' "$sv"); [ "$q" = "$sv" ] || add_secret "${SECRET_NAMES[$i]} (shell-escaped)" "$q"
  j=${sv//\\/\\\\}; j=${j//\"/\\\"}; [ "$j" = "$sv" ] || add_secret "${SECRET_NAMES[$i]} (JSON-escaped)" "$j"
done

# auth headers (any scheme, optional quotes / backslashes), curl -u / --user name:secret, URL userinfo (user may be empty)
GENERIC_LEAK_RE='(authorization|x-auth-token|x-api-key|api-key|x-amz-security-token)[\"'\'']?[[:space:]]*[:=][[:space:]]*[\"'\'']?([a-z]+[[:space:]]+)?[a-z0-9+/=._~-]{8,}'
GENERIC_LEAK_RE+='|(^|[[:space:]"'\''])(-u|--user)[[:space:]=]+[\"'\'']*[^[:space:]:"'\'']*:[^[:space:]"'\'']+'
GENERIC_LEAK_RE+='|://[^/[:space:]@"'\'']*:[^/[:space:]@"'\'']+@'

leaks=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  rel=${f#"$STAGE/"}
  idx=0
  for sval in ${SECRET_VALS[@]+"${SECRET_VALS[@]}"}; do
    if grep -Fq -- "$sval" "$f"; then
      printf '[package] SECRET LEAK: %s contains literal %s\n' "$rel" "${SECRET_NAMES[$idx]}" >&2
      leaks=$((leaks + 1))
    fi
    idx=$((idx + 1))
  done
  # Also flag unmasked literal --s3secret arguments (ignoring $VAR references and <REDACTED>).
  if grep -Eq -- '(^|[[:space:]"'\''=])--s3secret\\?([=[:space:]"'\'']+)([^$[:space:]"'\''<\\]|\\?["'\'']\\?[^$[:space:]"'\''<\\])' "$f"; then
    printf '[package] SECRET LEAK: %s contains a literal --s3secret value\n' "$rel" >&2
    leaks=$((leaks + 1))
  fi
  # generic credential patterns: auth headers (any scheme, optional quotes), curl -u / --user name:secret, URL userinfo
  if grep -Eiq -- "$GENERIC_LEAK_RE" "$f"; then
    printf '[package] SECRET LEAK: %s contains an auth header, a -u / --user name:secret or a user:password@ URL\n' "$rel" >&2
    leaks=$((leaks + 1))
  fi
done < <(find "$STAGE" -type f | LC_ALL=C sort)

if [ "$leaks" -gt 0 ]; then
  die "refusing to bundle: $leaks secret leak(s) detected (secret values are not printed)"
fi

# ---------------------------------------------------------------- MANIFEST ---
(
  cd "$STAGE"
  find . -type f ! -name MANIFEST | LC_ALL=C sort | sed 's|^\./||' | while IFS= read -r rel; do
    "${HASH_CMD[@]}" "$rel"
  done > MANIFEST
)

# ----------------------------------------------------------------- archive ---
if command -v tar >/dev/null 2>&1; then
  if [ -z "$OUT" ]; then
    OUT="$STAGE_BASE/$BUNDLE_NAME.tar.gz"
  fi
  out_dir=$(cd "$(dirname "$OUT")" && pwd -P)
  out_base=$(basename "$OUT")
  (cd "$out_dir" && tar -czf "$out_base" -C "$STAGE_PARENT" "$BUNDLE_NAME")
  rm -rf "$STAGE_PARENT"
  STAGE_PARENT=""
  sz=$(du -h "$out_dir/$out_base" 2>/dev/null | awk '{print $1}' || echo "?")
  log "created $out_dir/$out_base ($sz, $FILE_COUNT file(s) + MANIFEST)"
  printf '%s\n' "$out_dir/$out_base"
else
  if [ -z "$OUT" ]; then
    OUT="$STAGE_BASE/$BUNDLE_NAME"
  else
    OUT=${OUT%.tar.gz}; OUT=${OUT%.tgz}
  fi
  [ ! -e "$OUT" ] || die "tar not found and staging directory '$OUT' already exists (remove it or set OUT=...)"
  mkdir -p "$(dirname "$OUT")"
  mv -- "$STAGE" "$OUT"
  rmdir "$STAGE_PARENT" 2>/dev/null || true
  STAGE_PARENT=""
  warn "tar not found - created staging directory instead: $OUT ($FILE_COUNT file(s) + MANIFEST)"
  printf '%s\n' "$OUT"
fi
