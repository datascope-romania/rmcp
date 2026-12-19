# rmcp on Docker Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run rmcp (API + gateway + stdio servers), its admin page and the WhatsApp MCP as Docker containers on the host. Images are built on the Mac and shipped.

**Architecture:** Three images (`rmcp`, `rmcp-admin`, `whatsapp`) in one compose project. `rmcp-admin` shares `rmcp`'s network namespace, so it reaches the loopback-only API, and ports `8787`, `8788` and `8090` are published on host loopback from the `rmcp` service. WhatsApp runs one container per account, reached over the compose network.

**Tech Stack:** podman (Mac, `--platform linux/amd64`), Docker 29 + compose on the host, Ubuntu 26.04 + NodeSource Node 22, caddy:2-alpine, golang:1.26 + python/uv.

**Spec:** `docs/superpowers/specs/2026-12-19-docker-deploy-design.md`

## Global Constraints

- No rmcp application code changes.
- Nothing compiles on the host. Images are built on the Mac for `linux/amd64`.
- Published ports bind `127.0.0.1` only: `127.0.0.1:8787:8787`, `127.0.0.1:8788:8788`, `127.0.0.1:8090:8090`.
- Containers run as `1000:1000`.
- rmcp env: `NODE_ENV=production`, `RMCP_API_PORT=8787`, `RMCP_DB_PATH=/data/rmcp.db`, `HOME=/data/home`.
- Host paths: `/srv/rmcp/data`, `/srv/rmcp/packages` (ro, mounted at `/packages`), `/srv/whatsapp/whatsapp-1/store`, `/opt/rmcp-docker/{compose.yaml,.env}`.
- Secrets never enter an image or the repo: the basic-auth hash (`/opt/rmcp-docker/.env`) and `.npmrc` (`/srv/rmcp/data/home/.npmrc`).
- WhatsApp env: `WHATSAPP_BRIDGE_PORT=8091`, `WHATSAPP_API_URL=http://127.0.0.1:8091/api`, `WHATSAPP_MCP_HOST=0.0.0.0`, `WHATSAPP_MCP_PORT=8092`.
- `restart: unless-stopped`; logging `json-file`, `max-size: 10m`, `max-file: 3`.

## Review Focus

- **Native modules staged on the host load in the container** (monday's `isolated-vm`). Expected: monday's `tools/list` works after cutover without a redeploy. Pinned in Task 5's verification.
- **The FastMCP Host-header check rejects `Host: whatsapp-1:8092`.** Expected: `initialize` returns 200. Pinned in Task 3's test.
- **ufw drops container → host `:8123`.** Expected: HA `tools/list` via `host.docker.internal` works. Pinned in Task 5, with a narrow rule as the fix.
- **The WhatsApp container is started without a store or with a wrong mount path.** It must not silently re-pair into a fresh store. The store mount path is asserted in Task 5 before start (the `messages.db` and `whatsapp.db` files exist), and the verification checks for no QR in the logs.
- **The rmcp API is reachable from a WhatsApp container.** Expected: unreachable. Pinned in Task 5.

---

### Task 1: rmcp image

**Files:**
- Create: `deploy/docker/rmcp.Dockerfile`, `.dockerignore`

**Interfaces:**
- Produces: image `rmcp:<sha>` / `rmcp:latest`. Listens on `127.0.0.1:8787` (API) and `0.0.0.0:8788` (gateway) inside its netns, and reads `/data`.

- [ ] **Step 1:** Write `.dockerignore`: `.git`, `node_modules`, `**/node_modules`, `apps/api/data`, `.claude`, `.remember`, `.superpowers`, `.playwright-mcp`, `client_secret*.json`, `.env*`, `deploy/docker/whatsapp/src`.
- [ ] **Step 2:** Write `rmcp.Dockerfile`:
  - Base: `ubuntu:26.04`, with `nodejs` 22 from NodeSource (`ca-certificates curl gnupg`, then the NodeSource 22.x setup).
  - `corepack enable`, `pnpm install --frozen-lockfile`, `pnpm --filter @rmcp/bridge build`.
  - Run as `USER 1000:1000`, with the ENV values from Global Constraints. `/app` stays readable.
  - `CMD ["node_modules/.bin/tsx","apps/api/src/index.ts"]`, `WORKDIR /app`.
- [ ] **Step 3:** Build: `podman build --platform linux/amd64 -f deploy/docker/rmcp.Dockerfile -t rmcp:dev .`. Expected: success.
- [ ] **Step 4:** Smoke-test against an empty data dir: `podman run -d --name rmcp-smoke --platform linux/amd64 -v $SCRATCH/data:/data rmcp:dev`, then `podman exec rmcp-smoke curl -s 127.0.0.1:8787/api/servers`. Expected: `[]`. The logs show `local gateway listening` and `rmcp api listening`. Run `podman exec rmcp-smoke npm -v`. Expected: ≥ 10. Remove the container.
- [ ] **Step 5:** Commit: `feat(deploy): rmcp container image`.

### Task 2: rmcp-admin image

**Files:**
- Create: `deploy/docker/admin.Dockerfile`, `deploy/docker/admin.Caddyfile`

**Interfaces:**
- Consumes: the API at `127.0.0.1:8787` (shared netns, Task 1).
- Produces: image `rmcp-admin`, which listens on `:8090` and requires env `RMCP_ADMIN_USER` and `RMCP_BASIC_AUTH_HASH`.

- [ ] **Step 1:** `admin.Caddyfile`:
  - Global options: `{ admin off  auto_https off }`.
  - Site `:8090`: `basic_auth { {$RMCP_ADMIN_USER} {$RMCP_BASIC_AUTH_HASH} }`, `handle /api/* → reverse_proxy 127.0.0.1:8787`, else `root * /srv/web` + `try_files {path} /index.html` + `file_server`. The same as the LAN site in `deploy/Caddyfile`.
- [ ] **Step 2:** `admin.Dockerfile`: `FROM caddy:2-alpine`, copy `apps/web/dist` → `/srv/web` and the Caddyfile → `/etc/caddy/Caddyfile`, `USER 1000:1000`.
- [ ] **Step 3:** `pnpm --filter @rmcp/web build`, then `podman build --platform linux/amd64 -f deploy/docker/admin.Dockerfile -t rmcp-admin:dev .`.
- [ ] **Step 4:** Smoke-test with a test hash (`caddy hash-password` run in the image), using `--network container:rmcp-smoke` against a running Task 1 container:
  - `curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:8090/` → `401`.
  - With `-u user:pass`, `/` → `200` containing `<div id="root"`.
  - `/api/servers` → `[]`.

  Clean up.
- [ ] **Step 5:** Commit: `feat(deploy): admin page container (caddy, basic auth, /api proxy)`.

### Task 3: whatsapp image

**Files:**
- Create: `deploy/docker/whatsapp.Dockerfile`, `deploy/docker/whatsapp-entrypoint.sh`
- Modify: `.gitignore` (add `deploy/docker/whatsapp/src/`)

**Interfaces:**
- Consumes: the source at `deploy/docker/whatsapp/src/` (an rsync of the host's `~/whatsapp-mcp`, excluding `whatsapp-bridge/store`, `bin`, `.venv`, `__pycache__`, `.git`).
- Produces: image `whatsapp`, with the bridge at `:8091` (loopback) and MCP at `:8092`, and the store at `/app/whatsapp-bridge/store`.

- [ ] **Step 1:** Fetch the source: `rsync -az --delete --exclude ... <user>@<host>:whatsapp-mcp/ deploy/docker/whatsapp/src/`.
- [ ] **Step 2:** Multi-stage Dockerfile:
  - Stage 1: `golang:1.26-trixie`, `CGO_ENABLED=1 go build -o /out/whatsapp-bridge .` in `whatsapp-bridge/`.
  - Stage 2: `python:3.13-slim-trixie` + `uv` (copied from `ghcr.io/astral-sh/uv`).
    - Copy `whatsapp-mcp-server/` → `/app/whatsapp-mcp-server` and run `uv sync --frozen --no-dev` there.
    - The bridge binary goes to `/app/bin/whatsapp-bridge`.
    - `mkdir /app/whatsapp-bridge/store`, `chown -R 1000:1000 /app`, `USER 1000:1000`, and the WhatsApp ENV values from Global Constraints.
- [ ] **Step 3:** `whatsapp-entrypoint.sh`:
  - `cd /app/whatsapp-bridge && /app/bin/whatsapp-bridge &`
  - `cd /app/whatsapp-mcp-server && .venv/bin/python serve_http.py &`
  - `wait -n` then `exit 1`. If either process dies, the container exits and restarts.
- [ ] **Step 4:** Build `whatsapp:dev` for amd64.
- [ ] **Step 5:** Smoke-test with an empty tmp store, on a podman network with alias `whatsapp-1`. The bridge will print a QR; don't scan it. From a curl container: `POST http://whatsapp-1:8092/mcp` initialize with `Host: whatsapp-1:8092`. Expected: HTTP 200 with `serverInfo`. If it's 421 or 403, set `mcp.settings.transport_security` in `serve_http.py` to disable the rebinding check (the server is only reachable inside the compose network), rebuild and re-run. Remove the container and the tmp store.
- [ ] **Step 6:** Commit: `feat(deploy): whatsapp container image (bridge + MCP server)`.

### Task 4: compose file and ship script

**Files:**
- Create: `deploy/docker/compose.yaml`, `deploy/docker/ship.sh`
- Modify: `deploy/README.md` (Docker section, now the Docker path; how to add `whatsapp-N`)

**Interfaces:**
- Consumes: images from Tasks 1–3, tagged `:latest`.
- Produces:
  - `ship.sh [--no-up]`, which builds, transfers and (unless `--no-up`) runs `docker compose up -d` in `/opt/rmcp-docker`.
  - Compose services `rmcp`, `rmcp-admin`, `whatsapp-1`, and network `rmcp`, subnet `172.30.0.0/24`.

- [ ] **Step 1:** `compose.yaml`, per the spec's Layout section:
  - **rmcp:** ports (3, loopback), volumes `/srv/rmcp/data:/data` and `/srv/rmcp/packages:/packages:ro`, `extra_hosts: ["host.docker.internal:host-gateway"]`, network `rmcp`.
  - **rmcp-admin:** `network_mode: "service:rmcp"`, `depends_on: rmcp`, env from `.env` (`RMCP_ADMIN_USER`, `RMCP_BASIC_AUTH_HASH`; write `$` as `$$`, or load via `env_file`).
  - **whatsapp-1:** `/srv/whatsapp/whatsapp-1/store:/app/whatsapp-bridge/store`, network `rmcp`.
  - All services: `user: "1000:1000"`, restart and logging per Global Constraints.
- [ ] **Step 2:** `ship.sh`, sourcing `.env.deploy`:
  - Run `pnpm --filter @rmcp/web build`.
  - rsync the whatsapp source (Task 3 Step 1).
  - Build 3 images, tagged `$(git rev-parse --short HEAD)` and `latest`.
  - `podman save rmcp:latest rmcp-admin:latest whatsapp:latest | ssh … docker load`.
  - rsync `compose.yaml` to `/opt/rmcp-docker/`.
  - Unless `--no-up`, run `docker compose up -d`.
- [ ] **Step 3:** Verify: `podman compose -f deploy/docker/compose.yaml config`, or `docker compose config` on the box after the copy. Expected: valid, with no unresolved variables except the `.env` ones.
- [ ] **Step 4:** Commit: `feat(deploy): compose project and Docker ship script for the host`.

### Task 5: Cutover on the host

Runbook steps, each run over ssh and checked before the next.

- [ ] **Step 1:** `bash deploy/docker/ship.sh --no-up`. Expected: `docker images` on the box lists all three.
- [ ] **Step 2:** Prepare `/opt/rmcp-docker/.env` from the hash in `/etc/systemd/system/caddy.service.d/override.conf` (`RMCP_ADMIN_USER=<admin user>`), mode 600.
- [ ] **Step 3:** Record the baseline: `GET /api/servers` (name + status) → `/tmp/pre-cutover.json` on the box.
- [ ] **Step 4:** Stop the old processes:
  - `sudo systemctl stop rmcp`, `sudo systemctl disable rmcp`.
  - `systemctl --user stop whatsapp-mcp whatsapp-bridge`, then `disable` them.
- [ ] **Step 5:** Move the data. Create `/srv/rmcp/{data,packages}` and `/srv/whatsapp/whatsapp-1` (owned 1000:1000), then:
  - `mv /opt/rmcp/apps/api/data/{rmcp.db*,local} /srv/rmcp/data/`
  - `cp /opt/rmcp/apps/api/data/tarballs/* ~/rmcp-pkgs/* /srv/rmcp/packages/`
  - `mv ~/whatsapp-mcp/whatsapp-bridge/store /srv/whatsapp/whatsapp-1/store`
  - `mkdir -p /srv/rmcp/data/home`, `cp ~/.npmrc` there (mode 600), and `cp -a ~/.mcp-telegram /srv/rmcp/data/home/`, without `daemon.sock`/`daemon.lock`.

  Assert that `/srv/whatsapp/whatsapp-1/store/{messages.db,whatsapp.db}` exist.
- [ ] **Step 6:** Caddy: back up `/etc/caddy/Caddyfile`, remove the `127.0.0.1:8090` site, then `caddy validate` and `systemctl reload caddy`. Expected: `ss -ltn` shows no 8090 listener.
- [ ] **Step 7:** `cd /opt/rmcp-docker && docker compose up -d`. Expected: 3 containers up. rmcp's logs show the gateway and API listening, with no rehydration errors.
- [ ] **Step 8:** Config changes via `127.0.0.1:8787` (PUT config preserving the headers' secret flags):
  - home-assistant → `http://host.docker.internal:8123/api/mcp`.
  - whatsapp → `http://whatsapp-1:8092/mcp`.
  - icloud-mail, gchat-rest, moodle `version` → `/packages/<file>` (keeping the `file:` prefix where present).
  - telegram secret `TELEGRAM_SESSION_PATH` → `/data/home/.mcp-telegram/session`.

  Then redeploy each of these six, and wait for `deployed`.
- [ ] **Step 9:** Verify, per the spec's Verification section:
  - Every pre-cutover `deployed` server is `deployed` again.
  - Each one's `tools/list` via `127.0.0.1:8788/<id>` with its bearer returns tools.
  - HA works. If it doesn't, check ufw and add `ufw allow from 172.30.0.0/24 to any port 8123 proto tcp`.
  - whatsapp: no QR in the logs, and a `list_chats` call returns data.
  - telegram: a tool call returns data.
  - Public: OAuth discovery returns 200 and `/` returns 403.
  - Tailnet: the admin URL returns 401 without credentials.
  - `docker exec whatsapp-1 python -c` connecting to `rmcp:8787` fails.
- [ ] **Step 10:** Update `~/.mcp-telegram-login.sh`'s DB path to `/srv/rmcp/data/rmcp.db`.
- [ ] **Step 11:** If any critical check fails and isn't fixable quickly, roll back per the spec.

### Task 6: Wrap-up

- [ ] **Step 1:** Ask the user before rebooting the host. After the reboot, re-run Task 5 Step 9's checks.
- [ ] **Step 2:** Push `main`.
- [ ] **Step 3:** Update memory: the box layout and the new deploy path.
