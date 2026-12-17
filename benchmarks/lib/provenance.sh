# Provenance metadata (env.json) writer. Sourced by run.sh.

# --------------------------------------------------- provenance (env.json) ---
# Pure-bash JSON string escaping (no jq/python; air-gapped safe across awk/bash versions).
jstr() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\b'/\\b}
  s=${s//$'\f'/\\f}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  s=${s//$'\n'/\\n}
  printf '"%s"' "$s"
}

write_env_json() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: write_env_json called during PLAN=1"; fi
  local tmp="$RUN_DIR/env.json.tmp" out="$RUN_DIR/env.json"
  local ts git_sha kver_out cli_ver srv_ver eb_ver img sc_name
  local pod_map nodes_raw uniq_nodes sc_raw pvc_raw pv_raw
  local mfile="$RUN_DIR/.env-mounts" sfile="$RUN_DIR/.env-skew"
  local idx i p pids=() mounts_total=0
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  git_sha=unknown
  if command -v git >/dev/null 2>&1; then
    git_sha=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null | tr -d '\r' || echo unknown)
    if [ -z "$git_sha" ]; then git_sha=unknown; fi
  fi
  kver_out=$(kubectl version --request-timeout=10s 2>/dev/null | tr -d '\r' || true)
  cli_ver=$(printf '%s\n' "$kver_out" | awk '/^Client Version:/{sub(/^Client Version: */,""); print; exit}' || true)
  srv_ver=$(printf '%s\n' "$kver_out" | awk '/^Server Version:/{sub(/^Server Version: */,""); print; exit}' || true)
  : "${cli_ver:=unknown}"; : "${srv_ver:=unknown}"
  eb_ver=$({ ctl "elbencho --version 2>/dev/null" </dev/null 2>/dev/null | tr -d '\r' \
    | awk '/Version:/{sub(/.*Version: */,""); sub(/ *$/,""); print; exit}'; } || true)
  : "${eb_ver:=unknown}"
  img=$($K get pod "$FULL-0" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null | tr -d '\r' || true)
  : "${img:=unknown}"

  pod_map=$({ $K get pods -l "app.kubernetes.io/instance=$REL" --no-headers \
    -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | tr -d '\r' \
    | awk -F'\t' -v f="$FULL-" 'index($1, f) == 1 && substr($1, length(f) + 1) ~ /^[0-9]+$/ && $2 != "" { print $1 "\t" $2 }'; } || true)
  uniq_nodes=$(printf '%s\n' "$pod_map" | awk -F'\t' 'NF >= 2 && !seen[$2]++ { print $2 }' || true)

  nodes_raw=""
  if [ -n "$uniq_nodes" ]; then
    nodes_raw=$({ kubectl get nodes --request-timeout=15s -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.status.nodeInfo.kernelVersion}{"\t"}{.status.nodeInfo.osImage}{"\t"}{.status.capacity.cpu}{"\t"}{.status.capacity.memory}{"\n"}{end}' 2>/dev/null | tr -d '\r' \
      | awk -F'\t' -v want="$uniq_nodes" 'BEGIN { n = split(want, a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") w[a[i]] = 1 } ($1 in w) { print }'; } || true)
  fi

  sc_name=${STORAGE_CLASS:-${NFS_STORAGE_CLASS:-}}
  sc_raw=""
  if [ -n "$sc_name" ]; then
    sc_raw=$(kubectl get sc "$sc_name" --request-timeout=15s -o 'jsonpath={.metadata.name}{"\t"}{.provisioner}{"\t"}{.reclaimPolicy}{"\t"}{.volumeBindingMode}' 2>/dev/null | tr -d '\r' || true)
  fi
  pvc_raw=$($K get pvc -l "app.kubernetes.io/instance=$REL" -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.metadata.uid}{"\t"}{.spec.volumeName}{"\t"}{.spec.storageClassName}{"\t"}{.status.capacity.storage}{"\t"}{.spec.volumeMode}{"\n"}{end}' 2>/dev/null | tr -d '\r' || true)
  pv_raw=""
  if [ -n "$pvc_raw" ]; then
    pv_raw=$({ kubectl get pv --request-timeout=15s -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.spec.persistentVolumeReclaimPolicy}{"\t"}{.spec.capacity.storage}{"\n"}{end}' 2>/dev/null | tr -d '\r'; } || true)
    pvc_raw=$(awk -F'\t' -v pvs="$pv_raw" '
      BEGIN { n = split(pvs, a, "\n"); for (i = 1; i <= n; i++) { if (split(a[i], f, "\t") >= 1 && f[1] != "") { pr[f[1]] = f[2]; pc[f[1]] = f[3] } } }
      $1 != "" { print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" pr[$3] "\t" pc[$3] }' <<< "$pvc_raw" || true)
  fi

  # /proc/mounts for /data (file protocols only; sampled up to 16 pods when there are many pods).
  : > "$mfile"
  if [ "$FAMILY" = file ]; then
    mounts_total=$PODS
    idx=$(sample_pod_indices "$PODS" 16)
    pids=()
    for i in $idx; do
      {
        local pod="$FULL-$i" node line
        node=$(printf '%s\n' "$pod_map" | awk -F'\t' -v p="$pod" '$1 == p { print $2; exit }' || true)
        line=$($K exec --request-timeout=10s "$pod" -c elbencho -- awk '$2 == "/data" { print; exit }' /proc/mounts </dev/null 2>/dev/null | tr -d '\r' || true)
        if [ -n "$line" ]; then
          printf '%s\t%s\t%s\n' "$pod" "$node" "$line" | awk -F'\t' '{
            split($3, m, " ")
            src = m[1]; fst = m[3]; opts = m[4]
            no = split(opts, o, ",")
            vers = ""; nc = ""; rs = ""; ws = ""; pr = ""; ad = ""
            for (k = 1; k <= no; k++) {
              if (o[k] ~ /^(nfs)?vers=/) { vers = o[k]; sub(/^(nfs)?vers=/, "", vers) }
              else if (o[k] ~ /^nconnect=/) { nc = o[k]; sub(/^nconnect=/, "", nc) }
              else if (o[k] ~ /^rsize=/) { rs = o[k]; sub(/^rsize=/, "", rs) }
              else if (o[k] ~ /^wsize=/) { ws = o[k]; sub(/^wsize=/, "", ws) }
              else if (o[k] ~ /^proto=/) { pr = o[k]; sub(/^proto=/, "", pr) }
              else if (o[k] ~ /^addr=/) { ad = o[k]; sub(/^addr=/, "", ad) }
            }
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, src, fst, opts, vers, nc, rs, ws, pr, ad
          }' >> "$mfile"
        fi
      } &
      pids+=($!)
      if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
    done
    for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done
  fi

  # Clock skew per unique daemon node (pod date +%s minus local midpoint; sampled up to 16 nodes).
  : > "$sfile"
  local node_pods
  node_pods=$(printf '%s\n' "$pod_map" | awk -F'\t' 'NF >= 2 && !seen[$2]++ { print $2 "\t" $1 }' | head -16 || true)
  pids=()
  while IFS=$'\t' read -r nd pd; do
    [ -n "${nd:-}" ] || continue
    {
      local tb tp ta tm sk
      tb=$(date +%s 2>/dev/null | tr -d '\r' || true)
      tp=$($K exec --request-timeout=10s "$pd" -c elbencho -- date +%s </dev/null 2>/dev/null | tr -d '\r' || true)
      ta=$(date +%s 2>/dev/null | tr -d '\r' || true)
      if [[ $tb =~ ^[0-9]+$ ]] && [[ $tp =~ ^[0-9]+$ ]] && [[ $ta =~ ^[0-9]+$ ]]; then
        tm=$(( (tb + ta) / 2 ))
        sk=$(( tp - tm ))
        printf '%s\t%s\t%d\n' "$nd" "$pd" "$sk" >> "$sfile"
      fi
    } &
    pids+=($!)
    if [ "${#pids[@]}" -ge 16 ]; then for p in "${pids[@]}"; do wait "$p" || true; done; pids=(); fi
  done <<< "$node_pods"
  for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || true; done

  local first v
  {
    printf '{\n'
    printf '  "timestamp": %s,\n' "$(jstr "$ts")"
    printf '  "run_id": %s,\n' "$(jstr "$RUN_ID")"
    printf '  "git_sha": %s,\n' "$(jstr "$git_sha")"
    printf '  "protocol": %s,\n' "$(jstr "$PROTO")"
    printf '  "test": %s,\n' "$(jstr "$TEST")"
    printf '  "test_name": %s,\n' "$(jstr "$TNAME")"
    printf '  "kubectl_version": %s,\n' "$(jstr "$cli_ver")"
    printf '  "server_version": %s,\n' "$(jstr "$srv_ver")"
    printf '  "elbencho_version": %s,\n' "$(jstr "$eb_ver")"
    printf '  "image": %s,\n' "$(jstr "$img")"

    printf '  "params": {\n'
    first=1
    for v in "${PARAM_KEYS[@]}" DATASET_BYTES; do
      if [ -n "${!v:-}" ]; then
        if [ "$first" = 0 ]; then printf ',\n'; fi
        first=0
        printf '    %s: %s' "$(jstr "$v")" "$(jstr "${!v}")"
      fi
    done
    if [ "${AIO_EMULATE:-0}" = 1 ]; then
      if [ "$first" = 0 ]; then printf ',\n'; fi
      printf '    "AIO_EMULATED": "1"'
    fi
    printf '\n  },\n'

    if [ -n "$sc_raw" ]; then
      local scn scp scr scb
      IFS=$'\037' read -r scn scp scr scb < <(printf '%s\n' "$sc_raw" | tr '\t' '\037')
      printf '  "storage_class": {"name": %s, "provisioner": %s, "reclaim_policy": %s, "volume_binding_mode": %s},\n' \
        "$(jstr "${scn:-$sc_name}")" "$(jstr "${scp:-}")" "$(jstr "${scr:-}")" "$(jstr "${scb:-}")"
    elif [ -n "$sc_name" ]; then
      printf '  "storage_class": {"name": %s, "provisioner": "", "reclaim_policy": "", "volume_binding_mode": ""},\n' "$(jstr "$sc_name")"
    else
      printf '  "storage_class": null,\n'
    fi

    printf '  "pvcs": [\n'
    first=1
    while IFS=$'\037' read -r pn pu pv psc pcap pmode pvr pvcap; do
      [ -n "${pn:-}" ] || continue
      if [ "$first" = 0 ]; then printf ',\n'; fi
      first=0
      printf '    {"name": %s, "uid": %s, "volume": %s, "storage_class": %s, "capacity": %s, "volume_mode": %s, "pv_reclaim_policy": %s, "pv_capacity": %s}' \
        "$(jstr "$pn")" "$(jstr "${pu:-}")" "$(jstr "${pv:-}")" "$(jstr "${psc:-}")" "$(jstr "${pcap:-}")" "$(jstr "${pmode:-}")" "$(jstr "${pvr:-}")" "$(jstr "${pvcap:-}")"
    done < <(printf '%s\n' "$pvc_raw" | tr '\t' '\037')
    printf '\n  ],\n'

    printf '  "nodes": [\n'
    first=1
    while IFS=$'\037' read -r nn nk no nc nm; do
      [ -n "${nn:-}" ] || continue
      if [ "$first" = 0 ]; then printf ',\n'; fi
      first=0
      printf '    {"name": %s, "kernel": %s, "os_image": %s, "cpu_capacity": %s, "memory_capacity": %s}' \
        "$(jstr "$nn")" "$(jstr "${nk:-}")" "$(jstr "${no:-}")" "$(jstr "${nc:-}")" "$(jstr "${nm:-}")"
    done < <(printf '%s\n' "$nodes_raw" | tr '\t' '\037')
    printf '\n  ],\n'

    printf '  "mounts_total": %d,\n' "$mounts_total"
    printf '  "mounts": [\n'
    first=1
    if [ -s "$mfile" ]; then
      while IFS=$'\037' read -r mp mn ms mf mo mv mnc mrs mws mpr mad; do
        [ -n "${mp:-}" ] || continue
        if [ "$first" = 0 ]; then printf ',\n'; fi
        first=0
        printf '    {"pod": %s, "node": %s, "source": %s, "fstype": %s, "options": %s, "vers": %s, "nconnect": %s, "rsize": %s, "wsize": %s, "proto": %s, "addr": %s}' \
          "$(jstr "$mp")" "$(jstr "${mn:-}")" "$(jstr "${ms:-}")" "$(jstr "${mf:-}")" "$(jstr "${mo:-}")" \
          "$(jstr "${mv:-}")" "$(jstr "${mnc:-}")" "$(jstr "${mrs:-}")" "$(jstr "${mws:-}")" "$(jstr "${mpr:-}")" "$(jstr "${mad:-}")"
      done < <(LC_ALL=C sort "$mfile" | tr '\t' '\037')
    fi
    printf '\n  ],\n'

    printf '  "clock_skew_s": [\n'
    first=1
    if [ -s "$sfile" ]; then
      while IFS=$'\t' read -r sn sp sk; do
        [ -n "${sn:-}" ] || continue
        if ! [[ ${sk:-} =~ ^-?[0-9]+$ ]]; then continue; fi
        if [ "$first" = 0 ]; then printf ',\n'; fi
        first=0
        printf '    {"node": %s, "pod": %s, "skew_s": %s}' "$(jstr "$sn")" "$(jstr "${sp:-}")" "$sk"
      done < <(LC_ALL=C sort "$sfile")
    fi
    printf '\n  ]\n'
    printf '}\n'
  } > "$tmp"
  mv "$tmp" "$out"
  rm -f "$mfile" "$sfile"
  return 0
}

# S3 Secret identity (uid / resourceVersion, never the value), so package.sh can scan for the value the pods really
# used. s3_secret_pin (deploy, after render_values) records it and puts it into a pod annotation: a recreated or
# rotated Secret changes the pod template, so the pods restart and load it. s3_secret_verify (end of the run) drops
# the record when the Secret changed during the run (the pods may hold either value: package.sh then fails closed).
s3_secret_id() {
  kubectl -n "$NAMESPACE" get secret "$S3_SECRET_NAME" --request-timeout=15s \
    -o 'jsonpath={.metadata.uid}/{.metadata.resourceVersion}' 2>/dev/null || true
}
s3_secret_pin() {
  rm -f "$RUN_DIR/s3-secret.id"
  [ "$FAMILY" = s3 ] && [ -n "${S3_SECRET_NAME:-}" ] || return 0
  local id; id=$(s3_secret_id)
  [ -n "$id" ] || return 0
  printf 'podAnnotations:\n  elbencho.io/s3-secret-version: "%s"\n' "$id" >> "$VALUES"
  printf '%s' "$id" > "$RUN_DIR/s3-secret.id"
  return 0
}
s3_secret_verify() {
  [ -f "$RUN_DIR/s3-secret.id" ] || return 0
  if [ "$(s3_secret_id)" != "$(cat "$RUN_DIR/s3-secret.id")" ]; then
    rm -f "$RUN_DIR/s3-secret.id"
    warn "the S3 Secret $S3_SECRET_NAME changed during the run: package.sh will need S3_SECRET_KEY=<the old secret> (or ALLOW_UNSCANNED=1)"
  fi
  return 0
}
