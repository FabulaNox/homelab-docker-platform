#!/bin/bash
# tier-preflight.sh - before `docker compose up`, remove any FOREIGN container
# squatting a tier's managed container_name(s). Idempotent. Circuit-breaker
# against a persistent recreator (re-squat speed = trip signal).
#
# Usage: tier-preflight.sh <compose-project> <container-name> [<container-name>...]
set -euo pipefail

PROJECT="${1:?usage: tier-preflight.sh <project> <name...>}"; shift
STATE_DIR="${TIER_PREFLIGHT_STATE:-/var/lib/tier-preflight}"
WINDOW="${TIER_PREFLIGHT_WINDOW:-600}"     # s; attempts older than this decay
MAX_RESQUATS="${TIER_PREFLIGHT_MAX:-3}"    # removals within window before tripping
SETTLE="${TIER_PREFLIGHT_SETTLE:-2}"       # s to wait to catch a fast re-squat

# tier0 is foundational (LAN internet is protected independently by a failover on
# the router), so a trip logs CRITICAL and exits 0 (do no harm). Leaf tiers fail loud.
case "$PROJECT" in tier0) TRIP_EXIT=0 ;; *) TRIP_EXIT=1 ;; esac

mkdir -p "$STATE_DIR"
log() { echo "tier-preflight[$PROJECT]: $*"; }
cid_for()  { docker ps -aq --filter "name=^/${1}$" 2>/dev/null; }
proj_of()  { docker inspect "$1" --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true; }

recent_attempts() {  # prune decayed entries, print remaining count
  local f="$STATE_DIR/$1" now; now=$(date +%s)
  [ -f "$f" ] || { echo 0; return; }
  awk -v now="$now" -v win="$WINDOW" '($1 > now-win)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  awk 'END{print NR+0}' "$f"
}
record_attempt() { date +%s >> "$STATE_DIR/$1"; }

trip() {  # $1=name $2=cid
  local sproj simg
  sproj=$(proj_of "$2"); simg=$(docker inspect "$2" --format '{{.Config.Image}}' 2>/dev/null || echo '?')
  log "CRITICAL persistent squatter on '$1' (project='${sproj:-<none>}' image='$simg'): recreator active, not removing again. Disable the recreator. exit=$TRIP_EXIT"
  exit "$TRIP_EXIT"
}

for name in "$@"; do
  while :; do
    cid=$(cid_for "$name"); [ -z "$cid" ] && break          # name free -> done
    sproj=$(proj_of "$cid")
    [ "$sproj" = "$PROJECT" ] && break                       # our own -> compose adopts it
    if [ "$(recent_attempts "$name")" -ge "$MAX_RESQUATS" ]; then trip "$name" "$cid"; fi
    log "removing foreign '$name' (project='${sproj:-<none>}')"
    docker rm -f "$cid" >/dev/null
    record_attempt "$name"
    sleep "$SETTLE"                                          # let an active recreator re-squat, then re-check
  done
done
exit 0
