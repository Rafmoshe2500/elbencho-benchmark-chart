#!/usr/bin/env bash
# Compares two (or more) storage systems with the same tests, the same load generators and the same dataset,
# one system after the other, and prints the results side by side.
#
#   usage: ./compare.sh <raw-block|xfs|nfs|s3> TARGETS="<label>=<value> <label>=<value>" [ITEMS="..."] [KEY=VALUE ...]
#
#   TARGETS     one entry per system: a label (letters/digits) and the value of COMPARE_VAR for it
#   COMPARE_VAR what differs between the systems. Default: STORAGE_CLASS (raw-block, xfs), NFS_SERVER (nfs),
#               S3_ENDPOINT (s3)
#   ARGS_<label> extra KEY=VALUE settings for one system only, e.g. ARGS_b="NFS_PATH=/vol2 NCONNECT=16"
#   ITEMS       what to run on every system (default "max:01 max:02 max:03 max:04"):
#                 max:NN = 17-find-max on test NN (the most within the latency target)
#                 NN     = one run of test NN with the given settings
#   ROUNDS      number of interleaved rounds (default 1 = A then B; N > 1 = A, B, A, B, ...).
#               With N > 1, reports median and CoV per test and marks A-vs-B differences smaller than
#               the combined CoV (sqrt(cov_A^2 + cov_B^2)) as "not significant".
#   Everything else (PODS, CPU, DATASET_SIZE, LAT_*, DURATION ...) is passed to every run unchanged.
#   Default PODS=auto: a load generator on every node, the same nodes for every system.
#
# Each system gets its own releases (cmp-<label>-...) and its own volumes/dataset. Before a system runs, the
# daemons of the other systems are scaled to 0, so that they do not take CPU from it. Volumes are kept
# (a second compare run reuses the datasets); remove them with: ./cleanup.sh <protocol> RELEASE_PREFIX=cmp-<label>
#
# example: two distributed block arrays, everything else at the defaults
#   ./compare.sh raw-block TARGETS="arrayA=sc-array-a arrayB=sc-array-b"
set -uo pipefail
# Arrays that can be empty are expanded as ${a[@]+"${a[@]}"}: with set -u, bash < 4.4 (RHEL/CentOS 7: 4.2)
# treats a plain "${a[@]}" of an empty array as an unbound variable.
D=$(cd "$(dirname "$0")" && pwd)
BENCH_DIR=$D
# shellcheck source=benchmarks/lib/help.sh
source "$D/lib/help.sh"
_HELP_MODE=$(help_flag_in "$@")
if [ -n "$_HELP_MODE" ]; then
  _hp=""
  for _ha in "$@"; do case "$_ha" in -*|*=*) continue ;; *) _hp=$_ha; break ;; esac; done
  help_compare "$_HELP_MODE" "$_hp"
  exit 0
fi
P=${1:?usage: compare.sh <raw-block|xfs|nfs|s3> TARGETS=\"a=<value> b=<value>\" [ITEMS=...] [KEY=VALUE ...]}; shift
[ -f "$D/$P/profile.env" ] || { echo "unknown protocol '$P'" >&2; exit 1; }
TARGETS=""; ITEMS="max:01 max:02 max:03 max:04"; COMPARE_VAR=""; ROUNDS=${ROUNDS:-1}; PROFILE=${PROFILE:-}; PLAN=${PLAN:-0}; args=()
for kv in "$@"; do
  case $kv in
    TARGETS=*) TARGETS=${kv#*=} ;;
    ITEMS=*) ITEMS=${kv#*=} ;;
    COMPARE_VAR=*) COMPARE_VAR=${kv#*=} ;;
    ROUNDS=*) ROUNDS=${kv#*=} ;;
    PROFILE=*) PROFILE=${kv#*=}; args+=("$kv") ;;
    PLAN=*) PLAN=${kv#*=} ;;
    ARGS_*=*) k=${kv%%=*}; printf -v "CMP_ARGS_${k#ARGS_}" '%s' "${kv#*=}" ;;
    *=*) args+=("$kv") ;;
    *) echo "arguments must be KEY=VALUE, got '$kv'" >&2; exit 1 ;;
  esac
done
case "$PLAN" in 0|1) ;; *) echo "PLAN must be 0 or 1, got '$PLAN'" >&2; exit 1 ;; esac
BENCH_DIR=$D
# shellcheck source=benchmarks/lib/profile.sh
source "$D/lib/profile.sh"
if [ -n "$PROFILE" ]; then
  load_profile validate "$PROFILE" || exit 1
fi
[[ $ROUNDS =~ ^[1-9][0-9]*$ ]] || { echo "ROUNDS must be a positive integer >= 1, got '$ROUNDS'" >&2; exit 1; }
[ -n "$COMPARE_VAR" ] || case $P in raw-block|xfs) COMPARE_VAR=STORAGE_CLASS ;; nfs) COMPARE_VAR=NFS_SERVER ;; s3) COMPARE_VAR=S3_ENDPOINT ;; esac
[ -n "$TARGETS" ] || { echo "set TARGETS=\"<label>=<$COMPARE_VAR> <label>=<$COMPARE_VAR>\"" >&2; exit 1; }
for kv in ${args[@]+"${args[@]}"}; do [[ $kv == PODS=* ]] && HAVE_PODS=1; done
[ -n "${HAVE_PODS:-}" ] || args+=(PODS=auto)
: "${NAMESPACE:=elbencho-bench}"; : "${RESULTS_DIR:=$D/results}"
for kv in ${args[@]+"${args[@]}"}; do case $kv in NAMESPACE=*) NAMESPACE=${kv#*=} ;; RESULTS_DIR=*) RESULTS_DIR=${kv#*=} ;; esac; done
case $P in raw-block) PS=blk ;; *) PS=$P ;; esac
labels=(); for t in $TARGETS; do
  l=${t%%=*}; [[ $l =~ ^[A-Za-z0-9]+$ ]] && [ "$t" != "$l" ] || { echo "bad TARGETS entry '$t' (want <label>=<value>)" >&2; exit 1; }
  labels+=("$l")
done
for l in "${labels[@]}"; do
  xv="CMP_ARGS_$l"
  for kv in ${!xv:-}; do
    if [[ $kv == PROFILE=* ]]; then
      load_profile validate "${kv#PROFILE=}" || exit 1
    fi
  done
done
rel_of() { local r; r=$(printf 'cmp-%s' "$1" | tr 'A-Z' 'a-z'); echo "$r-$PS $r-$PS-single"; }
scale_down() {   # all compare releases except the one of label $1
  if [ "$PLAN" = 1 ]; then
    echo "internal error: scale_down called during PLAN=1" >&2
    exit 1
  fi
  local l r
  for l in "${labels[@]}"; do
    [ "$l" = "${1:-}" ] && continue
    for r in $(rel_of "$l"); do
      kubectl -n "$NAMESPACE" scale statefulset,deployment -l "app.kubernetes.io/instance=$r" --replicas=0 >/dev/null 2>&1 || true
    done
  done
}
if [ "$PLAN" = 1 ]; then
  # shellcheck source=benchmarks/lib/plan.sh
  source "$D/lib/plan.sh"
  _PLAN_CMP_TF=$(mktemp)
  _PLAN_CMP_PREP=$(mktemp)
  trap 'rm -f "${_PLAN_CMP_TF:-}" "${_PLAN_CMP_PREP:-}"' EXIT
  export PLAN_SEEN_PREP="$_PLAN_CMP_PREP"
  echo "=== COMPARE PLAN: $P ($COMPARE_VAR, targets: $TARGETS, rounds: $ROUNDS, items: $ITEMS${PROFILE:+, profile: $PROFILE}) ==="
  plan_fail=0
  for t in $TARGETS; do
    l=${t%%=*}; v=${t#*=}
    if [ "${#labels[@]}" -gt 1 ]; then
      others=()
      for ol in "${labels[@]}"; do
        if [ "$ol" != "$l" ]; then others+=("$(rel_of "$ol")"); fi
      done
      echo
      echo "[plan] before target '$l': would scale down releases (${others[*]}) to 0 replicas in namespace $NAMESPACE"
    fi
    # shellcheck disable=SC2206
    xv="CMP_ARGS_$l"; ex=(${!xv:-})
    for it in $ITEMS; do
      tn=${it#max:}
      echo
      echo "================= PLAN: $l ($COMPARE_VAR=$v$([ "$ROUNDS" -gt 1 ] && echo ", round 1/$ROUNDS")): $([ "$it" = "$tn" ] && echo "test $tn" || echo "find-max on test $tn") ================="
      common=(${args[@]+"${args[@]}"} "$COMPARE_VAR=$v" "RELEASE_PREFIX=$(printf 'cmp-%s' "$l" | tr 'A-Z' 'a-z')" "SWEEP_TEST=$tn" "RESULTS_DIR=$RESULTS_DIR")
      run_args=(${common[@]+"${common[@]}"} ${ex[@]+"${ex[@]}"})
      if [ "$it" = "$tn" ]; then
        pods=auto; for kv in ${args[@]+"${args[@]}"}; do [[ $kv == PODS=* ]] && pods=${kv#PODS=}; done
        one=(); for kv in ${run_args[@]+"${run_args[@]}"}; do [[ $kv == SWEEP_[A-Z]*=* && $kv != SWEEP_TAG=* && $kv != SWEEP_TEST=* ]] || one+=("$kv"); done
        if ! env PLAN=1 PLAN_CHILD=1 PLAN_TIME_FILE="$_PLAN_CMP_TF" "$D/lib/run.sh" "$P" 12 ${one[@]+"${one[@]}"} "SWEEP_PODS=$pods"; then
          plan_fail=$((plan_fail + 1))
        fi
      else
        if ! env PLAN=1 PLAN_CHILD=1 PLAN_TIME_FILE="$_PLAN_CMP_TF" "$D/lib/run.sh" "$P" 17 ${run_args[@]+"${run_args[@]}"}; then
          plan_fail=$((plan_fail + 1))
        fi
      fi
    done
  done
  if [ "$ROUNDS" -gt 1 ]; then
    echo
    echo "... plus $((ROUNDS - 1)) more interleaved round(s) of the same targets and items (prepared datasets reused; PREPARE=always becomes PREPARE=auto)"
  fi
  echo "[plan] after comparison: would scale down all compare releases to 0 replicas in namespace $NAMESPACE"
  IFS='|' read -r pmin pmax mmin mmax put mut <<< "$(plan_sum_file "$_PLAN_CMP_TF")"
  tot_mmin=$(( ROUNDS * mmin )); tot_mmax=$(( ROUNDS * mmax ))
  tut=$(plan_merge_csv "$put" "$mut")
  echo
  echo "Estimated compare total time: $(plan_fmt_est $((pmin + tot_mmin)) $((pmax + tot_mmax)) "$tut")"
  echo "PLAN=1: plan only, nothing was run."
  if [ "$plan_fail" -gt 0 ]; then
    echo "FAILED plan for $plan_fail item(s)" >&2
    exit 1
  fi
  exit 0
fi
ID=compare-$(date +%Y%m%d-%H%M%S)
mkdir -p "$RESULTS_DIR"; OUT="$RESULTS_DIR/$ID.tsv"; : > "$OUT"
for round in $(seq 1 "$ROUNDS"); do
  for t in $TARGETS; do
    l=${t%%=*}; v=${t#*=}
    scale_down "$l"
    # shellcheck disable=SC2206
    xv="CMP_ARGS_$l"; ex=(${!xv:-})
    for it in $ITEMS; do
      tn=${it#max:}
      if [ "$ROUNDS" -gt 1 ]; then
        tag="$ID-r$round-$l-${it/:/-}"
        rnote=", round $round/$ROUNDS"
      else
        tag="$ID-$l-${it/:/-}"
        rnote=""
      fi
      echo; echo "================= $l ($COMPARE_VAR=$v$rnote): $([ "$it" = "$tn" ] && echo "test $tn" || echo "find-max on test $tn") ================="
      common=(${args[@]+"${args[@]}"} "$COMPARE_VAR=$v" "RELEASE_PREFIX=$(printf 'cmp-%s' "$l" | tr 'A-Z' 'a-z')" "SWEEP_TAG=$tag" "SWEEP_TEST=$tn" "RESULTS_DIR=$RESULTS_DIR")
      run_args=(${common[@]+"${common[@]}"} ${ex[@]+"${ex[@]}"})
      if [ "$round" -gt 1 ]; then
        # Reuse the prepared dataset on rounds 2..N even when PREPARE=always was given (matches run.sh child_next).
        adj=()
        for kv in ${run_args[@]+"${run_args[@]}"}; do
          if [ "$kv" = "PREPARE=always" ]; then adj+=(PREPARE=auto); else adj+=("$kv"); fi
        done
        run_args=(${adj[@]+"${adj[@]}"})
      fi
      if [ "$it" = "$tn" ]; then
        pods=auto; for kv in ${args[@]+"${args[@]}"}; do [[ $kv == PODS=* ]] && pods=${kv#PODS=}; done
        one=(); for kv in ${run_args[@]+"${run_args[@]}"}; do [[ $kv == SWEEP_[A-Z]*=* && $kv != SWEEP_TAG=* && $kv != SWEEP_TEST=* ]] || one+=("$kv"); done
        "$D/lib/run.sh" "$P" 12 ${one[@]+"${one[@]}"} "SWEEP_PODS=$pods" || echo "($l: test $tn failed)"   # one step: no ladder
      else
        "$D/lib/run.sh" "$P" 17 ${run_args[@]+"${run_args[@]}"} || echo "($l: find-max on $tn failed)"
      fi
      f=$({ ls -t "$RESULTS_DIR"/sweep-*-"$tag".tsv 2>/dev/null | head -1; } || true)
      m=2; case $tn in 03|04) m=3 ;; esac
      pfx=""; if [ "$ROUNDS" -gt 1 ]; then pfx="$round	"; fi
      # best step within the target; if none, the best step at all (marked with its verdict)
      if [ -n "$f" ]; then
        awk -F'\t' -v pfx="$pfx" -v it="$it" -v l="$l" -v m="$m" '$16==1 { ok=($15=="ok"||$15=="flat")
            if (ok && $m+0 >= bo) { bo=$m+0; lo=$0 } if ($m+0 >= ba) { ba=$m+0; la=$0 } }
          END { if (lo!="") { x=lo; v="ok" } else if (la!="") { x=la; split(la,q,"\t"); v=q[15] } else exit
                print pfx it "\t" l "\t" m "\t" v "\t" x }' "$f" >> "$OUT"
      fi
      if ! grep -q "^${pfx}${it}	${l}	" "$OUT"; then
        printf '%s%s\t%s\t%s\tfailed%s\n' "$pfx" "$it" "$l" "$m" "$(printf '\t-%.0s' $(seq 16))" >> "$OUT"
      fi
    done
  done
done
scale_down ""
{
  echo
  if [ "$ROUNDS" -eq 1 ]; then
    echo "COMPARISON ($P, $COMPARE_VAR): best result within the latency target per test (latencies in ms)"
    printf '%-8s %-12s %11s %9s %8s %8s %8s %8s %-14s %-14s %s\n' test system ops/s MiB/s rd_avg rd_p99 wr_avg wr_p99 pods/thr/qd verdict "vs ${labels[0]}"
    awk -F'\t' -v first="${labels[0]}" -v labs="${labels[*]}" '
      BEGIN { nl=split(labs, L, " ") }
      { k=$1; if (!(k in seen)) { seen[k]=1; ord[++n]=k } row[k, $2]=$0; if ($2==first) base[k]=$($3+4) }
      END { for (i=1;i<=n;i++) for (y=1;y<=nl;y++) { if (!((ord[i], L[y]) in row)) continue
              split(row[ord[i], L[y]], f, "\t"); b=base[ord[i]]; mv=f[f[3]+4]
              v=f[4]; if (v=="slo") v="OVER TARGET"; else if (v=="client") v="CLIENT-LIMITED"; else if (v=="net") v="NET-LIMITED"; else if (v=="failed") v="FAILED"
              rel=(f[2]==first || b+0==0) ? "-" : sprintf("%+.0f%%", 100*(mv-b)/b)
              printf "%-8s %-12s %11s %9s %8s %8s %8s %8s %-14s %-14s %s\n", f[1], f[2], f[6], f[7], f[10], f[11], f[8], f[9], f[13]"/"f[14]"/"f[15], v, rel } }' "$OUT"
    echo "(ops/s decides for IOPS tests, MiB/s for 03/04; 'vs' compares that number with the first system)"
  else
    echo "COMPARISON ($P, $COMPARE_VAR, $ROUNDS interleaved rounds): median across rounds per test (latencies in ms)"
    printf '%-8s %-12s %5s %11s %10s %6s %8s %8s %8s %8s %-14s %s\n' test system runs "ops/s(med)" "MiB/s(med)" "cov%" rd_avg rd_p99 wr_avg wr_p99 verdict "vs ${labels[0]}"
    awk -F'\t' -v first="${labels[0]}" -v labs="${labels[*]}" -v tot_r="$ROUNDS" '
      function isnum(x) { return (x ~ /^[0-9]+([.][0-9]+)?$/) }
      function push(a, cnt, k, v,   c) { if (!isnum(v)) return; c = ++cnt[k]; a[k, c] = v + 0 }
      function med(a, cnt, k,   n, i, j, t, x) {
        n = cnt[k] + 0; if (n == 0) return ""
        for (i = 1; i <= n; i++) x[i] = a[k, i]
        for (i = 2; i <= n; i++) { t = x[i]; for (j = i - 1; j >= 1 && x[j] > t; j--) x[j + 1] = x[j]; x[j + 1] = t }
        return (n % 2) ? x[(n + 1) / 2] : (x[n / 2] + x[n / 2 + 1]) / 2
      }
      function cov(a, cnt, k,   n, i, s, av, q) {
        n = cnt[k] + 0; if (n < 2) return -1
        for (i = 1; i <= n; i++) s += a[k, i]
        av = s / n; if (av <= 0) return -1
        for (i = 1; i <= n; i++) q += (a[k, i] - av) ^ 2
        return 100 * sqrt(q / (n - 1)) / av
      }
      function fmti(x) { return (x == "") ? "-" : sprintf("%.0f", x) }
      function fmtf(x) { return (x == "") ? "-" : sprintf("%.2f", x) }
      function vrank(v) { if (v == "client") return 4; if (v == "net") return 3; if (v == "slo") return 2; if (v == "ok") return 1; return 0 }
      BEGIN { nl = split(labs, L, " ") }
      {
        it = $2; sys = $3; m = $4 + 0; v = $5
        if (!(it in seen)) { seen[it] = 1; ord[++n] = it }
        k = it SUBSEP sys; present[k] = 1
        mv = $(m + 5)
        if (v != "failed" && isnum(mv)) {
          okn[k]++
          push(metric, nmetric, k, mv)
          push(ops, nops, k, $7)
          push(mibs, nmibs, k, $8)
          push(wa, nwa, k, $9)
          push(wp, nwp, k, $10)
          push(ra, nra, k, $11)
          push(rp, nrp, k, $12)
          if (vrank(v) > vrank(worst[k])) worst[k] = v
        }
      }
      END {
        for (i = 1; i <= n; i++) {
          it = ord[i]
          bk = it SUBSEP first
          bm = med(metric, nmetric, bk); bc = cov(metric, nmetric, bk)
          for (y = 1; y <= nl; y++) {
            sys = L[y]; k = it SUBSEP sys
            if (!present[k]) continue
            sm = med(metric, nmetric, k); sc = cov(metric, nmetric, k)
            v = worst[k]
            if (okn[k] + 0 == 0) v = "FAILED"
            else if (v == "slo") v = "OVER TARGET"
            else if (v == "client") v = "CLIENT-LIMITED"
            else if (v == "net") v = "NET-LIMITED"
            else v = "ok"
            if (sys == first || sm == "" || bm == "" || bm + 0 <= 0) {
              rel = "-"
            } else {
              diff = 100 * (sm - bm) / bm
              absd = (diff < 0) ? -diff : diff
              if (bc >= 0 && sc >= 0) {
                comb = sqrt(bc * bc + sc * sc)
                if (absd < comb) rel = sprintf("%+.1f%% (not significant, comb CoV %.1f%%)", diff, comb)
                else rel = sprintf("%+.1f%%", diff)
              } else {
                rel = sprintf("%+.1f%% (need >=2 rounds for CoV)", diff)
              }
            }
            printf "%-8s %-12s %5s %11s %10s %6s %8s %8s %8s %8s %-14s %s\n", \
              it, sys, (okn[k] + 0) "/" tot_r, fmti(med(ops, nops, k)), fmti(med(mibs, nmibs, k)), \
              (sc < 0 ? "-" : sprintf("%.1f", sc)), \
              fmtf(med(ra, nra, k)), fmtf(med(rp, nrp, k)), fmtf(med(wa, nwa, k)), fmtf(med(wp, nwp, k)), v, rel
          }
        }
      }' "$OUT"
    echo "(ops/s decides for IOPS tests, MiB/s for 03/04; cov% = sample std dev / mean of the deciding metric across rounds;"
    echo " combined CoV = sqrt(cov_A^2 + cov_B^2); difference smaller than combined CoV is marked 'not significant')"
  fi
} | tee "$RESULTS_DIR/$ID.txt"
echo "saved to: $RESULTS_DIR/$ID.txt"
