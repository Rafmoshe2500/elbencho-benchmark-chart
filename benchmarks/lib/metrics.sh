# Daemon cgroup CPU and pod/node network measurement. Sourced by run.sh.

# ------------------------------------------------ CPU used by the daemons ----
# A saturated load generator looks exactly like slow storage: the result stops growing and the measured
# latency rises. So the CPU time every daemon container used during a measured phase is read from its cgroup
# counters (v2: cpu.stat, v1: cpuacct.usage) and compared with what the pod may use (CPU request, else the
# cores of its node). The same holds for the network: the bytes every pod sent and received (/proc/net/dev of
# the pod, all interfaces but lo) are summed per node and compared with NET_GBPS (the node NIC).
# Output per sample: usage_usec throttled_usec now_ns cores rx_bytes tx_bytes
CPU_PROBE='u=; t=0; s=/sys/fs/cgroup/cpu.stat
if grep -q usage_usec $s 2>/dev/null; then u=$(awk "/^usage_usec/{print \$2}" $s); t=$(awk "/^throttled_usec/{print \$2}" $s)
else for f in /sys/fs/cgroup/cpuacct/cpuacct.usage /sys/fs/cgroup/cpu,cpuacct/cpuacct.usage; do [ -r $f ] && { u=$(($(cat $f)/1000)); break; }; done; fi
n=$(awk "NR > 2 { sub(/^ */, \"\"); split(\$0, a, /[: ]+/); if (a[1] != \"lo\") { r += a[2]; x += a[10] } } END { printf \"%.0f %.0f\", r, x }" /proc/net/dev 2>/dev/null)
[ -n "$u" ] && echo "$u ${t:-0} $(date +%s%N) $(nproc) ${n:-- -}"'
cpu_sample() {   # cpu_sample <outfile> <container>...   (waits only for its own kubectl calls, 16 at a time)
  local out=$1 i c idx pids=() p npods=${CPU_POD_LIMIT:-$PODS}; shift
  : > "$out"
  idx=$(seq 0 $((npods - 1)))
  if [ "$npods" -gt "$CPU_SAMPLE_PODS" ]; then idx=$(awk -v p="$npods" -v k="$CPU_SAMPLE_PODS" 'BEGIN { for (j = 0; j < k; j++) print int(j * p / k) }'); fi
  for i in $idx; do
    for c in "$@"; do
      { r=$($K exec "$FULL-$i" -c "$c" -- sh -c "$CPU_PROBE" 2>/dev/null) && [ -n "$r" ] && echo "$i $c $r" >> "$out"; } &
      pids+=($!)
      if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
    done
  done
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  return 0
}
# Node network, from the kubelet stats API (kubectl get --raw, needs get on nodes/proxy). The pod counters above do
# not see traffic the node kernel makes for the pod: NFS mounts, iSCSI / NVMe-oF / Ceph RBD volumes. The node
# counters see every interface of the node (also traffic of other workloads); NET_IFACE picks one (e.g. the storage
# NIC), otherwise the busiest interface of every node counts. No access / no stats: no lines -> pod counters.
# Output, one line per node and interface: node epoch_s interface rx_bytes tx_bytes
node_net_sample() {   # node_net_sample <outfile> <node>...
  local out=$1 n pids=() p; shift
  : > "$out"
  for n in "$@"; do
    { $K get --request-timeout=15s --raw "/api/v1/nodes/$n/proxy/stats/summary" 2>/dev/null | tr -d ' \t\r\n' \
        | awk -v n="$n" '
          function val(o, key,   r) { if (!match(o, "\"" key "\":(\"[^\"]*\"|[0-9]+)")) return ""
            r=substr(o, RSTART + length(key) + 3, RLENGTH - length(key) - 3); gsub(/"/, "", r); return r }
          { i=index($0, "\"pods\":["); if (i) $0=substr($0, 1, i)            # the node part only
            j=index($0, "\"network\":{"); if (!j) exit; s=substr($0, j + 11)
            k=index(s, "]}"); if (k) s=substr(s, 1, k)
            ts=val(s, "time"); if (ts=="") exit
            if (match(s, /"interfaces":\[/)) { rest=substr(s, RSTART + RLENGTH)
              while (match(rest, /\{[^}]*\}/)) { o=substr(rest, RSTART, RLENGTH); rest=substr(rest, RSTART + RLENGTH)
                nm=val(o, "name"); rx=val(o, "rxBytes"); tx=val(o, "txBytes")
                if (nm != "" && rx != "" && tx != "") { print n, ts, nm, rx, tx; c++ } } }
            if (!c) { rx=val(s, "rxBytes"); tx=val(s, "txBytes"); nm=val(s, "name"); if (rx != "" && tx != "") print n, ts, (nm=="" ? "default" : nm), rx, tx } }' \
        | while read -r node ts nm rx tx; do e=$(date -u -d "$ts" +%s 2>/dev/null) || continue; echo "$node $e $nm $rx $tx"; done >> "$out"; } &
    pids+=($!)
    if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
  done
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  return 0
}
daemon_nodes() { { $K get pods -l "app.kubernetes.io/instance=$REL" --no-headers -o 'custom-columns=N:.metadata.name,H:.spec.nodeName' 2>/dev/null \
                   | awk -v f="$FULL-" 'index($1, f) == 1 && substr($1, length(f) + 1) ~ /^[0-9]+$/ { print $2 }' | sort -u; } || true; }
CPU_CONTAINERS=""
cpu_begin() {   # cpu_begin <container>...
  [ "$CLIENT_CPU" = 1 ] || return 0
  CPU_CONTAINERS="$*"
  local np
  # shellcheck disable=SC2046
  node_net_sample "$RUN_DIR/.net0" $(daemon_nodes) & np=$!
  # shellcheck disable=SC2086
  cpu_sample "$RUN_DIR/.cpu0" $CPU_CONTAINERS
  wait "$np" || true
}
# cpu_end <phase>... -> <phase>.cpu:
#   avg_cores busiest_cores busiest_pct throttled_pct available_cores net_node_gbps net_total_gbps net_pct
#   net_node_gbps = the busiest node (both directions counted separately: the larger one),
#   net_pct = that in % of NET_GBPS ("-" without NET_GBPS)
cpu_end() {
  [ "$CLIENT_CPU" = 1 ] && [ -s "$RUN_DIR/.cpu0" ] || return 0
  local st ph map nn netsrc=pods np=""
  if [ -s "$RUN_DIR/.net0" ]; then
    # shellcheck disable=SC2046
    node_net_sample "$RUN_DIR/.net1" $(awk '{ print $1 }' "$RUN_DIR/.net0" | sort -u) & np=$!
  fi
  # shellcheck disable=SC2086
  cpu_sample "$RUN_DIR/.cpu1" $CPU_CONTAINERS
  [ -z "$np" ] || wait "$np" || true
  map=$({ $K get pods -l "app.kubernetes.io/instance=$REL" --no-headers -o 'custom-columns=N:.metadata.name,H:.spec.nodeName' 2>/dev/null \
        | awk -v f="$FULL-" 'index($1, f) == 1 { i = substr($1, length(f) + 1); if (i ~ /^[0-9]+$/) printf "%s=%s ", i, $2 }'; } || true)
  # CPU_SKIP_S: seconds of the window in which the daemons only waited (common start of eb_pair)
  st=$(awk -v req="$([ -n "$CPU" ] && to_milli "$CPU" || echo 0)" -v skip="${CPU_SKIP_S:-0}" -v map="$map" -v nic="${NET_GBPS:-}" '
    BEGIN { n=split(map, m, " "); for (i=1;i<=n;i++) { split(m[i], kv, "="); node[kv[1]]=kv[2] } }
    FNR==NR { k=$1" "$2; u[k]=$3; t[k]=$4; ns[k]=$5; rx[k]=$7; tx[k]=$8; next }
    ($1" "$2) in u { k=$1" "$2; dt=($5-ns[k])/1e9-skip; if (dt<=0) next
      cores[$1]+=($3-u[k])/1e6/dt; thr+=($4-t[k])/1e6; wall+=dt; np[$1]=$6; seen=1
      # the network belongs to the pod (all its containers share it): count it once per pod
      if (!($1 in netdone) && $7 != "-" && rx[k] != "-") { netdone[$1]=1; w=dt; if (w>0) {
        r=$7-rx[k]; x=$8-tx[k]; if (r<0) r=0; if (x<0) x=0
        h=(($1 in node) ? node[$1] : "pod" $1); nrx[h]+=r*8/w/1e9; ntx[h]+=x*8/w/1e9; netseen=1 } } }
    END { if (!seen) exit
      for (p in cores) { n++; sum+=cores[p]; if (cores[p]>=max) { max=cores[p]; av=(req>0 ? req/1000 : np[p]) } }
      nm="-"; ntot="-"; npct="-"
      if (netseen) { nm=0; ntot=0; for (h in nrx) { v=(nrx[h]>ntx[h] ? nrx[h] : ntx[h]); if (v>nm) nm=v; ntot+=nrx[h]+ntx[h] }
        if (nic+0 > 0) npct=sprintf("%.0f", 100*nm/nic); nm=sprintf("%.2f", nm); ntot=sprintf("%.2f", ntot) }
      printf "%.1f %.1f %.0f %.0f %.1f %s %s %s\n", sum/n, max, (av>0 ? 100*max/av : 0), (wall>0 ? 100*thr/wall : 0), av, nm, ntot, npct }' "$RUN_DIR/.cpu0" "$RUN_DIR/.cpu1")
  # Node counters (kubelet stats, refreshed every ~10-15 s: the window is that of the two stats samples) are used
  # only when EVERY node has a newer second sample; otherwise (a short phase) the pod counters stay. Per node: the
  # busiest interface (or NET_IFACE). The larger of node and pod numbers is kept (a node NIC can not move less
  # than its pods did - a smaller number means the wrong interface was picked).
  if [ -s "$RUN_DIR/.net0" ] && [ -s "$RUN_DIR/.net1" ] && [ -n "$st" ]; then
    nn=$(awk -v nic="${NET_GBPS:-}" -v ifc="$NET_IFACE" -v skip="${CPU_SKIP_S:-0}" '
      FNR==NR { if (ifc != "" && $3 != ifc) next; k=$1" "$3; e[k]=$2; rx[k]=$4; tx[k]=$5; want[$1]=1; next }
      { k=$1" "$3; if (!(k in e) || $2 <= e[k]) next
        w=$2-e[k]-skip; if (w<=0) w=$2-e[k]
        r=$4-rx[k]; x=$5-tx[k]; if (r<0) r=0; if (x<0) x=0; r=r*8/w/1e9; x=x*8/w/1e9; v=(r>x ? r : x)
        if (!($1 in best) || v>best[$1]) { best[$1]=v; tt[$1]=r+x; nmi[$1]=$3 } }
      END { for (h in want) { if (!(h in best)) exit; c++ }
            if (!c) exit
            for (h in best) { tot+=tt[h]; if (best[h]>=m) { m=best[h]; mi=nmi[h] } }
            printf "%.2f %.2f %s %s\n", m, tot, (nic+0 > 0 ? sprintf("%.0f", 100*m/nic) : "-"), mi }' "$RUN_DIR/.net0" "$RUN_DIR/.net1")
    if [ -n "$nn" ]; then
      st=$(awk -v nn="$nn" -v nic="${NET_GBPS:-}" '{ split(nn, a, " "); if ($6=="-" || a[1]+0 >= $6+0) { $6=a[1]; $8=a[3] }
             if ($7=="-" || a[2]+0 >= $7+0) $7=a[2]; print }' <<< "$st")
      netsrc="nodes, busiest interface ${nn##* }"
    fi
  fi
  rm -f "$RUN_DIR/.cpu0" "$RUN_DIR/.cpu1" "$RUN_DIR/.net0" "$RUN_DIR/.net1"
  [ -n "$st" ] || return 0
  for ph in "$@"; do echo "$st" > "$RUN_DIR/$ph.cpu"; done
  # shellcheck disable=SC2086
  set -- $st
  local npods=${CPU_POD_LIMIT:-$PODS}
  log "daemon CPU: average $1 cores per pod, busiest pod $2 of $5 cores ($3%)$([ "$4" -gt 0 ] && echo ", throttled $4% of the time")$(
    [ "$npods" -gt "$CPU_SAMPLE_PODS" ] && echo " ($CPU_SAMPLE_PODS of $npods pods sampled)")"
  [ "$6" != - ] && log "network ($([ "$netsrc" != pods ] && echo "$netsrc, all traffic of the nodes" || echo "daemon pods only - NFS / block volume traffic of the node is not included")): busiest node $6 Gbit/s$([ "$8" != - ] && echo " ($8% of NET_GBPS=$NET_GBPS)"), all $7 Gbit/s$(
    [ -z "${NET_GBPS:-}" ] && echo " (set NET_GBPS=<node NIC speed> to check the network limit)")"
  if [ "$3" -ge "$CLIENT_CPU_MAX" ]; then
    warn "CLIENT-LIMITED: the busiest daemon used $3% of its CPU. This result measures the load generators, not the storage - add PODS or CPU instead of threads"
  elif [ "$8" != - ] && [ "$8" -ge "$NET_MAX_PCT" ]; then
    warn "NET-LIMITED: the busiest node moved $6 Gbit/s = $8% of its NIC (NET_GBPS=$NET_GBPS). This result measures the client network, not the storage - spread the load over more nodes (PODS=auto, SPREAD=required)"
  elif [ "$4" -ge 5 ]; then
    warn "the daemons were CPU-throttled $4% of the time (cpu limit): latencies are inflated - raise CPU or run with CPU_LIMIT=0"
  fi
  return 0
}
