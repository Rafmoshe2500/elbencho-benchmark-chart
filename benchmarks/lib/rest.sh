# REST: a pause between two consecutive tests, so that the storage can finish the background work of the previous
# test (metadata updates, garbage collection, deletes, dedup / compression) before the next one is measured.
#   S3 test 18 (matrix): before every measured PUT / GET / DELETE except the very first one (default 600 s)
#   run-suite.sh:        before every test except the first one (default 600 s)
# REST=0 turns it off. Sourced by run.sh and run-suite.sh.

_rest_log() {
  if declare -F log >/dev/null 2>&1; then log "$*"; else printf '[suite] %s\n' "$*" >&2; fi
}

# rest_check <value>: dies (or exits) unless the value is a whole number of seconds
rest_check() {
  if [[ ${1:-} =~ ^[0-9]+$ ]]; then return 0; fi
  if declare -F die >/dev/null 2>&1; then die "REST must be a whole number of seconds >= 0 (0 = off), got '${1:-}'"; fi
  printf 'ERROR: REST must be a whole number of seconds >= 0 (0 = off), got %s\n' "'${1:-}'" >&2
  exit 1
}

# rest_pause <seconds> <what comes next>
rest_pause() {
  local s=$1 next=$2 left step
  [ "$s" -gt 0 ] || return 0
  _rest_log "rest: ${s}s before $next so the storage can finish the previous test (REST=$s; REST=0 = off)"
  left=$s
  while [ "$left" -gt 0 ]; do
    step=60
    if [ "$left" -lt "$step" ]; then step=$left; fi
    sleep "$step"
    left=$((left - step))
    if [ "$left" -gt 0 ] && [ $((left % 300)) -eq 0 ]; then _rest_log "rest: ${left}s left"; fi
  done
  return 0
}
