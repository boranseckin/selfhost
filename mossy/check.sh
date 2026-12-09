#!/bin/bash
# Report this host's container health to healthchecks.io (run every 5 min by docker-check.timer).
#
# Fails when a container is not running, is unhealthy, or was restarted by its restart policy
# since the last run (crash loops, e.g. copyparty's vc-exit). If this stops running at all,
# healthchecks.io alerts on the missing ping.
#
# Same script in every host folder; needs healthcheck.secret next to it:
#   HC_CONTAINERS_URL=https://hc-ping.com/<uuid>
set -uo pipefail

DIR="$(dirname "$(readlink -f "$0")")"
# shellcheck source=/dev/null
source "$DIR/healthcheck.secret"
STATE="${STATE_DIRECTORY:-/var/lib/docker-check}/restarts"
mkdir -p "$(dirname "$STATE")"

ping_hc() {  # $1: "" for success, "/fail" for failure; stdin: message
  curl -fsS -m 10 --retry 3 --data-binary @- "${HC_CONTAINERS_URL}$1" > /dev/null
}

not_ok() {   # containers that are not running, or running but unhealthy
  docker ps -a --format '{{.Names}}\t{{.State}}\t{{.Status}}' |
    awk -F'\t' '$2 != "running" || $3 ~ /\(unhealthy\)/ { print $1 ": " $3 }'
}

if ! docker info > /dev/null 2>&1; then
  echo "docker daemon is not responding" | ping_hc /fail
  exit 1
fi

problems=$(not_ok)
if [ -n "$problems" ]; then
  sleep 60   # ride out deploys and watchtower updates before alerting
  problems=$(not_ok)
fi

# restarts by the restart policy since the last run, tracked per container ID
# (a container recreated by compose or watchtower gets a new ID and starts at 0)
declare -A before=()
if [ -f "$STATE" ]; then
  while read -r id count; do before[$id]=$count; done < "$STATE"
fi
restarts=""
ids=$(docker ps -aq)
: > "$STATE.new"
if [ -n "$ids" ]; then
  # shellcheck disable=SC2086
  while read -r id name count; do
    echo "$id $count" >> "$STATE.new"
    if [ -n "${before[$id]:-}" ] && [ "$count" -gt "${before[$id]}" ]; then
      restarts+="${name#/}: restarted $((count - before[$id]))x in the last 5 min"$'\n'
    fi
  done < <(docker inspect --format '{{.Id}} {{.Name}} {{.RestartCount}}' $ids)
fi
mv "$STATE.new" "$STATE"

report=$(printf '%s\n%s' "$problems" "$restarts" | sed '/^$/d')
if [ -n "$report" ]; then
  printf '%s\n' "$report" | ping_hc /fail
else
  echo "$(docker ps -q | wc -l) containers running, all healthy" | ping_hc ""
fi
