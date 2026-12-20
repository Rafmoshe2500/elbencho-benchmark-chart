# Result aggregation, latency targets/verdicts, steady-state/skew checks, and summary. Sourced by run.sh.

# Result groups of one run from summary.csv, one line per group (tab separated, "-" = no value):
#   1 group  2 ops/s  3 MiB/s  4 wr_avg_ms  5 wr_p99_ms  6 rd_avg_ms  7 rd_p99_ms  8 client_cpu_pct
#   9 pods  10 threads  11 iodepth  12 block  13 nconnect  14 dataset
# A group is a measured phase; the two halves of an S3 mix (mix-read + mix-write) are one group "mix".
# Reads and writes keep separate latencies, because they have separate targets.
#   15 ops_cov_pct (spread between repeats, "-" = one run)  16 runs  17 steady (ok | unsteady | -)  18 ops_min  19 ops_max
#   20 net_pct (busiest node, % of NET_GBPS, "-" = unknown)  21 net_gbps (busiest node)
# run_rows <run_dir>            one run
# run_rows repeat_id=<id>       all repeats of a test: median of every value over the runs (CPU: the highest)
run_rows() {
  [ -f "$RESULTS_DIR/summary.csv" ] || return 0
  local col=run_dir val=$1
  [[ $1 == repeat_id=* ]] && { col=repeat_id; val=${1#repeat_id=}; }
  awk -F, -v col="$col" -v val="$val" '
    function mx(a, k, v) { if (v != "" && (!(k in a) || v+0 > a[k]+0)) a[k]=v+0 }
    function med(a, g,   n, i, j, t, x) { n=0; for (i=1;i<=nr[g];i++) { k=g SUBSEP i; if (k in a) x[++n]=a[k]+0 }
      if (!n) return ""; for (i=2;i<=n;i++) { t=x[i]; for (j=i-1;j>=1 && x[j]>t;j--) x[j+1]=x[j]; x[j+1]=t }
      return (n%2) ? x[(n+1)/2] : (x[n/2]+x[n/2+1])/2 }
    function ms(v) { return (v=="") ? "-" : sprintf("%.2f", v/1000) }
    NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
    $(h[col])==val && $(h["phase"]) !~ /^(prepare|precond|mkbucket)/ {
      g=$(h["phase"]); mix=(g ~ /^mix-(read|write)(-[0-9A-Za-z.]+)?$/); if (mix) g="mix"
      if (!(g in nr)) { order[++n]=g; nr[g]=0 }
      d=$(h["run_dir"]); if (!((g, d) in ri)) { ri[g, d]=++nr[g]; if (mix) thr[g]=0 }
      k=g SUBSEP ri[g, d]
      ops[k]+=$(h["total_iops"]); mib[k]+=$(h["mib_s"])+$(h["read_mib_s"])
      op=$(h["operation"])
      if (op ~ /^(READ|STAT|LISTOBJ)/) { mx(ra, k, $(h["lat_avg_us"])); mx(rp, k, $(h["p99_us"])) }
      else { mx(wa, k, $(h["lat_avg_us"])); mx(wp, k, $(h["p99_us"]))
             mx(ra, k, $(h["read_lat_avg_us"])); mx(rp, k, $(h["read_p99_us"])) }   # rwmix: read half
      c=$(h["client_cpu_pct"]); if (c!="" && c+0>=cpu[g]+0) cpu[g]=c
      x=$(h["net_pct"]); if (x!="" && x!="-" && x+0>=net[g]+0) net[g]=x
      x=$(h["net_gbps_node"]); if (x!="" && x!="-" && x+0>=ngb[g]+0) ngb[g]=x
      s=$(h["steady"]); if (s=="unsteady") st[g]="unsteady"; else if (s=="ok" && st[g]=="") st[g]="ok"
      thr[g]=(mix ? thr[g]+$(h["threads"]) : $(h["threads"])); qd[g]=$(h["iodepth"]); bs[g]=$(h["block"])
      pods[g]=$(h["pods"]); nc[g]=$(h["nconnect"]); ds[g]=$(h["dataset_gib"])
    }
    END { for (i=1;i<=n;i++) { g=order[i]; m=med(ops, g); lo=""; hi=""; sum=0; sq=0
      for (j=1;j<=nr[g];j++) { v=ops[g SUBSEP j]+0; sum+=v; sq+=v*v; if (lo=="" || v<lo) lo=v; if (hi=="" || v>hi) hi=v }
      cv="-"; if (nr[g]>1 && sum>0) { av=sum/nr[g]; var=sq/nr[g]-av*av; if (var<0) var=0; cv=sprintf("%.1f", 100*sqrt(var*nr[g]/(nr[g]-1))/av) }
      printf "%s\t%.0f\t%.0f\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%.0f\t%.0f\t%s\t%s\n", g, m, med(mib, g), ms(med(wa,g)), ms(med(wp,g)), ms(med(ra,g)), ms(med(rp,g)),
        (cpu[g]==""?"-":cpu[g]), pods[g], thr[g], qd[g], bs[g], (nc[g]==""?"-":nc[g]), (ds[g]==""?"-":ds[g]"G"), cv, nr[g], (st[g]==""?"-":st[g]), lo, hi,
        (net[g]==""?"-":net[g]), (ngb[g]==""?"-":ngb[g]) } }' "$RESULTS_DIR/summary.csv"
}
# Latency targets of a test in ms: "rd_avg rd_p99 wr_avg wr_p99" ("-" = none), from LAT_READ / LAT_WRITE
# ("avg/p99", e.g. 2/5; "-/5" = only p99, "2" = only avg, empty = no target). Large-block tests (throughput 03/04
# and the 256k-1m mix 07) get TPUT_LAT_FACTOR x the targets: one 1 MiB IO takes longer than a 4k IO.
targets() {
  local f=1; case "$1" in 03|04|07) f=${TPUT_LAT_FACTOR:-1} ;; esac
  awk -v f="$f" -v r="${LAT_READ:-}" -v w="${LAT_WRITE:-}" '
    function t(v) { return (v=="" || v=="-") ? "-" : v*f }
    BEGIN { split(r, a, "/"); split(w, b, "/"); print t(a[1]), t(a[2]), t(b[1]), t(b[2]) }'
}
has_targets() { [ -n "${LAT_READ:-}${LAT_WRITE:-}" ]; }
# verdict <test> <wr_avg> <wr_p99> <rd_avg> <rd_p99> <client_cpu_pct>
#   client = the load generators were the limit, slo = a latency target was missed, ok
verdict() {   # ... [net_pct]: net = the client network was the limit
  # shellcheck disable=SC2046
  awk -v wa="$2" -v wp="$3" -v ra="$4" -v rp="$5" -v c="$6" -v nt="${7:-}" -v nm="${NET_MAX_PCT:-80}" -v cm="${CLIENT_CPU_MAX:-80}" -v t="$(targets "$1")" '
    function over(v, lim) { return (v!="-" && v!="" && lim!="-" && v+0 > lim+0) }
    BEGIN { split(t, m, " ")
    if (c!="-" && c!="" && c+0>=cm+0) print "client"
    else if (nt!="-" && nt!="" && nt+0>=nm+0) print "net"
    else if (over(ra,m[1]) || over(rp,m[2]) || over(wa,m[3]) || over(wp,m[4])) print "slo"
    else print "ok" }'
}
slo_text() {   # slo_text <test>
  has_targets || { echo "no latency target set (LAT_READ / LAT_WRITE = avg/p99 in ms)"; return; }
  # shellcheck disable=SC2046
  set -- $(targets "$1") "$1"
  local r="" w=""
  [ "$1" != - ] && r="avg <= $1"; [ "$2" != - ] && r="${r:+$r, }p99 <= $2"
  [ "$3" != - ] && w="avg <= $3"; [ "$4" != - ] && w="${w:+$w, }p99 <= $4"
  echo "read ${r:-no target}; write ${w:-no target} (ms)"
}

# ---------------------------------------------------------------- summary ---
# steady <phase>: from the live time series (<phase>.live, one aggregate row per LIVE_INT): "cov drift samples state"
#   cov   = standard deviation / mean of the per-interval rate (IOPS, or entries/s for metadata), in %
#   drift = (mean of the last third - mean of the first third) / mean, in % (negative = the rate fell)
#   state = ok | unsteady (cov > STEADY_COV or |drift| > STEADY_DRIFT) | - (fewer than 6 samples)
# The first and the last sample are partial intervals and left out.
steady() {
  local f="$RUN_DIR/$1.live"
  [ -s "$f" ] || { echo "- - 0 -"; return 0; }
  awk -F, -v cl="$STEADY_COV" -v dl="$STEADY_DRIFT" '
    NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
    $(h["Rank"])=="Total" { v=$(h["IOPS"])+0; if (v==0) v=$(h["Entries/s"])+0
      k=$(h["Phase"]) SUBSEP $(h["RuntimeMS"]); if (k!=pk) { pk=k; n++ } x[n]+=v   # rwmix: Write + Read rows of one interval = one sample
      if (!($(h["Phase"]) in ph)) { ph[$(h["Phase"])]=1; np++ } }
    END { if (np>1) { print "- - " n " -"; exit }   # several operations in one phase (metadata): no single rate
      if (n<8) { printf "- - %d -\n", (n>2?n-2:0); exit }
      m=0; for (i=2;i<n;i++) { y[++m]=x[i]; s+=x[i] } av=s/m
      if (av<=0) { print "- - " m " -"; exit }
      for (i=1;i<=m;i++) q+=(y[i]-av)^2; cv=100*sqrt(q/(m-1))/av
      t=int(m/3); for (i=1;i<=t;i++) { a+=y[i]; b+=y[m-t+i] } dr=100*(b-a)/t/av
      printf "%.1f %.1f %d %s\n", cv, dr, m, ((cv>cl || dr>dl || -dr>dl) ? "unsteady" : "ok") }' "$f"
}

# latency percentiles per operation from the human readable result file (<phase>.txt):
#   "OP=w50:w99:w999:r50:r99:r999;" - IO latency (per block / S3 request); operations without IO (metadata:
#   mkdir, stat, delete...) get their entry latency (per file / dir / object) instead
lat_pcts() {
  awk 'function p(s, q,   r) { r=" " q "%(<=|>)[0-9]+"; if (!match(s, r)) return ""; s=substr(s, RSTART, RLENGTH); sub(/.*(<=|>)/, "", s); return s }
    function put(k, s) { v[k]=p(s, "50") ":" p(s, "99") ":" p(s, "99.9") }
    /^[A-Z]/ { op=$1; if (!(op in seen)) { seen[op]=1; ops[++n]=op } }
    /lat % us/ { io=($0 ~ /IO /); rd=($0 ~ / rd /); k=op SUBSEP (io ? "io" : "ent") SUBSEP (rd ? "r" : "w"); put(k, $0) }
    END { for (i=1;i<=n;i++) { o=ops[i]; t=((o SUBSEP "io" SUBSEP "w") in v || (o SUBSEP "io" SUBSEP "r") in v) ? "io" : "ent"
      w=v[o SUBSEP t SUBSEP "w"]; r=v[o SUBSEP t SUBSEP "r"]; if (w=="") w="::"; if (r=="") r="::"
      printf "%s=%s:%s;", o, w, r } }' "$1" 2>/dev/null || true
}

net_of() { [ -s "$1" ] && awk '{ printf "%s,%s", (($6=="" || $6=="-") ? "" : $6), (($8=="" || $8=="-") ? "" : $8) }' "$1" || printf ","; }   # <phase>.cpu -> "net_gbps_node,net_pct"
cool_of() {
  if [ -s "$1" ]; then
    local v; v=$(tr -d '\r\n' < "$1")
    if [[ $v =~ ^[0-9]+$ ]]; then printf '%s' "$v"; return 0; fi
  fi
  printf '0'
}

# Per-operation min/max daemon IOPS from --svcminmax in <phase>.txt:
#   "OP=min:max:min_pod:max_pod;" (empty when absent, e.g. 1 daemon or metadata phases)
svc_minmax() {
  [ -s "$1" ] || return 0
  awk '
    function num(s, key) {
      if (!match(s, key "=[0-9]+([.][0-9]+)?")) return ""
      return substr(s, RSTART + length(key) + 1, RLENGTH - length(key) - 1)
    }
    function host(s, key,   r) {
      if (!match(s, key "=[0-9]+([.][0-9]+)? \\([^)]+\\)")) return ""
      r = substr(s, RSTART, RLENGTH)
      sub(/^[^(]*\(/, "", r); sub(/\)$/, "", r)
      sub(/:[0-9]+$/, "", r); sub(/\..*$/, "", r)
      return r
    }
    /^[A-Z]/ && $1 != "OPERATION" && $1 != "ISO" && $1 != "LABEL:" && $1 != "COMMAND" { op = $1 }
    /^[ \t]+Svc IOPS[ \t]*:/ {
      mn = num($0, "min"); mx = num($0, "max")
      if (op != "" && mn != "" && mx != "") {
        if (!(op in seen)) { seen[op] = 1; ops[++n] = op }
        v[op] = mn ":" mx ":" host($0, "min") ":" host($0, "max")
      }
    }
    END { for (i = 1; i <= n; i++) printf "%s=%s;", ops[i], v[ops[i]] }' "$1" 2>/dev/null || true
}

summarize() {
  local f out="$RUN_DIR/summary.txt" swarn="$RUN_DIR/.skew-warn"
  : > "$swarn"
  local hdr="date,protocol,test,layout,pods,nconnect,threads,iodepth,block,phase,operation,iops,read_iops,total_iops,mib_s,read_mib_s,lat_avg_us,read_lat_avg_us,p99_us,read_p99_us,elapsed_ms_last,dataset_gib,run_dir,sweep_id,client_cpu_pct,p50_us,read_p50_us,p999_us,read_p999_us,steady_cov_pct,steady_drift_pct,steady,repeat_id,warmup_s,write_mode,net_gbps_node,net_pct,cooldown_s,svc_iops_min,svc_iops_max,svc_skew_pct"
  if [ -f "$RESULTS_DIR/summary.csv" ] && [ "$(head -1 "$RESULTS_DIR/summary.csv")" != "$hdr" ]; then
    mv "$RESULTS_DIR/summary.csv" "$RESULTS_DIR/summary-old-$RUN_ID.csv"   # older column layout
  fi
  [ -f "$RESULTS_DIR/summary.csv" ] || echo "$hdr" > "$RESULTS_DIR/summary.csv"
  {
    printf '%-14s %-10s %12s %12s %12s %10s %10s %11s %11s %5s %7s %7s %6s\n' PHASE OP IOPS RD-IOPS TOTAL-IOPS MiB/s RD-MiB/s LAT-us RD-LAT-us CPU% COV% DRIFT% SKEW%
    for f in $(ls -tr "$RUN_DIR"/*.csv 2>/dev/null); do
      [ -e "$f" ] || continue
      local ph pcts st sm
      ph=$(basename "$f" .csv); pcts=$(lat_pcts "${f%.csv}.txt"); st=$(steady "$ph"); sm=$(svc_minmax "${f%.csv}.txt")
      awk -F, -v phase="$ph" -v sum="$RESULTS_DIR/summary.csv" -v swarn="$swarn" -v smax="$SKEW_MAX_PCT" -v sm="$sm" -v meta1="$RUN_ID,$PROTO,$TEST-$TNAME,$LAYOUT" -v def_pods="$PODS" -v meta2="${NCONNECT:-}" -v dir="$RUN_DIR" -v sw="${SWEEP_ID:-}" -v pcts="$pcts" -v st="$st" \
          -v tail="${REPEAT_ID:-},$([ -e "$RUN_DIR/.warm-$ph" ] && echo "$WARMUP" || echo 0),$WRITE_MODE,$(net_of "${f%.csv}.cpu"),$(cool_of "$RUN_DIR/.cool-$ph")" -v cpu="$(cut -d' ' -f3 "${f%.csv}.cpu" 2>/dev/null || true)" -v dsg="$(awk -v b="${DATASET_BYTES:-0}" 'BEGIN{ if (b>0) printf "%.1f", b/1073741824 }')" '
        BEGIN { n=split(pcts, a, ";"); for (i=1;i<=n;i++) if (split(a[i], kv, "=")==2) pc[kv[1]]=kv[2]
                m=split(sm, b, ";"); for (i=1;i<=m;i++) if (split(b[i], kv, "=")==2) sv[kv[1]]=kv[2]
                split(st, s, " "); if (s[1]=="-") s[1]=""; if (s[2]=="-") s[2]=""; if (s[4]=="-") s[4]="" }
        NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
        # [first] = all workers still running (stonewall). If that phase was too short to measure
        # (0 ms, elbencho prints a 1234567 placeholder) fall back to the [last] values.
        function g(k,  kk) { kk=k; if (fb && kk ~ /\[first\]$/) sub(/\[first\]$/,"[last]",kk); return (kk in h) ? $(h[kk]) : "" }
        $0 ~ /^[0-9]/ {
          fb=0; if ($(h["time ms [first]"])+0 == 0) fb=1
          op=g("operation"); iops=g("IOPS [first]"); if (iops=="") iops=g("entries/s [first]")
          if (op ~ /MKDIRS|DELDIRS|RMDIRS|STAT|DELFILES|RMFILES|LISTOBJ|MKBUCKETS/ || iops=="0") iops=g("entries/s [first]")
          r=g("rwmix read IOPS [first]"); if (r=="") r=g("rwmix read entries/s [first]")
          tot=iops+r
          la=g("IO lat us [avg]"); if (la=="") la=g("Ent lat us [avg]")
          lr=g("rwmix read IO lat us [avg]"); if (lr=="") lr=g("rwmix read Ent lat us [avg]")
          split(pc[op], q, ":")   # w50 w99 w999 r50 r99 r999
          smn=""; smx=""; spct=""; sdisp="-"
          if (op in sv) {
            split(sv[op], svf, ":")
            smn=svf[1]; smx=svf[2]; smnh=svf[3]; smxh=svf[4]
            if (smn+0 > 0) {
              ratio = 100 * (smx+0) / (smn+0)
              spct = sprintf("%.1f", ratio); sdisp = spct
              if (phase !~ /^(prepare|precond|mkbucket)/ && ratio > smax+0) {
                printf "daemon skew in %s (%s): min=%s (%s) max=%s (%s) IOPS, max/min=%s%% (limit SKEW_MAX_PCT=%s%%)\n", phase, op, smn, smnh, smx, smxh, spct, smax >> swarn
              }
            } else if (smx+0 > 0) {
              sdisp = "inf"
              if (phase !~ /^(prepare|precond|mkbucket)/) {
                printf "daemon skew in %s (%s): min=%s (%s) max=%s (%s) IOPS, max/min=inf (limit SKEW_MAX_PCT=%s%%)\n", phase, op, smn, smnh, smx, smxh, smax >> swarn
              }
            }
          }
          printf "%-14s %-10s %12s %12s %12s %10s %10s %11s %11s %5s %7s %7s %6s\n", phase, op, iops, (r==""?"-":r), tot, g("MiB/s [first]"), (r==""?"-":g("rwmix read MiB/s [first]")), la, lr, (cpu==""?"-":cpu), (s[1]==""?"-":s[1]), (s[2]==""?"-":s[2]), sdisp
          hp=g("hosts"); if (hp !~ /^[1-9][0-9]*$/) hp=def_pods
          printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n", meta1, hp, meta2, g("threads"), g("IO depth"), g("block size"), phase, op, iops, r, tot, g("MiB/s [first]"), (r==""?"":g("rwmix read MiB/s [first]")), la, lr, q[2], q[5], $(h["time ms [last]"]), dsg, dir, sw, cpu, q[1], q[4], q[3], q[6], s[1], s[2], s[4], tail, smn, smx, spct >> sum
        }' "$f"
    done
  } | tee "$out"
  local f2 pct=""
  for f2 in "$RUN_DIR"/*.txt; do
    [ -e "$f2" ] || continue
    case "$(basename "$f2")" in summary.txt|precond.txt) continue ;; esac
    pct+=$(awk -v p="$(basename "$f2" .txt)" '/^[A-Z]/{op=$1} /lat % us/{sub(/^ +/,""); printf "%-14s %-8s %s\n", p, op, $0}' "$f2")$'\n'
  done
  [ -n "${pct//[$'\n']/}" ] && { echo "--- latency percentiles (us) ---"; printf '%s' "$pct" | grep -v '^$'; } | tee -a "$out"
  if [ "$WRITE_MODE" = fresh ] && [ -f "$RUN_DIR/$TNAME.csv" ]; then   # a fresh write runs once, not in a loop
    awk -F, -v d="$DURATION" 'NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next } /^[0-9]/ { t=$(h["time ms [last]"])/1000
      if (t < 0.9*d) printf "NOTE: WRITE_MODE=fresh wrote the whole dataset in %.0f s (of DURATION=%s s): a larger DATASET_SIZE gives a longer, steadier measurement\n", t, d; exit }' "$RUN_DIR/$TNAME.csv" | tee -a "$out"
  fi
  local un
  un=$(for f in "$RUN_DIR"/*.live; do [ -e "$f" ] || continue; ph=$(basename "$f" .live); set -- $(steady "$ph"); if [ "$4" = unsteady ]; then echo "$ph (CoV $1%, drift $2%)"; fi; done)
  [ -z "$un" ] || { echo "UNSTEADY: the rate changed during: $(echo $un | sed 's/) /), /g'). The number is an average over a moving target:"
                    echo "          longer WARMUP / DURATION, or look at <phase>.live (one row per ${LIVE_INT} ms) for where it moved."; } | tee -a "$out"
  if [ -s "$swarn" ]; then
    local sl
    while IFS= read -r sl; do
      [ -n "$sl" ] || continue
      echo "SKEW:     $sl (check slow nodes, uneven placement, or noisy neighbours)" | tee -a "$out"
      warn "$sl"
    done < "$swarn"
  fi
  rm -f "$swarn"
  if [ -s "$RUN_DIR/.cooldowns" ]; then
    awk -F'\t' '{ printf "COOLDOWN  after %s before %s: %ss (%s)\n", $1, $2, $3, $4 }' "$RUN_DIR/.cooldowns" | tee -a "$out"
  fi
  return 0
}

finish() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: finish called during PLAN=1"; fi
  fetch
  remote_cleanup
  s3_secret_verify
  echo
  log "RESULTS  $PROTO / $TEST-$TNAME  (pods=$PODS layout=$LAYOUT)"
  summarize
  if declare -F post_summary >/dev/null; then post_summary | tee -a "$RUN_DIR/summary.txt"; fi
  if has_targets && [ "$LAT" = 1 ]; then
    local g ops mibs wa wp ra rp cpu rest v
    while IFS=$'\t' read -r g ops mibs wa wp ra rp cpu rest; do
      [ -n "$g" ] || continue
      case "$(verdict "$TEST" "$wa" "$wp" "$ra" "$rp" "$cpu" "$(cut -f12 <<< "$rest")")" in
        ok)     v="within the target" ;;
        slo)    v="OVER the target" ;;
        client) v="CLIENT-LIMITED (daemon CPU ${cpu}%): not a storage result" ;;
        net)    v="NET-LIMITED (a load generator node used ${NET_MAX_PCT}% or more of NET_GBPS=${NET_GBPS} Gbit/s): not a storage result" ;;
      esac
      printf 'TARGET %-14s read avg %s / p99 %s ms, write avg %s / p99 %s ms  ->  %s  (%s)\n' "$g" "$ra" "$rp" "$wa" "$wp" "$v" "$(slo_text "$TEST")"
    done <<< "$(run_rows "$RUN_DIR")" | tee -a "$RUN_DIR/summary.txt"
  fi
  local cover=""
  if declare -F cover_check >/dev/null; then cover=$(cover_check); fi
  if [ -n "$cover" ]; then printf '%s\n' "$cover" | tee -a "$RUN_DIR/summary.txt"; fi
  echo
  final_report "$cover"
  log "saved to: $RUN_DIR"
  if [ "$KEEP" != 1 ]; then
    log "KEEP=0: removing deployment $REL"
    "$BENCH_DIR/cleanup.sh" "$PROTO" "RELEASES=$REL" >/dev/null
  fi
}
