#!/usr/bin/env bash
# Build rmcp's three images on this machine (linux/amd64, podman), load them on
# the host, and (unless --no-up) restart the compose project there.
# Run from anywhere in the repo. Reads RMCP_HOST / RMCP_SSH_KEY from .env.deploy
# like deploy/ship.sh.
#
#   bash deploy/docker/ship.sh           # build, load, docker compose up -d
#   bash deploy/docker/ship.sh --no-up   # build and load only
#
# Host layout (see deploy/README.md): /opt/rmcp-docker/{compose.yaml,admin.env},
# /srv/rmcp/{data,packages}, /srv/whatsapp/<account>/store.
set -euo pipefail
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

UP=1
[ "${1:-}" = "--no-up" ] && UP=0

if [ -f .env.deploy ]; then
  # shellcheck disable=SC1091
  . ./.env.deploy
fi
HOST="${RMCP_HOST:?set RMCP_HOST=user@host, or put it in .env.deploy}"
KEY="${RMCP_SSH_KEY:-$HOME/.ssh/id_ed25519}"
COMPOSE_DIR="${RMCP_COMPOSE_DIR:-/opt/rmcp-docker}"
WA_SRC="${RMCP_WHATSAPP_SRC:-whatsapp-mcp}"   # path on the host, relative to its home
SSH=(ssh -i "$KEY" "$HOST")

SHA=$(git rev-parse --short HEAD)
git diff --quiet HEAD || echo "warning: uncommitted changes go into images tagged $SHA" >&2

echo "==> build web UI and bridge bundle natively"
pnpm --filter @rmcp/web build
pnpm --filter @rmcp/bridge build   # esbuild can't run under amd64 emulation

echo "==> fetch whatsapp-mcp source from $HOST:~/$WA_SRC"
mkdir -p deploy/docker/whatsapp/src
rsync -az --delete -e "ssh -i $KEY" \
  --exclude whatsapp-bridge/store --exclude bin --exclude .venv --exclude __pycache__ \
  --exclude .git --exclude whatsapp-mcp-server/tests \
  "$HOST:$WA_SRC/" deploy/docker/whatsapp/src/

build() { # name dockerfile context
  echo "==> build $1:$SHA"
  podman build --platform linux/amd64 -f "$2" -t "localhost/$1:$SHA" -t "localhost/$1:latest" "$3"
}
build rmcp deploy/docker/rmcp.Dockerfile .
build rmcp-admin deploy/docker/admin.Dockerfile .
build whatsapp deploy/docker/whatsapp.Dockerfile deploy/docker

IMAGES=()
for i in rmcp rmcp-admin whatsapp; do IMAGES+=("localhost/$i:$SHA" "localhost/$i:latest"); done
echo "==> load images on $HOST"
podman save -m --format docker-archive "${IMAGES[@]}" | gzip -1 | "${SSH[@]}" docker load

echo "==> copy compose.yaml to $HOST:$COMPOSE_DIR"
rsync -az -e "ssh -i $KEY" deploy/docker/compose.yaml "$HOST:$COMPOSE_DIR/compose.yaml"

if [ "$UP" = 1 ]; then
  echo "==> docker compose up -d"
  "${SSH[@]}" "cd '$COMPOSE_DIR' && docker compose up -d && docker compose ps"
fi
echo "ship OK ($SHA)"
