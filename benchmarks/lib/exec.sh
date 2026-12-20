# Controller execution, elbencho command formatting, warmup, cooldown, and phase runners. Sourced by run.sh.

# ------------------------------------------------------- remote execution ---
ctl() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: ctl called during PLAN=1"; fi
  $K exec -i "$CTL" -- bash -c "$1"
}

init_exec_flags() {
S3_AUTH=""
if [ "$FAMILY" = s3 ]; then
  S3_AUTH='--s3endpoints "$AWS_ENDPOINT_URL" --s3key "$AWS_ACCESS_KEY_ID" --s3secret "$AWS_SECRET_ACCESS_KEY"'
  [ -n "${S3_REGION:-}" ] && S3_AUTH="$S3_AUTH --s3region \"\$AWS_REGION\""
fi
LIVE_FLAGS="--nolive"; [ "$LIVE" = 1 ] && LIVE_FLAGS="--live1n"
LAT_FLAGS=""; [ "$LAT" = 1 ] && LAT_FLAGS="--lat --latpercent --latpercent9s 2"
# COOLDOWN: wait between a write phase (or prepare) and a following read phase so write caches / SCM tiers can drain.
case "${PREV_PHASE_WROTE:-0}" in 0|1) LAST_PHASE_WROTE=${PREV_PHASE_WROTE:-0} ;; *) LAST_PHASE_WROTE=0 ;; esac
LAST_PHASE_NAME=${PREV_PHASE_NAME:-previous-test}
  return 0
}

# eb <phase-name> <measured:0|1> <hosts-var> <elbencho args...>
# Measured phases also write a time series (<phase>.live: one aggregate row per LIVE_INT ms) for the steady-state
# check, and with several daemons the slowest / fastest daemon (--svcminmax) to make stragglers visible.
# Hosts specifier: VAR (all entries of $VAR in the controller) or VAR:N (first N comma-separated entries).
eb_hosts_arg() {
  case "$1" in
    *:*) printf '"$(printf '\''%%s\\n'\'' "$%s" | cut -d, -f1-%s)"' "${1%:*}" "${1##*:}" ;;
    *)   printf '"$%s"' "$1" ;;
  esac
}
eb_hosts_count() {
  case "$1" in
    *:*) echo "${1##*:}" ;;
    *)   echo "$PODS" ;;
  esac
}
eb_cmd() {
  local name=$1 measured=$2 hv=$3; shift 3
  local extra="--liveint $LIVE_INT"
  if [ "$measured" = 1 ]; then
    extra="$extra $LAT_FLAGS --livecsv $REMOTE_DIR/$name.live $EXTRA_ARGS"
    if [ "$(eb_hosts_count "$hv")" -gt 1 ] 2>/dev/null; then extra="$extra --svcminmax"; fi
  fi
  # data content of every write (prepare included): compressible/dedupable when BLOCKVARPCT < 100
  if [ -n "$BLOCKVARPCT" ] && [[ " $* " == *" -w "* ]]; then extra="$extra --blockvarpct $BLOCKVARPCT"; fi
  printf 'elbencho %s --hosts %s %s --label %q --csvfile %s/%s.csv --resfile %s/%s.txt %s %s' \
    "$S3_AUTH" "$(eb_hosts_arg "$hv")" "$LIVE_FLAGS" "$PROTO/$TEST-$TNAME/$name" "$REMOTE_DIR" "$name" "$REMOTE_DIR" "$name" \
    "$extra" "$(printf '%q ' "$@")"
}
# The command as it runs (LAT flags, EXTRA_ARGS, BLOCKVARPCT included), without the bookkeeping options
# (label, result files, live output). The S3 keys show as $ELBENCHO_S3 (names only, never values), so the
# line can be pasted as it is into the controller pod.
eb_show() {
  local c=$1 s3='$ELBENCHO_S3' sv val
  [ -n "$S3_AUTH" ] && c=${c/"$S3_AUTH"/$s3}
  c=${c/" $LIVE_FLAGS "/ }
  c=$(printf '%s\n' "$c" | sed -E 's/ --(label|csvfile|resfile|livecsv|liveint) [^ ]+//g; s/ --svcminmax//; s/(--s3secret)([ =])("[^"]*"|'\''[^'\'']*'\''|[^ ]+)/\1\2<REDACTED>/g; s/ +/ /g; s/ $//')
  for sv in S3_SECRET_KEY AWS_SECRET_ACCESS_KEY PROM_TOKEN; do
    val=${!sv:-}
    if [ "${#val}" -ge 4 ]; then c=${c//"$val"/<REDACTED>}; fi
  done
  printf '%s\n' "$c"
}
eb_record() {   # eb_record <phase-name> <shown-cmd>
  local name=$1 cmd=$2 cf="$RUN_DIR/commands.sh"
  if [ ! -f "$cf" ]; then
    {
      echo "#!/usr/bin/env bash"
      echo "# elbencho commands shown for $PROTO $TEST-$TNAME ($RUN_ID)"
      echo "# Run inside controller pod $CTL (with ELBENCHO_HOSTS and, for S3, ELBENCHO_S3 set)."
    } > "$cf"
    chmod +x "$cf" 2>/dev/null || true
  fi
  printf '# phase: %s (%s)\n%s\n' "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$cmd" >> "$cf"
}
# WARMUP: before a timed measured phase (--timelimit + --infloop), the same command runs WARMUP s unmeasured.
# The storage leaves its idle state (empty write cache, cold read cache, sleeping CPUs, a cold S3 connection pool)
# and the measured phase starts at full load. Its results are discarded.
eb_warmup() {
  local name=$1 hv=$3 x skip=0 rc=0; shift 3
  local a=()
  for x in "$@"; do
    if [ $skip = 1 ]; then a+=("$WARMUP"); skip=0; continue; fi
    [ "$x" = --timelimit ] && skip=1
    a+=("$x")
  done
  log "phase '$name': ${WARMUP}s warmup with the same load (not measured)"
  CUR_PHASE="$name-warmup"; CUR_HINT=$(quiet_hint "$@")
  # EXTRA_ARGS too: a rate limit (test 19) or another option of the measured phase applies to its warmup as well
  # shown live like the measured phase (a silent warmup of minutes looks like a hang)
  ctl_run "$(eb_cmd "$name-warmup" 0 "$hv" "${a[@]}") $EXTRA_ARGS" 2>&1 | tee -a "$RUN_DIR/console.log" || rc=$?
  ctl "rm -f $REMOTE_DIR/$name-warmup.csv $REMOTE_DIR/$name-warmup.txt" || true
  [ $rc = 0 ] || { warn "warmup of '$name' failed (exit $rc) - see $RUN_DIR/console.log"; tail -5 "$RUN_DIR/console.log" >&2; }
  [ $rc = 0 ] && : > "$RUN_DIR/.warm-$name"   # summary.csv warmup_s: only phases that really had a warmup
  return $rc
}
quiet_hint() {   # why an elbencho run can be quiet before its first live line
  if [[ " $* " == *" --treefile "* ]]; then
    echo "elbencho first sends the object list (treefile) to every daemon, which parses it: no live line until that is done (minutes with millions of entries)"
  else
    echo "elbencho connects to the daemons and starts its threads; live lines follow (or the storage does not answer)"
  fi
}
phase_args_has() {   # phase_args_has <read|write> <args...>
  local kind=$1 a; shift
  for a in "$@"; do
    case "$kind:$a" in
      write:-w|write:--write) return 0 ;;
      read:-r|read:--read|read:--rwmixpct) return 0 ;;
    esac
  done
  return 1
}
run_cooldown() {   # run_cooldown <next-phase-name>
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: run_cooldown called during PLAN=1"; fi
  local next=$1 prev=${LAST_PHASE_NAME:-write} elapsed=0 status=sleep
  [ "$COOLDOWN" -gt 0 ] || return 0
  if [ -z "$COOLDOWN_CMD" ]; then
    log "cooldown: waiting ${COOLDOWN}s after '$prev' before '$next'"
    sleep "$COOLDOWN"
    elapsed=$COOLDOWN
  else
    log "cooldown: polling COOLDOWN_CMD after '$prev' before '$next' (timeout ${COOLDOWN}s)"
    local t0 now rem poll=5
    if [ "$COOLDOWN" -le 10 ]; then poll=1; fi
    status=timeout
    t0=$(date +%s)
    while :; do
      if PROTO="$PROTO" TEST="$TEST" PREV_PHASE="$prev" NEXT_PHASE="$next" \
         PODS="$PODS" NAMESPACE="$NAMESPACE" REL="$REL" \
         STORAGE_CLASS="${STORAGE_CLASS:-}" NFS_SERVER="${NFS_SERVER:-}" S3_ENDPOINT="${S3_ENDPOINT:-}" \
         bash -c "$COOLDOWN_CMD" </dev/null >> "$RUN_DIR/cooldown-cmd.log" 2>&1; then
        now=$(date +%s); elapsed=$(( now - t0 ))
        status=ready
        log "cooldown: COOLDOWN_CMD exited 0 after ${elapsed}s (before '$next')"
        break
      fi
      now=$(date +%s); elapsed=$(( now - t0 ))
      if [ "$elapsed" -ge "$COOLDOWN" ]; then
        warn "cooldown: COOLDOWN_CMD did not exit 0 within ${COOLDOWN}s (before '$next') - continuing"
        break
      fi
      rem=$(( COOLDOWN - elapsed ))
      if [ "$rem" -lt "$poll" ]; then poll=$rem; fi
      sleep "$poll"
    done
  fi
  echo "$elapsed" > "$RUN_DIR/.cool-$next"
  printf '%s\t%s\t%s\t%s\n' "$prev" "$next" "$elapsed" "$status" >> "$RUN_DIR/.cooldowns"
}
eb() {
  local name=$1 measured=$2 hv=$3 rc=0 hcnt is_rd=0 is_wr=0 cmd
  shift 3
  if phase_args_has read "$@"; then is_rd=1; fi
  if phase_args_has write "$@"; then is_wr=1; fi
  # REST (S3 test 18): a pause before every measured PUT / GET / DELETE except the very first one of the matrix
  # (REST_SKIP_FIRST=1 is passed to the first cell), so the storage can finish the work of the previous operation
  if [ "$TEST" = pgd ] && [ "$measured" = 1 ] && [ "${REST:-0}" -gt 0 ] && { [ "${EB_RAN:-0}" = 1 ] || [ "${REST_SKIP_FIRST:-0}" != 1 ]; }; then
    if [ "${PLAN:-0}" = 1 ]; then
      plan_record_step rest rest "$REST" "$REST" "${REST}s" "pause before '$name' (REST=$REST; REST=0 = off)" meas
    else
      rest_pause "$REST" "'$name'"
    fi
  fi
  # only data phases count (mkbucket is not one: the first PUT of the matrix still starts without a pause)
  if [ "$measured" = 1 ] || [ "$is_wr" = 1 ] || [ "$is_rd" = 1 ]; then EB_RAN=1; fi
  if [ "${PLAN:-0}" = 1 ]; then
    local bucket
    bucket=$([ "$measured" = 1 ] && echo meas || echo prep)
    if [ "$is_rd" = 1 ] && [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ]; then
      local cmin=$COOLDOWN cnote="wait ${COOLDOWN}s after '${LAST_PHASE_NAME:-write}' before '$name'"
      local clab="${COOLDOWN}s" cbkt=meas
      if [ "${LAST_PHASE_NAME:-}" = prepare ] || [[ ${LAST_PHASE_NAME:-} == precond* ]]; then cbkt=prep; fi
      if [ -n "$COOLDOWN_CMD" ]; then cmin=0; clab="up to ${COOLDOWN}s"; cnote="poll COOLDOWN_CMD after '${LAST_PHASE_NAME:-write}' before '$name' (timeout ${COOLDOWN}s)"; fi
      plan_record_step cooldown cooldown "$cmin" "$COOLDOWN" "$clab" "$cnote" "$cbkt"
      LAST_PHASE_WROTE=0
    fi
    if [ "$measured" = 1 ] && [ "$WARMUP" -gt 0 ] && [[ " $* " == *" --timelimit "* && " $* " == *" --infloop "* ]]; then
      local x skip=0 wa=() wshown
      for x in "$@"; do
        if [ "$skip" = 1 ]; then wa+=("$WARMUP"); skip=0; continue; fi
        if [ "$x" = --timelimit ]; then skip=1; fi
        wa+=("$x")
      done
      wshown=$(eb_show "$(eb_cmd "$name-warmup" 0 "$hv" "${wa[@]}") $EXTRA_ARGS")
      plan_record_step "$name-warmup" warmup "$WARMUP" "$WARMUP" "${WARMUP}s" "$wshown" meas
    fi
    local tl loop dmin=0 dmax=0 dlabel kind
    IFS='|' read -r tl loop <<< "$(plan_parse_timing "$@")"
    if [ -n "$tl" ] && [ "$loop" = 1 ]; then
      dmin=$tl; dmax=$tl; dlabel="${tl}s"
    elif [ -n "$tl" ]; then
      dmin=0; dmax=$tl; dlabel="up to ${tl}s"
    else
      dlabel="untimed"
      plan_add_untimed "$bucket" "$name"
    fi
    kind=$([ "$measured" = 1 ] && echo measured || echo unmeasured)
    cmd=$(eb_cmd "$name" "$measured" "$hv" "$@")
    plan_record_step "$name" "$kind" "$dmin" "$dmax" "$dlabel" "$(eb_show "$cmd")" "$bucket"
    if [ "$is_wr" = 1 ]; then
      LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$name
    elif [ "$is_rd" = 1 ]; then
      LAST_PHASE_WROTE=0; LAST_PHASE_NAME=$name
    fi
    return 0
  fi
  if [ "$is_rd" = 1 ] && [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ]; then
    run_cooldown "$name"
    LAST_PHASE_WROTE=0
  fi
  hcnt=$(eb_hosts_count "$hv")
  if [ "$measured" = 1 ] && [ "$WARMUP" -gt 0 ] && [[ " $* " == *" --timelimit "* && " $* " == *" --infloop "* ]]; then
    eb_warmup "$name" "$measured" "$hv" "$@" || return $?
  fi
  local shown
  cmd=$(eb_cmd "$name" "$measured" "$hv" "$@")
  shown=$(eb_show "$cmd")
  log "phase '$name': $shown"
  CUR_PHASE=$name; CUR_HINT=$(quiet_hint "$@")
  eb_record "$name" "$shown"
  if [ "$measured" = 1 ]; then CPU_POD_LIMIT=$hcnt cpu_begin elbencho; fi
  ctl_run "$cmd" 2>&1 | tee -a "$RUN_DIR/console.log" || rc=$?
  if [ "$measured" = 1 ]; then CPU_POD_LIMIT=$hcnt cpu_end "$name"; fi
  PROG_OBJ=""; PROG_MIB=""   # a total set for this phase only
  if [ "$rc" = 0 ]; then
    if [ "$is_wr" = 1 ]; then
      LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$name
    elif [ "$is_rd" = 1 ]; then
      LAST_PHASE_WROTE=0; LAST_PHASE_NAME=$name
    fi
  fi
  return $rc
}

# Several elbencho runs that start in the same second, each on its own service instance of every daemon
# (S3 mixes: readers + writers, or one reader and one writer run per object size; test 14: epoch reads + async
# checkpoint). Commands: eb_cmd ... --start '$S'.
# elbencho checks --start only AFTER its setup: connecting to every daemon and, with --treefile, uploading the
# treefile to every daemon, which parses it. With millions of objects in the treefile this takes longer than
# any fixed lead time -> "Defined start time has already passed. Aborting." So a dry run of all commands (the
# same setup, no I/O) times the setup first, and the common start is 2 x that + 10 s ahead (START_DELAY=<s>
# skips the dry run). When one run fails (or misses the start), the others are stopped: one part of a mix must
# not run alone. A missed start is retried with a longer lead time.
# Remote side: NAMES=(phase names) and functions run0 .. runN-1 are defined before this.
MULTI_SH='LG=(); OF=(); for _n in "${NAMES[@]}"; do LG+=("$D/.$_n.log"); OF+=(0); done; LIVEP=0 lc=0
late() { grep -qs "start time has already passed" "${LG[@]}"; }
# live progress (LIVEP=1): the new complete lines of every log, prefixed with the phase name
prog() {
  [ "$LIVEP" = 1 ] || return 0
  local i n
  for i in "${!NAMES[@]}"; do
    n=$(wc -l < "${LG[$i]}" 2>/dev/null || echo 0)
    if [ "$n" -gt "${OF[$i]}" ]; then sed -n "$((OF[$i] + 1)),${n}p" "${LG[$i]}" | sed "s/^/[${NAMES[$i]}] /"; OF[$i]=$n; fi
  done
  return 0
}
# countdown to the common start every 10 s (elbencho itself is silent until then)
cdown() {
  [ "$LIVEP" = 1 ] && [ "$S" -gt 0 ] || return 0
  local n; n=$(date +%s)
  if [ "$n" -lt "$S" ] && [ $((n - lc)) -ge 10 ]; then echo "common start in $((S - n))s (elbencho is setting up the ${#NAMES[@]} runs)"; lc=$n; fi
  return 0
}
nalive() { local p c=0; for p in "${PIDS[@]}"; do kill -0 "$p" 2>/dev/null && c=$((c + 1)); done; echo $c; }
allrun() {   # allrun <start time, 0 = none> [extra elbencho args]
  S=$1; shift
  local i st=0 RC=()
  PIDS=(); lc=$(date +%s)
  for i in "${!NAMES[@]}"; do : > "${LG[$i]}"; OF[$i]=0; "run$i" "$@" > "${LG[$i]}" 2>&1 & PIDS+=($!); done
  while [ "$(nalive)" = "${#PIDS[@]}" ]; do sleep 1; prog; cdown; done
  # the first one(s) ended: a failed one stops all others (elbencho then interrupts its services)
  for i in "${!PIDS[@]}"; do
    if ! kill -0 "${PIDS[$i]}" 2>/dev/null; then wait "${PIDS[$i]}"; RC[$i]=$?; [ "${RC[$i]}" = 0 ] || st=1; fi
  done
  if [ $st = 1 ]; then for i in "${!PIDS[@]}"; do [ -n "${RC[$i]:-}" ] || kill -INT "${PIDS[$i]}" 2>/dev/null; done; fi
  while [ "$(nalive)" != 0 ]; do sleep 1; prog; done
  for i in "${!PIDS[@]}"; do
    if [ -z "${RC[$i]:-}" ]; then wait "${PIDS[$i]}"; RC[$i]=$?; [ "${RC[$i]}" = 0 ] || st=1; fi
  done
  return $st
}
# the rest of all logs (the result tables): all of it without live progress, else only the lines not shown yet
rest() {
  local i
  if [ "$LIVEP" = 1 ]; then
    prog
    for i in "${!NAMES[@]}"; do sed -n "$((OF[$i] + 1)),\$p" "${LG[$i]}" | sed "s/^/[${NAMES[$i]}] /"; done
  else
    cat "${LG[@]}"
  fi
}'
MULTI_DRY='t0=$(date +%s); allrun 0 --dryrun; st=$?; [ $st = 0 ] || cat "${LG[@]}"
echo "setup-seconds $(( $(date +%s) - t0 ))"; rm -f "${LG[@]}"; exit $st'
MULTI_RUN='LIVEP=$LIVEP_ON; echo "${#NAMES[@]} runs start together in ${DELAY}s (live lines: $(printf "[%s] " "${NAMES[@]}"))"; allrun $(( $(date +%s) + DELAY )); st=$?; rest; late && st=75; rm -f "${LG[@]}"; exit $st'
# multi_pre <name suffix> <name> <cmd> ...: the remote definitions (NAMES, run0..runN-1) + MULTI_SH
multi_pre() {
  local sfx=$1 i=0 names="" fns=""; shift
  while [ $# -gt 0 ]; do
    names="$names $(printf '%q' "$1$sfx")"
    fns="$fns"$'\n'"run$i() { exec $2 \"\$@\"; }"
    i=$((i + 1)); shift 2
  done
  printf 'D=%q\nNAMES=(%s)%s\n%s' "$REMOTE_DIR" "$names" "$fns" "$MULTI_SH"
}
eb_pair() { eb_multi "$@"; }   # eb_pair <name-a> <cmd-a> <name-b> <cmd-b>
eb_multi() {   # eb_multi <name-1> <cmd-1> <name-2> <cmd-2> ...   (names: the eb_cmd phase names)
  local delay=$START_DELAY pre out setup what=connect try rc=0 i n all="" names=() cmds=() wr=0 rd=0 tf=0 x
  while [ $# -gt 0 ]; do names+=("$1"); cmds+=("${2//\\\$S/\$S}"); shift 2; done   # the remote shell expands $S
  n=${#names[@]}
  for i in "${!cmds[@]}"; do
    all="$all ${cmds[$i]} "
    [[ " ${cmds[$i]} " == *" -w "* || " ${cmds[$i]} " == *" --write "* ]] && wr=1
    [[ " ${cmds[$i]} " == *" -r "* || " ${cmds[$i]} " == *" --read "* || " ${cmds[$i]} " == *" --rwmixpct "* ]] && rd=1
  done
  [[ $all == *--treefile* ]] && tf=1
  local label="${names[0]}"; for x in "${names[@]:1}"; do label="$label + $x"; done
  local last=${names[$((n - 1))]} wnames=()
  for x in "${names[@]}"; do wnames+=("$x-warmup"); done
  if [ "${PLAN:-0}" = 1 ]; then
    local shown=() tl loop dmin=0 dmax=0 dlabel lmin="" lmax=0 untimed=0
    for i in "${!cmds[@]}"; do shown+=("$(eb_show "${cmds[$i]}")"); done
    if [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ] && [ "$rd" = 1 ]; then
      local cmin=$COOLDOWN clab="${COOLDOWN}s" cbkt=meas cnote="wait ${COOLDOWN}s after '${LAST_PHASE_NAME:-write}' before '${names[0]}'"
      if [ "${LAST_PHASE_NAME:-}" = prepare ] || [[ ${LAST_PHASE_NAME:-} == precond* ]]; then cbkt=prep; fi
      if [ -n "$COOLDOWN_CMD" ]; then cmin=0; clab="up to ${COOLDOWN}s"; cnote="poll COOLDOWN_CMD after '${LAST_PHASE_NAME:-write}' before '${names[0]}' (timeout ${COOLDOWN}s)"; fi
      plan_record_step cooldown cooldown "$cmin" "$COOLDOWN" "$clab" "$cnote" "$cbkt"
      LAST_PHASE_WROTE=0
    fi
    if [ "$WARMUP" -gt 0 ] && [[ ${cmds[0]} == *" --timelimit "* ]]; then
      local wl=()
      for i in "${!cmds[@]}"; do wl+=("${wnames[$i]}" "$(printf '%s' "${shown[$i]}" | sed -E "s/--timelimit [0-9]+/--timelimit $WARMUP/")"); done
      plan_record_multi warmup "$WARMUP" "$WARMUP" "${WARMUP}s" meas "${wl[@]}"
    fi
    # duration: the longest run; a run with --infloop lasts its whole --timelimit
    for i in "${!cmds[@]}"; do
      IFS='|' read -r tl loop <<< "$(plan_parse_timing "${cmds[$i]}")"
      if [ -z "$tl" ]; then untimed=1; continue; fi
      [ "$tl" -gt "$lmax" ] && lmax=$tl
      if [ "$loop" = 1 ] && { [ -z "$lmin" ] || [ "$tl" -gt "$lmin" ]; }; then lmin=$tl; fi
    done
    if [ "$untimed" = 1 ]; then dlabel="untimed"; plan_add_untimed meas "$label"
    else dmin=${lmin:-0}; dmax=$lmax; dlabel=$([ "$dmin" = "$dmax" ] && echo "${dmin}s" || echo "${dmin}s..${dmax}s"); fi
    local ml=()
    for i in "${!cmds[@]}"; do ml+=("${names[$i]}" "${shown[$i]}"); done
    plan_record_multi measured "$dmin" "$dmax" "$dlabel" meas "${ml[@]}"
    if [ "$wr" = 1 ]; then LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$last; fi
    return 0
  fi
  if [ "$LAST_PHASE_WROTE" = 1 ] && [ "$COOLDOWN" -gt 0 ] && [ "$rd" = 1 ]; then
    run_cooldown "${names[0]}"
    LAST_PHASE_WROTE=0
  fi
  local pl=() wl=() sh
  for i in "${!cmds[@]}"; do
    sh=$(eb_show "${cmds[$i]}")
    log "phase '${names[$i]}': $sh"
    eb_record "${names[$i]}" "$sh"
    pl+=("${names[$i]}" "${cmds[$i]}")
    wl+=("${names[$i]}" "$(printf '%s' "${cmds[$i]}" | sed -E "s/--timelimit [0-9]+/--timelimit $WARMUP/; s#$REMOTE_DIR/${names[$i]}\.#$REMOTE_DIR/${names[$i]}-warmup.#g; s# --livecsv [^ ]+##")")
  done
  pre=$(multi_pre "" "${pl[@]}")
  CUR_PHASE=$label; CUR_HINT=$(quiet_hint "$all")
  if [ "$delay" = auto ]; then
    log "timing the setup of the $n runs with a dry run (no I/O)$([ "$tf" = 1 ] && echo ': connect + object list upload to every daemon')"
    CUR_PHASE="dry run of $label"
    out=$(ctl_run "$pre"$'\n'"$MULTI_DRY") || { printf '%s\n' "$out" | tee -a "$RUN_DIR/console.log"; warn "dry run of '$label' failed"; return 1; }
    setup=$(printf '%s\n' "$out" | awk '/^setup-seconds /{print $2}')
    delay=$(( 2 * ${setup:-5} + 10 ))
    [ "$tf" = 1 ] && what="connect + treefile upload to every daemon"
    log "setup of the $n runs ($what) takes ${setup:-?}s -> common start in ${delay}s"
    CUR_PHASE=$label
  fi
  case "$delay" in ''|*[!0-9]*) die "START_DELAY must be auto or a number of seconds" ;; esac
  if [ "$WARMUP" -gt 0 ] && [[ ${cmds[0]} == *" --timelimit "* ]]; then   # all runs together, WARMUP s, results discarded
    log "phases '$label': ${WARMUP}s warmup with the same load (not measured)"
    CUR_PHASE="$label warmup"
    if ctl_run "$(multi_pre -warmup "${wl[@]}")"$'\n'"DELAY=$delay LIVEP_ON=$LIVE"$'\n'"$MULTI_RUN" 2>&1 | tee -a "$RUN_DIR/console.log"; then
      for x in "${names[@]}"; do : > "$RUN_DIR/.warm-$x"; done
    else warn "warmup of '$label' failed - measuring anyway"; fi
    ctl "rm -f $(for x in "${names[@]}"; do printf '%s/%s-warmup.* ' "$REMOTE_DIR" "$x"; done)" || true
  fi
  local conts="elbencho" k
  for k in $(seq 2 "$INSTANCES"); do conts="$conts elbencho-$k"; done
  for try in 1 2 3; do
    rc=0; CUR_PHASE=$label
    # shellcheck disable=SC2086
    cpu_begin $conts
    ctl_run "$pre"$'\n'"DELAY=$delay LIVEP_ON=$LIVE"$'\n'"$MULTI_RUN" 2>&1 | tee -a "$RUN_DIR/console.log" || rc=$?
    if [ "$rc" != 75 ]; then
      CPU_SKIP_S=$delay cpu_end "${names[@]}"
      if [ "$rc" = 0 ] && [ "$wr" = 1 ]; then LAST_PHASE_WROTE=1; LAST_PHASE_NAME=$last; fi
      return $rc
    fi
    [ "$try" = 3 ] && break
    delay=$(( 2 * delay + 10 ))
    warn "a run was not ready at the common start (its setup took longer) - all again with ${delay}s lead time"
    ctl "rm -f $(for x in "${names[@]}"; do printf '%s/%s.csv %s/%s.txt %s/%s.live ' "$REMOTE_DIR" "$x" "$REMOTE_DIR" "$x" "$REMOTE_DIR" "$x"; done)"
  done
  warn "the runs missed their common start 3 times - set START_DELAY=<seconds> (last lead time: ${delay}s)"
  return $rc
}

# Run a shell script in the controller pod and stream its output; returns its exit code.
# DETACH=1: the script runs detached (setsid/nohup) and its output is polled, so a dropped
# kubectl connection (VPN, SSH, laptop sleep) does not stop the benchmark - we just reconnect.
# HEARTBEAT: no phase may look like a hang. elbencho prints nothing while it connects to the daemons, uploads a
# treefile to every one of them (S3 mixes, AI tests: millions of entries take minutes) or waits for a common
# start, so after HEARTBEAT s without new output a status line goes to the screen (stderr: not into console.log).
# CUR_PHASE / CUR_HINT (set by the caller) say what is running and why it can be quiet.
heartbeat_line() {   # heartbeat_line <seconds since start> <seconds without output>
  printf '\033[1;34m[bench]\033[0m ... still running%s: %ss so far, no new output for %ss%s\n' \
    "${CUR_PHASE:+ ($CUR_PHASE)}" "$1" "$2" "${CUR_HINT:+ - $CUR_HINT}" >&2
}
# PROG_OBJ / PROG_MIB (set by the caller for an untimed phase such as prepare): what the phase writes in total.
# Every elbencho live line then also says how far it is: "... 127452 objects; ... [14% of 898904, ~4m left]".
prog_annotate() {
  if [ -z "${PROG_OBJ:-}${PROG_MIB:-}" ]; then cat; return; fi
  awk -v to="${PROG_OBJ:-0}" -v tm="${PROG_MIB:-0}" '
    function dur(s) { s = int(s); return (s >= 3600) ? sprintf("%dh%02dm", s / 3600, s % 3600 / 60) : (s >= 60) ? sprintf("%dm%02ds", s / 60, s % 60) : s "s" }
    { line = $0; add = "" }
    to > 0 && match(line, /: [0-9]+ objects\/s; /) && match(line, /; [0-9]+ objects; /) {
      d = substr(line, RSTART + 2, RLENGTH - 12) + 0; r = line; sub(/^[^:]*: /, "", r); r = r + 0
      add = sprintf("  [%d%% of %d objects%s]", 100 * d / to, to, (r > 0 && d < to) ? ", ~" dur((to - d) / r) " left" : "") }
    add == "" && tm > 0 && match(line, /; [0-9]+ MiB; /) {
      d = substr(line, RSTART + 2, RLENGTH - 8) + 0; r = 0
      if (match(line, / [0-9]+ MiB\/s; /)) r = substr(line, RSTART + 1, RLENGTH - 9) + 0
      add = sprintf("  [%d%% of %d MiB%s]", 100 * d / tm, tm, (r > 0 && d < tm) ? ", ~" dur((tm - d) / r) " left" : "") }
    { print line add; fflush() }'
}
ctl_run() {
  if [ "${PLAN:-0}" = 1 ]; then die "internal error: ctl_run called during PLAN=1"; fi
  local t0 now last beat hb=${HEARTBEAT:-30}
  t0=$(date +%s); last=$t0; beat=$t0
  if [ "$DETACH" != 1 ]; then ctl "mkdir -p $REMOTE_DIR && $1"; return; fi   # attached: the output streams as it comes
  # unique id per call (ctl_run usually runs in a "| tee" subshell, so no shared counter)
  local d=$REMOTE_DIR id="job-$(date +%s)-$RANDOM$RANDOM" off=0 size rc meta down=0 lost=0
  # (only the nohup part goes to the background: a backgrounded "cat" would read /dev/null)
  printf '%s\n' "$1" | $K exec -i "$CTL" -- bash -c "mkdir -p $d && cat > $d/$id.sh && \
    { nohup setsid bash -c 'echo \$\$ > $d/$id.pid; bash $d/$id.sh > $d/$id.out 2>&1; echo \$? > $d/$id.rc' >/dev/null 2>&1 < /dev/null & }" \
    || die "could not start the benchmark in the controller pod"
  [ "$($K exec "$CTL" -- bash -c "wc -c < $d/$id.sh" 2>/dev/null)" -gt 1 ] 2>/dev/null || die "the benchmark script did not reach the controller pod"
  # Ctrl+C here stops the benchmark in the cluster as well (elbencho interrupts its services)
  trap "$K exec $CTL -- bash -c 'kill -INT -- -\$(cat $d/$id.pid) 2>/dev/null' >/dev/null 2>&1; exit 130" INT TERM
  while :; do
    if meta=$($K exec "$CTL" -- bash -c "echo \$(stat -c %s $d/$id.out 2>/dev/null || echo 0) \$(cat $d/$id.rc 2>/dev/null || echo -)" 2>/dev/null); then
      [ $lost = 1 ] && log "connection restored - the benchmark kept running in the cluster"
      lost=0; down=0
      size=${meta% *}; rc=${meta#* }
      now=$(date +%s)
      if [ "$size" -gt "$off" ]; then
        $K exec "$CTL" -- bash -c "tail -c +$((off + 1)) $d/$id.out | head -c $((size - off))" 2>/dev/null | prog_annotate && { off=$size; last=$now; }
      fi
      if [ "$rc" != "-" ] && [ "$off" -ge "$size" ]; then trap - INT TERM; return "$rc"; fi
      if [ "$hb" -gt 0 ] 2>/dev/null && [ $(( now - last )) -ge "$hb" ] && [ $(( now - beat )) -ge "$hb" ]; then
        heartbeat_line "$(( now - t0 ))" "$(( now - last ))"; beat=$now
      fi
    else
      [ $lost = 0 ] && warn "lost the connection to the cluster - the benchmark keeps running there; retrying every ${POLL}s"
      lost=1; down=$((down + POLL))
      [ $down -lt "$RECONNECT_TIMEOUT" ] || die "no connection for ${RECONNECT_TIMEOUT}s - results stay in $CTL:$d"
    fi
    sleep "$POLL"
  done
}
fetch() { # copy result files of this run from the controller
  local f
  # oldest first -> phase order kept; job-* = ctl_run bookkeeping; *tree*.txt = object lists (can be 100s of MiB)
  for f in $(ctl "ls -tr $REMOTE_DIR 2>/dev/null | grep -v -e '^job-' -e 'tree.*\.txt\$'" </dev/null || true); do
    ctl "cat $REMOTE_DIR/$f" </dev/null > "$RUN_DIR/$f"; sleep 0.01
  done
}
# after fetch: the run's folder in the controller pod (results are copied, object lists can be large) is removed,
# so that many runs do not fill the controller's ephemeral storage
remote_cleanup() {
  [ "${KEEP_REMOTE:-0}" = 1 ] && return 0
  ctl "rm -rf $REMOTE_DIR" </dev/null >/dev/null 2>&1 || warn "could not remove $REMOTE_DIR in the controller pod"
  return 0
}
