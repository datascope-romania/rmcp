#!/bin/sh
# Caddy plus a watchdog. This container joins rmcp's network namespace
# (compose `network_mode: service:rmcp`). When rmcp restarts on its own (crash
# + restart policy), Docker gives it a fresh namespace, but this container
# stays in the old, now-empty one: 8090 stops answering and /api can't reach
# rmcp. So: once rmcp's gateway (:8788, listening from the first second of
# startup, unlike the API, which waits for rehydration) stays unreachable
# for ~30 s, exit. The restart policy then re-joins the current namespace.
set -eu

caddy run --config /etc/caddy/Caddyfile --adapter caddyfile &
caddy=$!
trap 'kill "$caddy" 2>/dev/null; exit 0' TERM INT

misses=0
while kill -0 "$caddy" 2>/dev/null; do
  sleep 10
  # Any HTTP status means rmcp is in this namespace; "connection refused" doesn't.
  if wget -q -S -T 3 -O /dev/null http://127.0.0.1:8788/ 2>&1 | grep -q 'HTTP/'; then
    misses=0
  else
    misses=$((misses + 1))
    if [ "$misses" -ge 3 ]; then
      echo "rmcp-admin: rmcp unreachable in this network namespace; exiting to re-join it" >&2
      kill "$caddy" 2>/dev/null || true
      exit 1
    fi
  fi
done
echo "rmcp-admin: caddy exited" >&2
exit 1
