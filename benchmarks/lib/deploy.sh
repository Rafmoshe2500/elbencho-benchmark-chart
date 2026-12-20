# Auto-sizing, Helm values rendering, PVC reconciliation, and deployment helpers. Sourced by run.sh.

# ------------------------------------------- PODS=auto / CPU=auto (per node) ---
# PODS=auto: PODS_PER_NODE daemons on every Ready, schedulable node (NODE_SELECTOR narrows the set).
# CPU=auto : CPU_SHARE % of the free CPU (allocatable - requests of the other pods) of the weakest of
#            these nodes, divided between the daemons of a node, in whole cores.
resolve_auto() {
  [ -n "$TOLERATE_ALL" ] || { [ "$PODS" = auto ] && TOLERATE_ALL=1 || TOLERATE_ALL=0; }
  [ "$PODS" = auto ] && [ -z "$CPU" ] && CPU=auto
  [ "$CPU" = none ] && CPU=""
  if [ "$PODS" != auto ] && [ "$CPU" != auto ]; then
    [ "$PODS" -ge 1 ] 2>/dev/null || die "PODS must be a number or 'auto', got '$PODS'"
    return 0
  fi
  local sel=() nodes count err
  command -v kubectl >/dev/null || die "PODS=auto (default) needs 'kubectl get nodes' to count cluster nodes. Install kubectl or specify the pod count explicitly, e.g. PODS=10 (and optionally CPU=4)."
  [ -n "$NODE_SELECTOR" ] && sel=(-l "$NODE_SELECTOR")
  local rtmo=()
  if [ "${PLAN:-0}" = 1 ]; then rtmo=(--request-timeout=15s); fi
  # name, unschedulable, taint effects, allocatable cpu, Ready
  if ! nodes=$(kubectl get nodes ${rtmo[@]+"${rtmo[@]}"} ${sel[@]+"${sel[@]}"} --no-headers -o 'custom-columns=N:.metadata.name,U:.spec.unschedulable,T:.spec.taints[*].effect,C:.status.allocatable.cpu,R:.status.conditions[?(@.type=="Ready")].status' 2>&1); then
    err=$(printf '%s\n' "$nodes" | tr -d '\r' | head -1)
    if printf '%s' "$nodes" | grep -qiE 'forbidden|unauthorized|cannot list resource'; then
      die "PODS=auto (default) has no permission to list cluster nodes ('kubectl get nodes' denied: $err). Specify the pod count explicitly instead, e.g. PODS=10 (and optionally CPU=4)."
    fi
    die "PODS=auto (default) failed to query cluster nodes via 'kubectl get nodes' ($err). Check cluster access/permissions or specify the pod count explicitly, e.g. PODS=10 (and optionally CPU=4)."
  fi
  nodes=$(printf '%s\n' "$nodes" | awk -v tol="$TOLERATE_ALL" '$2!="true" && $5=="True" && (tol==1 || $3 !~ /NoSchedule|NoExecute/) { print $1, $4 }')
  count=$(printf '%s\n' "$nodes" | grep -c . || true)
  [ "$count" -ge 1 ] || die "no Ready, schedulable node found${NODE_SELECTOR:+ for NODE_SELECTOR=$NODE_SELECTOR}$([ "$TOLERATE_ALL" = 1 ] || echo ' (tainted nodes are skipped: TOLERATE_ALL=1 includes them)')"
  local per_node=$PODS_PER_NODE
  if [ "$PODS" = auto ]; then
    if [ "$ONE_NODE" = 1 ]; then
      PODS=2; per_node=2
      warn "PODS=auto: test $TEST shares one ReadWriteOnce volume, so all daemons run on ONE node - using PODS=2"
    else
      PODS=$(( count * PODS_PER_NODE ))
      if [ "$PODS_PER_NODE" = 1 ]; then SPREAD=required; else SPREAD=even; fi
      log "PODS=auto: $count nodes x $PODS_PER_NODE = $PODS daemons (spread: $SPREAD$([ "$TOLERATE_ALL" = 1 ] && echo ', all taints tolerated'))"
    fi
  else
    [ "$PODS" -ge 1 ] 2>/dev/null || die "PODS must be a number or 'auto', got '$PODS'"
    if [ "$ONE_NODE" = 1 ]; then per_node=$PODS; else per_node=$(( (PODS + count - 1) / count )); fi
  fi
  if [ "$CPU" = auto ]; then
    local used milli
    # node, namespace, release, cpu requests of the containers; finished pods do not count
    used=$(kubectl get pods -A ${rtmo[@]+"${rtmo[@]}"} --no-headers --field-selector=status.phase!=Succeeded,status.phase!=Failed \
             -o 'custom-columns=N:.spec.nodeName,NS:.metadata.namespace,I:.metadata.labels.app\.kubernetes\.io/instance,C:.spec.containers[*].resources.requests.cpu' 2>/dev/null) \
      || { used=""; warn "CPU=auto: cannot list the pods of all namespaces - using the allocatable CPU of the nodes (other workloads are not subtracted)"; }
    milli=$(printf '%s\n' "$used" | awk -v nodes="$nodes" -v ns="$NAMESPACE" -v rel="$REL" -v share="$CPU_SHARE" -v ppn="$per_node" '
      function m(v) { if (v=="" || v ~ /none/) return 0; return (v ~ /m$/) ? v+0 : v*1000 }
      BEGIN { n=split(nodes, l, "\n"); for (i=1;i<=n;i++) { split(l[i], f, " "); if (f[1]!="") free[f[1]]=m(f[2]) } }
      ($1 in free) && !($2==ns && $3==rel) { k=split($4, c, ","); for (i=1;i<=k;i++) free[$1]-=m(c[i]) }
      END { min=-1; for (x in free) if (min<0 || free[x]<min) min=free[x]; if (min<0) min=0
            printf "%d\n", min*share/100/ppn }')
    if [ "$milli" -ge 1000 ]; then CPU=$(( milli / 1000 ))
    elif [ "$milli" -ge 100 ]; then CPU="${milli}m"
    else die "CPU=auto: the weakest node has no free CPU for $per_node daemon(s) - free some CPU, use NODE_SELECTOR, or set CPU by hand"; fi
    log "CPU=auto: $CPU per daemon (${CPU_SHARE}% of the free CPU of the weakest node, $per_node daemon(s) per node)"
  fi
}

init_lat_hosts() {
if [ "$LAT_PODS" = all ]; then
  LAT_EFF_PODS=$PODS
elif [ "$LAT_PODS" -gt "$PODS" ]; then
  if [ "$TEST" = 10 ]; then
    warn "LAT_PODS=$LAT_PODS exceeds PODS=$PODS - using all $PODS daemon(s)"
  fi
  LAT_EFF_PODS=$PODS
else
  LAT_EFF_PODS=$LAT_PODS
fi
if [ "$LAT_EFF_PODS" -lt "$PODS" ]; then
  LAT_HOSTS="ELBENCHO_HOSTS:$LAT_EFF_PODS"
else
  LAT_HOSTS="ELBENCHO_HOSTS"
fi
  return 0
}
lat_log() {
  if [ "$LAT_PODS" = all ]; then
    log "test 10 (latency): using all $PODS daemon(s) (LAT_PODS=all)"
  elif [ "$LAT_EFF_PODS" -lt "$PODS" ]; then
    log "test 10 (latency): using the first $LAT_EFF_PODS of $PODS daemon(s) (LAT_PODS=$LAT_PODS; set LAT_PODS=all for all daemons)"
  else
    log "test 10 (latency): using $LAT_EFF_PODS daemon(s) (LAT_PODS=$LAT_PODS)"
  fi
}

# ------------------------------------------------------------ helm values ----
res_yaml() {   # res_yaml <indent> <cpu> <memory>: cpu limit only with CPU_LIMIT=1, memory always request = limit
  local in=$1 c=$2 m=$3
  [ -n "$c$m" ] || { echo "$in{}"; return; }
  echo "${in}requests:"; [ -n "$c" ] && echo "$in  cpu: \"$c\""; [ -n "$m" ] && echo "$in  memory: \"$m\""
  if [ -n "$m" ] || { [ "$CPU_LIMIT" = 1 ] && [ -n "$c" ]; }; then
    echo "${in}limits:"; [ "$CPU_LIMIT" = 1 ] && [ -n "$c" ] && echo "$in  cpu: \"$c\""; [ -n "$m" ] && echo "$in  memory: \"$m\""
  fi
  return 0
}
render_values() {
  {
    echo "mode: service"
    echo "replicaCount: $PODS"
    echo "terminationGracePeriodSeconds: 5"
    [ -n "$IMAGE_REPO$IMAGE_TAG" ] && { echo "image:"; [ -n "$IMAGE_REPO" ] && echo "  repository: $IMAGE_REPO"; [ -n "$IMAGE_TAG" ] && echo "  tag: \"$IMAGE_TAG\""; }
    echo "serviceMode:"
    # 2 service instances: S3 mixes and async checkpoints run two coordinated elbencho runs at once
    echo "  instancesPerPod: $INSTANCES"
    echo "  controller: {enabled: true}"
    if [ -n "$CPU$MEMORY" ]; then
      # CPU is the request of the whole pod. The 2nd service instance is idle in most tests and then gets
      # nothing; in tests that load both instances the CPU is split between them.
      local c1=$CPU c2=""
      if [ "$INSTANCES" -ge 2 ]; then
        if [ "$BOTH_ACTIVE" = 1 ] && [ -n "$CPU" ]; then c1="$(( $(to_milli "$CPU") / INSTANCES ))m"; c2=$c1
        elif [ "$CPU_LIMIT" = 1 ] && [ -n "$CPU" ]; then c2=100m; fi   # a Guaranteed pod needs limits on every container
        echo "  extraInstanceResources:"
        if [ -n "$c2" ] || [ "$BOTH_ACTIVE" = 1 ]; then res_yaml "    " "$c2" "$MEMORY"; else echo "    {}"; fi
      fi
      echo "resources:"
      res_yaml "  " "$c1" "$MEMORY"
    fi
    [ "$TOLERATE_ALL" = 1 ] && echo "tolerations: [{operator: Exists}]"
    [ -n "$NODE_SELECTOR" ] && { echo "nodeSelector:"; echo "  \"${NODE_SELECTOR%%=*}\": \"${NODE_SELECTOR#*=}\""; }
    local sel="{matchLabels: {app.kubernetes.io/name: elbencho, app.kubernetes.io/instance: $REL}}"
    if [ "$SPREAD" = even ] && [ "$ONE_NODE" != 1 ]; then
      # the same number of daemons on every node (taints are honored unless all are tolerated anyway)
      echo "topologySpreadConstraints:"
      echo "  - maxSkew: 1"
      echo "    topologyKey: kubernetes.io/hostname"
      echo "    whenUnsatisfiable: DoNotSchedule"
      [ "$TOLERATE_ALL" = 1 ] || echo "    nodeTaintsPolicy: Honor"
      echo "    labelSelector: $sel"
    fi
    echo "affinity:"
    if [ "$ONE_NODE" = 1 ]; then
      # one RWO volume shared by all daemons -> they must run on the same node
      echo "  podAffinity:"
      echo "    requiredDuringSchedulingIgnoredDuringExecution:"
      echo "      - {topologyKey: kubernetes.io/hostname, labelSelector: $sel}"
    elif [ "$SPREAD" = preferred ]; then
      echo "  podAntiAffinity:"
      echo "    preferredDuringSchedulingIgnoredDuringExecution:"
      echo "      - weight: 100"
      echo "        podAffinityTerm: {topologyKey: kubernetes.io/hostname, labelSelector: $sel}"
    elif [ "$SPREAD" = required ]; then
      echo "  podAntiAffinity:"
      echo "    requiredDuringSchedulingIgnoredDuringExecution:"
      echo "      - {topologyKey: kubernetes.io/hostname, labelSelector: $sel}"
    else
      echo "  {}"
    fi
    profile_values      # protocol specific part (profile.env)
  } > "$VALUES"
}

# ------------------------------------------------------------- deployment ---
# Why pods do not come up: pod states and the latest warning events (SCC/PodSecurity "forbidden" errors are
# events of the StatefulSet, scheduling and image problems are events of the pods).
deploy_diag() {
  echo "--- pods of $REL:" >&2
  $K get pods -l app.kubernetes.io/instance="$REL" >&2 || true
  echo "--- latest warning events of $REL:" >&2
  $K get events --field-selector type=Warning --sort-by=.lastTimestamp -o go-template='{{range .items}}{{.involvedObject.kind}}/{{.involvedObject.name}} {{.reason}}: {{.message}}{{"\n"}}{{end}}' 2>/dev/null \
    | grep -F "$FULL" | tail -6 >&2 || true
}

# A StatefulSet replaces its pods ONE AT A TIME after a pod-template change (new HELM_ARGS, CPU, NCONNECT...),
# even with podManagementPolicy Parallel, and stops at the first pod that does not become ready. Here all daemons
# are restarted at once instead (they hold no state), so a change costs seconds, not minutes.
restart_daemons_at_once() {
  local i gen obs cur upd
  for i in $(seq 1 30); do   # wait until the controller has seen the new spec
    gen=$($K get "statefulset/$FULL" -o jsonpath='{.metadata.generation}' 2>/dev/null || true)
    obs=$($K get "statefulset/$FULL" -o jsonpath='{.status.observedGeneration}' 2>/dev/null || true)
    [ -n "$gen" ] && [ "$gen" = "$obs" ] && break; sleep 1
  done
  cur=$($K get "statefulset/$FULL" -o jsonpath='{.status.currentRevision}' 2>/dev/null || true)
  upd=$($K get "statefulset/$FULL" -o jsonpath='{.status.updateRevision}' 2>/dev/null || true)
  if [ -n "$cur" ] && [ "$cur" != "$upd" ]; then
    log "pod settings changed: restarting all $PODS daemons at once"
    $K delete pod -l "app.kubernetes.io/name=elbencho,app.kubernetes.io/instance=$REL" --wait=false >/dev/null
  fi
}

# Every elbencho service must answer the controller pod, which runs all elbencho commands. elbencho itself waits
# only 5 s and names just the first host it cannot reach. This probe asks every daemon port (1611, and 1612 for
# a second instance) for "GET /status" from the controller pod, all in parallel, and sorts the failures by
# cause. A pod is "Ready" when the kubelet on its OWN node reaches the port, so ready-but-unreachable means
# the network between the controller and that pod blocks it.
HOST_PROBE='k=0 all=""; for v in $(compgen -v ELBENCHO_HOSTS); do all="$all,${!v}"; done   # every service instance
for h in ${all//,/ }; do
  k=$((k + 1)); [ $((k % 128)) = 0 ] && wait   # at most 128 probes at once (process limit of the pod)
  ( n=${h%:*}; p=${h##*:}
    r=$(timeout 5 bash -c "exec 3<>/dev/tcp/$n/$p && printf \"GET /status HTTP/1.0\r\n\r\n\" >&3 && head -c 12 <&3" 2>&1); rc=$?
    case "$r" in
      "HTTP/1."?" 200") s=ok ;;
      *"not known"*|*"name resolution"*|*"Unknown host"*) s=dns ;;
      *refused*) s=refused ;;
      *"No route"*|*unreachable*) s=noroute ;;
      *) if [ $rc = 124 ]; then s=timeout; else s=other; fi ;;
    esac
    echo "$h $s $(echo $r | tr -d "\r" | head -c 120)" ) &
done; wait'
check_hosts() {
  local out bad n nbad pod port base c info ctl_node
  out=$(ctl "$HOST_PROBE" 2>/dev/null | sort) || true
  [ -n "$out" ] || { warn "could not run the reachability check in the controller pod"; return 0; }
  n=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  bad=$(printf '%s\n' "$out" | awk '$2 != "ok"')
  if [ -z "$bad" ]; then log "all $n elbencho services answer the controller pod"; return 0; fi
  nbad=$(printf '%s\n' "$bad" | wc -l | tr -d ' ')
  base=$(printf '%s\n' "$out" | awk '{p=$1; sub(/.*:/,"",p); if (m=="" || p+0<m) m=p+0} END{print m}')   # 1st instance
  ctl_node=$($K get pod -l "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=controller" \
    -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)
  {
    echo "--- $nbad of $n elbencho services do not answer the controller pod (node ${ctl_node:-?}):"
    printf '%-46s %-9s %-24s %-16s %s\n' SERVICE PROBLEM NODE POD-IP "CONTAINER (ready, restarts, last exit)"
    while read -r h s _; do
      pod=${h%%.*}; port=${h##*:}; c=elbencho   # containers: elbencho, elbencho-2 (port + 1)
      [ "$port" != "$base" ] && c="elbencho-$((port - base + 1))"
      info=$($K get pod "$pod" -o jsonpath="{.spec.nodeName} {.status.podIP} {range .status.containerStatuses[?(@.name=='$c')]}$c ready={.ready} restarts={.restartCount} {.lastState.terminated.reason}{end}" 2>/dev/null) \
        || info="- - (pod $pod does not exist)"
      # shellcheck disable=SC2086
      set -- $info
      printf '%-46s %-9s %-24s %-16s %s\n' "$h" "$s" "${1:--}" "${2:--}" "${*:3}"
    done <<< "$bad"
    echo "--- what the PROBLEM means:"
    printf '%s\n' "$bad" | awk '{print $2}' | sort -u | while read -r s; do case $s in
      dns)     echo "  dns      the name does not resolve: the pod does not exist (PODS changed, a stale controller pod) or cluster DNS fails" ;;
      refused) echo "  refused  the pod is reachable, but nothing listens on the port: the elbencho container is (re)starting or crashed - see restarts / last exit (OOMKilled: raise MEMORY)" ;;
      timeout) echo "  timeout  no answer within 5 s: packets are dropped - a NetworkPolicy in namespace $NAMESPACE, or a firewall between the controller's node and that node (compare the NODE column)" ;;
      noroute) echo "  noroute  no route to the pod IP: the pod network between the nodes is broken for that node" ;;
      *)       echo "  other    see the message: $(printf '%s\n' "$bad" | awk '$2=="other"{$1=$2="";print;exit}')" ;;
    esac; done
    echo "  By hand: $K get networkpolicy ; $K get pods -o wide ; and in the controller pod:"
    echo "           timeout 5 bash -c 'exec 3<>/dev/tcp/<service>/1611' && echo open"
  } >&2
  die "$nbad of $n elbencho services are not reachable from the controller pod (see above)"
}

# xfs / raw-block: the volume size of a StatefulSet (volumeClaimTemplates) and of a PVC cannot shrink and in most
# cases not grow in place. Existing volumes of the same StorageClass that are large enough are reused as they are;
# otherwise the release and its volumes are removed and created again (the dataset is then prepared again).
pvc_reconcile() {
  [ "$FAMILY" != s3 ] && [ "$PROTO" != nfs ] || return 0
  if [ "${PLAN:-0}" = 1 ] && ! command -v kubectl >/dev/null 2>&1; then
    PLAN_PVC_NOTE="kubectl unavailable; not checked"
    return 0
  fi
  local cur sc tmo=()
  if [ "${PLAN:-0}" = 1 ]; then tmo=(--request-timeout=10s); fi
  if [ "$LAYOUT" = multi ]; then
    cur=$($K get "statefulset/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}' 2>/dev/null || true)
    sc=$($K get "statefulset/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.volumeClaimTemplates[0].spec.storageClassName}' 2>/dev/null || true)
  else
    cur=$($K get "pvc/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)
    sc=$($K get "pvc/$FULL" ${tmo[@]+"${tmo[@]}"} -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
  fi
  if [ -z "$cur" ]; then
    if [ "${PLAN:-0}" = 1 ]; then
      PLAN_PVC_NOTE="new (no existing $([ "$LAYOUT" = multi ] && echo StatefulSet || echo PVC))"
    fi
    return 0
  fi
  if [ "$sc" = "$STORAGE_CLASS" ] && [ "$(to_bytes "$cur")" -ge "$(to_bytes "$PVC_SIZE")" ]; then
    if [ "${PLAN:-0}" = 1 ]; then
      if [ "$(to_bytes "$cur")" = "$(to_bytes "$PVC_SIZE")" ]; then
        PLAN_PVC_NOTE="reuse existing $cur on '$sc'"
      else
        PLAN_PVC_NOTE="reuse existing $cur on '$sc' (>= $PVC_SIZE)"
      fi
    else
      [ "$(to_bytes "$cur")" = "$(to_bytes "$PVC_SIZE")" ] || log "reusing the existing volumes of $cur (>= $PVC_SIZE)"
    fi
    PVC_SIZE=$cur; return 0
  fi
  if [ "${PLAN:-0}" = 1 ]; then
    PLAN_PVC_NOTE="WOULD RECREATE ($cur on '$sc' -> $PVC_SIZE on '$STORAGE_CLASS'; would remove $REL and its volumes)"
    PLAN_PVC_RECREATE=1
    return 0
  fi
  warn "the volumes change ($cur on '$sc' -> $PVC_SIZE on '$STORAGE_CLASS'): removing $REL and its volumes; the dataset is prepared again"
  "$BENCH_DIR/cleanup.sh" "$PROTO" "RELEASES=$REL" "NAMESPACE=$NAMESPACE" >/dev/null
}

deploy() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: deploy called during PLAN=1"; fi
  kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE" >/dev/null
  pvc_reconcile
  if declare -F profile_predeploy >/dev/null; then profile_predeploy; fi
  render_values
  s3_secret_pin
  log "deploying $REL ($PODS daemons, layout=$LAYOUT) in namespace $NAMESPACE"
  # no --wait: the readiness wait is done below, after the daemons have been restarted at once
  # shellcheck disable=SC2086
  helm upgrade --install "$REL" "$CHART" -n "$NAMESPACE" --create-namespace -f "$VALUES" \
       --timeout "$WAIT_TIMEOUT" $HELM_ARGS >> "$RUN_DIR/console.log" 2>&1 \
    || { tail -5 "$RUN_DIR/console.log" >&2; deploy_diag; die "helm deploy failed (see above)"; }
  restart_daemons_at_once
  $K rollout status "statefulset/$FULL" --timeout "$WAIT_TIMEOUT" >/dev/null 2>&1 \
    || { deploy_diag; die "the $PODS daemons did not become ready within $WAIT_TIMEOUT (see above)"; }
  $K rollout status "$CTL" --timeout "$WAIT_TIMEOUT" >/dev/null 2>&1 \
    || { deploy_diag; die "the controller pod did not become ready within $WAIT_TIMEOUT (see above)"; }
  check_hosts
  if [ "$FAMILY" = file ] && [ -n "${EXPECT_FS:-}" ]; then
    local fs; fs=$($K exec "$FULL-0" -c elbencho -- stat -f -c %T /data 2>/dev/null || true)
    [ "$fs" = "$EXPECT_FS" ] || warn "/data in the pods is '$fs', expected '$EXPECT_FS' - check the StorageClass!"
    log "filesystem under test: $fs"
  fi
  $K get pods -l "app.kubernetes.io/instance=$REL" -o wide >> "$RUN_DIR/console.log"
}

print_deploy_instructions() {
  case "$FAMILY" in
    s3)    tgt="$BUCKET_PREFIX-1"; s3='$ELBENCHO_S3 '; ex="-d -w -t 8 -n 1 -N 1000 -s 4k -b 4k $tgt" ;;
    block) tgt=/dev/elbencho; s3=""; ex="-w --direct --rand -t 8 --iodepth 16 -b 4k -s ${DEV_SIZE:-10g} $SHARE --timelimit 60 $tgt" ;;
    *)     tgt="/data/f[1-$FILES]"; s3=""; ex="-r --direct --rand -t 8 --iodepth 16 -b 4k -s $FILE_SIZE $SHARE --timelimit 60 '$tgt'" ;;
  esac
  cat <<EOT

$PODS elbencho daemons are up ($REL). Run elbencho by hand from the controller pod, which knows all daemons:

  kubectl -n $NAMESPACE exec -it $CTL -- bash
  elbencho ${s3}--hosts "\$ELBENCHO_HOSTS" $ex

  ELBENCHO_HOSTS   all daemons (port 1611)$([ "$INSTANCES" = 2 ] && printf '\n  ELBENCHO_HOSTS_2 second service instance of every daemon (port 1612), for a second run at the same time')
  target           $tgt$([ "$FAMILY" = s3 ] && printf '  (ELBENCHO_S3 = --s3endpoints/--s3key/--s3secret)')
$([ "$FAMILY" != s3 ] && echo "  dataset          prepared by the suite: $([ "$FAMILY" = file ] && echo "/data/f1..f$FILES of $FILE_SIZE" || echo "the first $DEV_SIZE of /dev/elbencho") per daemon (if a test ran before)")
$([ "$LAYOUT" = multi ] && [ "$FAMILY" != s3 ] && echo "  --nosvcshare     every daemon has its own volume / directory: each one works on the full path")

Or a single daemon on its own:  kubectl -n $NAMESPACE exec -it $FULL-0 -c elbencho -- bash
Remove everything:              ./benchmarks/cleanup.sh $PROTO
EOT
  exit 0
  return 0
}
