# Final report: one table at the end of every run - the measured numbers of every phase, every quality check
# with a status, and one verdict line. Written to <run dir>/report.txt (plain text) and printed to the console
# (status words coloured on a terminal; NO_COLOR=1 turns the colours off). Sourced by run.sh.
#
#   final_report <cover_check output>

# report_checks: one line per check, tab separated: status (OK | WARN | FAIL | --), name, detail.
# Reads this run's rows of summary.csv and the run_rows groups (latency verdicts).
report_checks() {
  local cover=$1 groups g ops mibs wa wp ra rp cpu rest slo worst="" detail="" tg
  groups=$(run_rows "$RUN_DIR")
  # latency target: the target alone (client / network are separate checks below)
  if has_targets && [ "$LAT" = 1 ]; then
    tg=$(slo_text "$TEST")
    while IFS=$'\t' read -r g ops mibs wa wp ra rp cpu rest; do
      [ -n "$g" ] || continue
      slo=$(verdict "$TEST" "$wa" "$wp" "$ra" "$rp" "-" "")
      local lat=""
      [ "$ra" != - ] && lat="read avg $ra / p99 $rp ms"
      [ "$wa" != - ] && lat="${lat:+$lat, }write avg $wa / p99 $wp ms"
      if [ "$slo" = slo ]; then worst=FAIL; detail="${detail:+$detail; }$g: $lat"
      elif [ -z "$worst" ]; then worst=OK; detail="${detail:+$detail; }$g: $lat"
      else detail="${detail:+$detail; }$g: $lat"; fi
    done <<< "$groups"
    if [ -n "$worst" ]; then printf '%s\tlatency target\t%s  (target: %s)\n' "$worst" "$detail" "$tg"; fi
  else
    printf -- '--\tlatency target\tnot set (LAT_READ / LAT_WRITE = avg/p99 ms)\n'
  fi
  # the per-phase checks come from summary.csv
  awk -F, -v dir="$RUN_DIR" -v sk="$SKEW_MAX_PCT" -v cm="$CLIENT_CPU_MAX" -v nm="$NET_MAX_PCT" -v nic="${NET_GBPS:-}" \
      -v scov="$STEADY_COV" -v sdr="$STEADY_DRIFT" -v want="$READ_PCT" -v fam="$FAMILY" '
    function th(v,   s) { if (v=="") return "-"; v=sprintf("%.0f", v); s=""
      while (length(v) > 3) { s="," substr(v, length(v)-2) s; v=substr(v, 1, length(v)-3) } return v s }
    NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
    $(h["run_dir"])!=dir || $(h["phase"]) ~ /^(prepare|precond|mkbucket)/ { next }
    { ph=$(h["phase"])
      s=$(h["steady"]); if (s=="ok") sok++; else if (s=="unsteady") { sun++; su=su (su==""?"":"; ") ph " CoV " $(h["steady_cov_pct"]) "%, drift " $(h["steady_drift_pct"]) "%" }
      x=$(h["svc_skew_pct"]); if (x!="" && x+0>skv) { skv=x+0; skp=ph; skmin=$(h["svc_iops_min"]); skmax=$(h["svc_iops_max"]) }
      c=$(h["client_cpu_pct"]); if (c!="" && c+0>=cpu+0) { cpu=c; cpp=ph }
      n=$(h["net_gbps_node"]); if (n!="" && n+0>=ng+0) { ng=n; np=$(h["net_pct"]) }
      # mixes: the real share of read requests (file / block: --rwmixpct; S3: two runs, mix-read + mix-write)
      if ($(h["read_iops"])!="") { rr+=$(h["read_iops"]); ww+=$(h["iops"]) }
      else if (ph ~ /^mix-read(-|$)/) rr+=$(h["total_iops"]); else if (ph ~ /^mix-write(-|$)/) ww+=$(h["total_iops"]) }
    END {
      if (sun) printf "WARN\tsteady state\t%s  (limits: CoV %s%%, drift %s%%)\n", su, scov, sdr
      else if (sok) printf "OK\tsteady state\tthe rate stayed level in every phase\n"
      else printf "--\tsteady state\ttoo few samples (short phase)\n"
      if (skv>0) printf "%s\tdaemon skew\tfastest pod %.1fx the slowest (%s: %s vs %s IOPS)  (limit %.2fx)\n", (skv>sk ? "WARN" : "OK"), skv/100, skp, th(skmax), th(skmin), sk/100
      else printf "--\tdaemon skew\tone daemon or no per-daemon numbers\n"
      if (cpu!="") printf "%s\tclient CPU\tbusiest pod %s%% of its CPU  (limit %s%%)\n", (cpu+0>=cm+0 ? "FAIL" : "OK"), cpu, cm
      else printf "--\tclient CPU\tnot sampled (CLIENT_CPU=0)\n"
      if (np!="" && nic!="") printf "%s\tclient network\tbusiest node %s Gbit/s = %s%% of NET_GBPS=%s  (limit %s%%)\n", (np+0>=nm+0 ? "FAIL" : "OK"), ng, np, nic, nm
      else if (ng!="") printf "--\tclient network\tbusiest node %s Gbit/s (set NET_GBPS=<NIC Gbit/s> to check the limit)\n", ng
      else printf "--\tclient network\tnot measured\n"
      if (rr+ww>0) { sh=100*rr/(rr+ww); d=sh-want; if (d<0) d=-d
        printf "%s\tmix ratio\treads are %.1f%% of the requests, writes %.1f%% (READ_PCT=%s)%s\n",(d>5 ? "WARN" : "OK"), sh, 100-sh, want,
          (d>5 && fam=="s3" ? " - S3 splits the threads, not the requests: the NOTE above gives the READ_PCT for the wanted mix" : "") } }' "$RESULTS_DIR/summary.csv"
  # dataset: how often the IOPS tests go through it, and the storage cache
  if [ -n "$cover" ]; then
    local cw cs
    cw=$(grep '^WARNING' <<< "$cover" | sed 's/^WARNING: //' || true)
    cs=$(grep '^DATASET' <<< "$cover" | sed 's/^DATASET *//' || true)
    if [ -n "$cw" ]; then printf 'WARN\tdataset reuse\t%s\n' "$cw"; else printf 'OK\tdataset reuse\t%s\n' "$cs"; fi
  fi
  if [ "${DATASET_BYTES:-0}" -gt 0 ] 2>/dev/null; then
    if [ -n "$STORAGE_CACHE" ]; then
      local r; r=$(awk -v d="$DATASET_BYTES" -v c="$(to_bytes "$STORAGE_CACHE")" 'BEGIN{ printf "%.1f", d/c }')
      if awk -v r="$r" -v f="$CACHE_FACTOR" 'BEGIN{ exit !(r < f) }'; then
        printf 'WARN\tstorage cache\tdataset %s = %sx STORAGE_CACHE=%s (wanted >= %sx): partly a cache result\n' "$(hr "$DATASET_BYTES")" "$r" "$STORAGE_CACHE" "$CACHE_FACTOR"
      else
        printf 'OK\tstorage cache\tdataset %s = %sx STORAGE_CACHE=%s\n' "$(hr "$DATASET_BYTES")" "$r" "$STORAGE_CACHE"
      fi
    elif [[ $TEST =~ ^(02|04|05|06|07|08|14|16)$ ]]; then
      printf 'WARN\tstorage cache\tunknown - set STORAGE_CACHE=<size> to know if the reads came from cache (dataset %s)\n' "$(hr "$DATASET_BYTES")"
    fi
  fi
  return 0
}

final_report() {
  local cover=${1:-} checks out="$RUN_DIR/report.txt"
  [ -f "$RESULTS_DIR/summary.csv" ] || return 0
  checks=$(report_checks "$cover")
  awk -F, -v dir="$RUN_DIR" -v proto="$PROTO" -v test="$TEST-$TNAME" -v rid="$RUN_ID" -v dur="$DURATION" \
      -v layout="$LAYOUT" -v checks="$checks" -v prof="${PROFILE:-}" -v rel="${RUN_DIR#"$BENCH_DIR"/}" '
    function th(v,   s, neg) { if (v=="" || v=="-") return "-"; v=sprintf("%.0f", v); neg=(v<0); if (neg) v=-v; s=""
      while (length(v) > 3) { s="," substr(v, length(v)-2) s; v=substr(v, 1, length(v)-3) } return (neg?"-":"") v s }
    function ms(v) { return (v=="" || v=="-") ? "-" : sprintf("%.2f", v/1000) }
    function hb(b) { if (b=="" || b!~/^[0-9]+$/) return b; if (b%1048576==0) return (b/1048576) "m"; if (b%1024==0) return (b/1024) "k"; return b }
    function line(c) { s=""; for (i=0;i<W;i++) s=s c; print s }
    function row(p, o, io, mb, a, p50, p99, p999, st, sk) {
      s=sprintf("  %-17s %-8s %12s %9s %9s %9s %9s %9s  %-8s %6s", p, o, io, mb, a, p50, p99, p999, st, sk)
      sub(/ +$/, "", s); print s }
    BEGIN { W=104 }
    NR==1 { for (i=1;i<=NF;i++) h[$i]=i; next }
    $(h["run_dir"])!=dir || $(h["phase"]) ~ /^(prepare|precond|mkbucket)/ { next }
    { n++; P[n]=$0
      if (pods=="") { pods=$(h["pods"]); thr=$(h["threads"]); qd=$(h["iodepth"]); bs=$(h["block"]); ds=$(h["dataset_gib"]); wu=$(h["warmup_s"]); nc=$(h["nconnect"]); wm=$(h["write_mode"]) } }
    END {
      if (!n) exit
      line("=")
      printf "  RESULT  %s / %s    run %s%s\n", proto, test, rid, (prof!="" ? "    profile " prof : "")
      printf "  setup   %s pod(s) x %s thread(s) x iodepth %s, block %s, %s layout%s%s, %s s measured%s\n", pods, thr, qd, hb(bs), layout,
        (nc!="" ? ", nconnect " nc : ""), (ds!="" ? ", dataset " (ds+0 >= 1 ? ds " GiB" : sprintf("%.0f MiB", ds*1024)) : ""), dur, (wu+0>0 ? " after " wu " s warmup" : "")
      line("-")
      row("PHASE", "OP", "OPS/s", "MiB/s", "AVG ms", "P50 ms", "P99 ms", "P99.9 ms", "STEADY", "SKEW")
      line("-")
      for (k=1;k<=n;k++) { split(P[k], f, ",")
        ph=f[h["phase"]]; op=f[h["operation"]]; st=f[h["steady"]]; st=(st=="ok" ? "yes" : (st=="unsteady" ? "NO" : "-"))
        sk=f[h["svc_skew_pct"]]; sk=(sk=="" ? "-" : sprintf("%.1fx", sk/100))
        if (f[h["read_iops"]]!="") {   # rwmix: one row per half, then the total
          row(ph, "write", th(f[h["iops"]]), th(f[h["mib_s"]]), ms(f[h["lat_avg_us"]]), ms(f[h["p50_us"]]), ms(f[h["p99_us"]]), ms(f[h["p999_us"]]), st, sk)
          row("", "read", th(f[h["read_iops"]]), th(f[h["read_mib_s"]]), ms(f[h["read_lat_avg_us"]]), ms(f[h["read_p50_us"]]), ms(f[h["read_p99_us"]]), ms(f[h["read_p999_us"]]), "", "")
          row("", "total", th(f[h["total_iops"]]), th(f[h["mib_s"]]+f[h["read_mib_s"]]), "", "", "", "", "", "")
        } else
          row(ph, tolower(op), th(f[h["total_iops"]]), th(f[h["mib_s"]]), ms(f[h["lat_avg_us"]]), ms(f[h["p50_us"]]), ms(f[h["p99_us"]]), ms(f[h["p999_us"]]), st, sk)
      }
      line("-")
      print "  CHECKS"
      m=split(checks, C, "\n"); fail=0; warn=0; caution=""
      for (k=1;k<=m;k++) { if (split(C[k], c, "\t") < 3) continue
        tag=(c[1]=="OK" ? "[ OK ]" : (c[1]=="WARN" ? "[WARN]" : (c[1]=="FAIL" ? "[FAIL]" : "[ -- ]")))
        printf "  %s %-15s %s\n", tag, c[2], c[3]
        if (c[1]=="FAIL") { fail++; fl[c[2]]=1 }
        if (c[1]=="WARN") { warn++; caution=caution (caution=="" ? "" : ", ") c[2] } }
      line("-")
      if (fl["client CPU"])          v="CLIENT-LIMITED - the load generators were the limit, not a storage result"
      else if (fl["client network"]) v="NET-LIMITED - the client network was the limit, not a storage result"
      else if (fl["latency target"]) v="OVER THE LATENCY TARGET"
      else if (index(checks, "OK\tlatency target")) v="WITHIN THE LATENCY TARGET"
      else v="MEASURED (no latency target set)"
      printf "  VERDICT  %s\n", v
      if (caution!="") printf "           caution: %s - see CHECKS\n", caution
      printf "  files    %s  (report.txt summary.txt env.json commands.sh)\n", rel
      line("=") }' "$RESULTS_DIR/summary.csv" > "$out"
  [ -s "$out" ] || return 0
  # the steps of a sweep / latency curve (12, 17, 19) have their own table at the end: the file only
  if [ -n "${SWEEP_ID:-}" ]; then return 0; fi
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    sed -e $'s/\\[ OK \\]/\033[1;32m[ OK ]\033[0m/; s/\\[WARN\\]/\033[1;33m[WARN]\033[0m/; s/\\[FAIL\\]/\033[1;31m[FAIL]\033[0m/' \
        -e $'s/^\\(  VERDICT  \\)\\(.*\\)$/\\1\033[1m\\2\033[0m/' "$out"
  else
    cat "$out"
  fi
  return 0
}
