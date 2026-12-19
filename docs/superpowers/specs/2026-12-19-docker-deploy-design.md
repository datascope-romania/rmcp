# rmcp on Docker: design

Date: 2026-12-19. Status: awaiting approval.

## Intent

Move everything rmcp runs on the host (the control plane, its local MCP gateway, the admin page, and the WhatsApp MCP) from systemd units and host processes into Docker containers. The user is reconfiguring the host (Tailscale services, Caddy trimmed to the public site, ufw on), and wants rmcp packaged the same way. They also expect to add a **second WhatsApp account**, so WhatsApp must be a unit you can copy.

Images are **built on the Mac** (`linux/amd64`, podman) and shipped to the host. Nothing gets compiled on the box, which has 1.6 GiB RAM: a native build there once ran it out of memory and silently undeployed servers.

## Goals

- Three images: `rmcp`, `rmcp-admin`, `whatsapp`. One compose project on the host.
- The public surface is unchanged. Host Caddy keeps proxying the public host to `127.0.0.1:8788`, and `svc:rmcp` keeps pointing at `127.0.0.1:8090`. Neither needs config changes.
- Two persistent mounts for rmcp: **data** (SQLite DB + staging of local servers) and **packages** (tarballs, read-only).
- One WhatsApp container per account, each with its own store. The current account moves over with its store (no re-pairing).
- The HA connector is fixed. It points at local HA via `host.docker.internal`.
- A repeatable ship command from the Mac.

## Non-goals

- No rmcp application code changes. The API stays loopback-only, and API and gateway stay in one process. Splitting them would mean re-architecting rmcp: deploys mount handlers into the in-process gateway, and that process owns the stdio children.
- No registry. Images travel by `save | ssh | docker load`.
- No change to Home Assistant, Tailscale services, or the public Caddy site.
- No Lambda-target work. The box still has no AWS creds.

## Anti-goals

- A cutover that undeploys or breaks servers that work today, or loses the WhatsApp pairing or message history.
- Exposing the unauthenticated rmcp API (`:8787`) to anything beyond host loopback and the admin container.
- Compiling native modules on the box.

## Approaches considered

1. **One container for everything rmcp, with the admin page inside it.** Needs new code in rmcp to serve the static UI and do basic auth. Rejected: it adds auth code for no gain.
2. **rmcp + a separate admin container + one WhatsApp container per account. Chosen.** The admin page is static files plus a login, which a tiny Caddy container does with zero rmcp code. WhatsApp is the thing the user will multiply.
3. **Split API from gateway into separate containers.** Rejected (see Non-goals).

## Layout

```
host Caddy  the public host ─────────► 127.0.0.1:8788 ─┐
tailscale   svc:rmcp ───────────► 127.0.0.1:8090 ─┤   (both published by the rmcp service)
ssh ops     ────────────────────► 127.0.0.1:8787 ─┘
docker compose project "rmcp"
  rmcp         node, API :8787 (binds 127.0.0.1 inside the netns), gateway :8788, stdio children
               /srv/rmcp/data  → /data      (rw)  RMCP_DB_PATH=/data/rmcp.db, staging in /data/local
               /srv/rmcp/packages → /packages (ro)
               extra_hosts host.docker.internal:host-gateway
  rmcp-admin   caddy:2-alpine, network_mode: "service:rmcp"
               listens :8090, basic_auth <admin user>, /api/* → 127.0.0.1:8787, else static web/dist
  whatsapp-1   bridge (Go, :8091) + MCP server (Python, :8092, 0.0.0.0), same container
               /srv/whatsapp/whatsapp-1/store → bridge store (rw)
               reached by rmcp at http://whatsapp-1:8092/mcp on the compose network
```

**rmcp-admin shares rmcp's network namespace.** That's why it reaches the API at `127.0.0.1:8787` with no code change. It's also why the API stays invisible to the WhatsApp containers: the API binds the namespace's loopback, and they live in their own namespaces. A consequence: `rmcp-admin`'s port `8090` is published on the `rmcp` service (`127.0.0.1:8090:8090`), not on `rmcp-admin`.

## Images

### rmcp
- Base: **Ubuntu 26.04 + Node 22**, matching the host (glibc 2.43, Node ABI 127). Then the native modules already staged in `/data/local` (e.g. monday's `isolated-vm` prebuild) load unchanged, and nothing gets reinstalled at cutover.
- Contents: the repo with `pnpm install --frozen-lockfile`, the bridge built (`packages/bridge/dist/index.mjs`, which the API requires at startup), and `tsx` as the runtime, the same as the systemd unit (`tsx apps/api/src/index.ts`).
- `npm` must be on PATH, because staging runs `npm install` at deploy time.
- **`HOME=/data/home`**, so per-user state survives in the data mount without a third mount. It holds:
  - `.npmrc`: a private scoped-registry token, copied from `~/.npmrc`. jira, confluence, gitlab and outlook can't be redeployed without it. Box-only and never in an image.
  - `.mcp-telegram/`: the Telegram session, copied from `~/.mcp-telegram/`.
  - `.npm/`: the npm cache, persisted so `prebuild-install` finds warmed prebuilts.
- Runs as **uid:gid 1000:1000**. That's the admin user, who owns the data and the WhatsApp store today, so no chown is needed. On the box, rmcp runs as uid 1000 (not the `rmcp` user the repo's unit file mentions).
- Env: `NODE_ENV=production`, `RMCP_API_PORT=8787`, `RMCP_DB_PATH=/data/rmcp.db`, `HOME=/data/home`.

### rmcp-admin
- `caddy:2-alpine` with `apps/web/dist` baked in (built on the Mac by `pnpm --filter @rmcp/web build`, as `ship.sh` does today) and a Caddyfile modelled on the LAN site in `deploy/Caddyfile`.
- The bcrypt hash comes from an env file that lives **only on the box**, never in the repo. The value is the one currently in `/etc/systemd/system/caddy.service.d/override.conf` (`RMCP_BASIC_AUTH_HASH`).

### whatsapp
- Source: the box's `~/whatsapp-mcp` checkout (upstream `verygoodplugins/whatsapp-mcp`), **including its local modifications** (modified `go.mod`/`go.sum`, untracked `whatsapp-mcp-server/serve_http.py`). The ship script rsyncs it to a gitignored folder in this repo before building. It excludes `store/`, `bin/`, `.venv/` and `__pycache__/`.
- Multi-stage. The Go build of the bridge needs CGO for SQLite, built under `--platform linux/amd64`. The runtime has Python + `uv` with the server's locked deps.
- One entrypoint starts both processes. If either exits, the container exits and `restart: unless-stopped` brings both back.
- Keep the path layout the Python server expects for the bridge store (it defaults to `../whatsapp-bridge/store`), or set it explicitly by env if the code supports that.
- Env, mirroring the systemd user units: `WHATSAPP_BRIDGE_PORT=8091`, `WHATSAPP_API_URL=http://127.0.0.1:8091/api`, `WHATSAPP_MCP_HOST=0.0.0.0`, `WHATSAPP_MCP_PORT=8092`.
- **Check**: FastMCP's streamable-HTTP host-header / DNS-rebinding protection must accept `Host: whatsapp-1:8092`. If it rejects it (421/403), allow the compose hostnames in `serve_http.py`.
- **Adding account N**: copy the `whatsapp-1` service as `whatsapp-N` with store `/srv/whatsapp/whatsapp-N/store`, start it, pair it via the QR in `docker logs -f whatsapp-N`, then add an rmcp http server pointing at `http://whatsapp-N:8092/mcp`.

## Host layout

- `/srv/rmcp/data`: moved from `/opt/rmcp/apps/api/data` (`rmcp.db*`, `local/`). Same filesystem, so `mv` is instant.
- `/srv/rmcp/packages`: the contents of `/opt/rmcp/apps/api/data/tarballs/` plus `~/rmcp-pkgs/`.
- `/srv/whatsapp/whatsapp-1/store`: moved from `~/whatsapp-mcp/whatsapp-bridge/store` (1.5 GB).
- `/opt/rmcp-docker/`: `compose.yaml` and the box-only `.env` (basic-auth hash).

## Config changes inside rmcp (via its API after cutover)

- **home-assistant** url → `http://host.docker.internal:8123/api/mcp`.
- **whatsapp** url → `http://whatsapp-1:8092/mcp`.
- **icloud-mail**, **gchat-rest**, **moodle**: `version` paths → `/packages/<file>.tgz`, keeping each one's existing form (`file:` prefix or bare path). Redeploy each.
- **telegram**: secret `TELEGRAM_SESSION_PATH` → `/data/home/.mcp-telegram/session`, via `PUT /api/servers/:id/secrets/TELEGRAM_SESSION_PATH`. Redeploy it.
- All other servers: no change. Rehydration at startup re-mounts them from `/data/local`.
- Host helper `~/.mcp-telegram-login.sh` reads the DB at `/opt/rmcp/apps/api/data/rmcp.db`. Point it at `/srv/rmcp/data/rmcp.db`. A later re-login has to write the session where the container reads it, so run it via `docker exec`, or write into `/srv/rmcp/data/home/.mcp-telegram/`.

## Host changes

- Stop and disable `rmcp.service`, and the user units `whatsapp-bridge.service` and `whatsapp-mcp.service`. Keep their unit files for rollback.
- Host Caddy: remove the `127.0.0.1:8090` admin site, which would collide with the container's published port. Back up first, the same way earlier edits were backed up.
- ufw: traffic from the rmcp compose network to host `:8123` (HA via `host.docker.internal`) arrives on the host INPUT chain. If ufw blocks it, add a narrow allow from that network's subnet to port 8123 only. Pin the subnet in `compose.yaml` so the rule stays valid.
- The Docker daemon is already enabled. Containers use `restart: unless-stopped`, and logs use `json-file` with rotation (e.g. 10 MB × 3).

## Ship command (Mac)

`deploy/docker/ship.sh`, reading `.env.deploy` like `deploy/ship.sh`:
1. `pnpm --filter @rmcp/web build`.
2. rsync the host's `~/whatsapp-mcp` source into the gitignored build folder (with the excludes above).
3. `podman build --platform linux/amd64` the three images, tagged with the git short sha and `latest`.
4. `podman save | ssh … docker load`.
5. rsync `deploy/docker/compose.yaml` to `/opt/rmcp-docker/`, then `docker compose up -d`.

The first run (the cutover) is a one-time runbook, not part of the routine ship.

## Cutover runbook (one-time)

1. Ship the images (steps 1 to 4), without starting them.
2. Stop the `rmcp` and WhatsApp units. Move the data, packages and store into `/srv`. Create `/srv/rmcp/data/home/` with copies of `~/.npmrc` and `~/.mcp-telegram/`. Remove the Caddy 8090 site.
3. `docker compose up -d`.
4. Apply the config changes above and redeploy the touched servers.
5. Verify (below). If anything critical fails, roll back.

## Verification

- `GET /api/servers`: every server that was `deployed` before is `deployed` now. Outlook was already `undeployed`.
- For each deployed server, `tools/list` through the gateway on `127.0.0.1:8788` returns tools. Notably: monday (native module), HA, whatsapp, and the three tarball servers.
- telegram: still logged in (a tool call returns data, not a login prompt).
- Public: `https://<public-host>/.well-known/oauth-authorization-server` returns 200, `/` returns 403, and an OAuth'd Claude connector still works (tokens live in the DB, so it shouldn't need reconnecting).
- Tailnet: the tailnet admin URL asks for the login, and the UI lists the servers after login.
- WhatsApp: still paired (no QR in the logs), and a message search returns recent history.
- From the whatsapp container, `127.0.0.1:8787`/the rmcp API isn't reachable.
- Reboot the host (with the user's OK) and confirm everything comes back.

## Rollback

`docker compose down`, move the dirs back to their old paths, restore the old `version` paths and URLs for the edited servers, re-enable the three units, and restore the Caddy 8090 site from backup. The DB is the same file throughout, so OAuth clients and tokens survive both directions.

## Left to the builder

- The exact Node 22 install on the Ubuntu 26.04 base (Ubuntu's own package if it's 22.x, else NodeSource).
- The whatsapp entrypoint (shell `wait -n`, or a minimal supervisor).
- Whether to keep `deploy/ship.sh` and the systemd unit in the repo as a documented non-Docker path. Proposal: keep both, and mark Docker as the Docker path in `deploy/README.md`.
