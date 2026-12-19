# Deployment artifacts

Files for running rmcp on a Linux host behind Caddy. The full walkthrough —
prerequisites, rollout order, TLS, Basic Auth, health checks — is in
[`docs/self-hosting.md`](../docs/self-hosting.md).

| File | What it is |
|---|---|
| `provision.sh` | Idempotent host setup: build tools, Node 22, Caddy, install dir, swap. Run **on the host**. |
| `ship.sh` | Builds the web UI locally, rsyncs the tree to the host, installs deps and builds the bridge there. Run **from the repo root**. |
| `rmcp.service` | systemd unit for the control plane. Install to `/etc/systemd/system/`. |
| `Caddyfile` | Two vhosts: public MCP endpoints (auto-TLS) and a LAN-only management UI behind Basic Auth. Install to `/etc/caddy/Caddyfile`. |

Every host-specific value — hostname, user, install path, SSH key, Basic Auth
credentials — comes from the environment. Nothing here is checked in.

## Docker (alternative to the systemd install)

`docker/` runs the same control plane as containers. The images are built on
your workstation for `linux/amd64` (podman), so nothing compiles on a small
host.

| File | What it is |
|---|---|
| `docker/rmcp.Dockerfile` | Control plane: API (loopback of its own network namespace), MCP gateway, stdio servers. Ubuntu + NodeSource Node 22; no compiler at runtime. |
| `docker/admin.Dockerfile` + `admin.Caddyfile` | The management UI behind Basic Auth, proxying `/api` to the API. Runs in the `rmcp` container's network namespace. |
| `docker/whatsapp.Dockerfile` + `whatsapp-entrypoint.sh` + `whatsapp-serve.py` | Optional: one container per WhatsApp account ([whatsapp-mcp](https://github.com/verygoodplugins/whatsapp-mcp) bridge + MCP server). |
| `docker/compose.yaml` | The project. Publishes 8788 (gateway) and 8090 (UI) on host loopback only; put Caddy or similar in front. The API is reachable only through the UI or `docker exec`. |
| `docker/ship.sh` | Build, `docker load` on the host over ssh, `docker compose up -d`. Run **from the repo**. |

Host layout: `/opt/rmcp-docker/{compose.yaml,admin.env}`, `/srv/rmcp/data`
(SQLite DB, server staging, and `home/` with e.g. `.npmrc`), `/srv/rmcp/packages`
(tarballs, mounted read-only at `/packages`), `/srv/whatsapp/<account>/store`.
`admin.env` holds `RMCP_ADMIN_USER` and `RMCP_BASIC_AUTH_HASH`
(`caddy hash-password`); keep it mode 600 and out of git.

**Another WhatsApp account:** copy the `whatsapp-1` service in `compose.yaml`
as `whatsapp-N`, with its own store path and `WHATSAPP_MCP_ALLOWED_HOSTS:
"whatsapp-N:8092"` (without it the MCP server answers 421). Then run
`docker compose up -d whatsapp-N`, scan the QR from
`docker logs -f rmcp-whatsapp-N-1`, and add an rmcp `http` server at
`http://whatsapp-N:8092/mcp`.

**Reaching services on the host** (e.g. Home Assistant with host networking):
use `http://host.docker.internal:<port>`. A host firewall must allow the
compose subnet (`172.30.0.0/24`) to that port.
