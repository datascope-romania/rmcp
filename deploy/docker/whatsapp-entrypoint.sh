#!/bin/sh
# One WhatsApp account = the Go bridge (whatsmeow, 127.0.0.1:8091) plus the
# Python MCP server (:8092). The MCP server reads the bridge's SQLite store
# directly, so both share /app/whatsapp-bridge/store. If either process exits,
# the container exits and its restart policy brings both back together.
set -eu

cd /app/whatsapp-bridge
/app/bin/whatsapp-bridge &
bridge=$!

cd /app/whatsapp-mcp-server
/app/whatsapp-mcp-server/.venv/bin/python serve_docker.py &
mcp=$!

trap 'kill "$bridge" "$mcp" 2>/dev/null; exit 0' TERM INT

# wait -n is not POSIX: poll until one of the two children is gone.
while kill -0 "$bridge" 2>/dev/null && kill -0 "$mcp" 2>/dev/null; do
  sleep 2
done
echo "whatsapp: a child process exited; stopping the container" >&2
kill "$bridge" "$mcp" 2>/dev/null || true
exit 1
