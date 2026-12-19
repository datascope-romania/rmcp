# rmcp admin page: the static web UI behind basic auth, proxying /api to rmcp.
# Needs RMCP_ADMIN_USER and RMCP_BASIC_AUTH_HASH (bcrypt) at runtime.
# Build after `pnpm --filter @rmcp/web build`:
#   podman build --platform linux/amd64 -f deploy/docker/admin.Dockerfile -t rmcp-admin .
FROM docker.io/library/caddy:2-alpine
COPY deploy/docker/admin.Caddyfile /etc/caddy/Caddyfile
COPY apps/web/dist /srv/web
COPY --chmod=0755 deploy/docker/admin-entrypoint.sh /usr/local/bin/admin-entrypoint.sh
ENV XDG_DATA_HOME=/tmp XDG_CONFIG_HOME=/tmp
USER 1000:1000
EXPOSE 8090
ENTRYPOINT ["/usr/local/bin/admin-entrypoint.sh"]
CMD []
