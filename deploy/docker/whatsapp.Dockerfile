# One WhatsApp account: whatsmeow bridge + MCP server (streamable HTTP :8092).
# Source: the host's ~/whatsapp-mcp checkout (upstream verygoodplugins/whatsapp-mcp
# plus local changes), rsynced to deploy/docker/whatsapp/src by ship.sh.
# The store (session + message history) is a volume at /app/whatsapp-bridge/store.
#
#   podman build --platform linux/amd64 -f deploy/docker/whatsapp.Dockerfile -t whatsapp deploy/docker
#
# The bridge is cross-compiled on the build machine's native platform: the Go
# toolchain crashes under amd64 emulation on Apple Silicon. go-sqlite3 needs
# CGO, hence the cross C compiler. Both stages are Debian trixie, so the
# binary's glibc matches the runtime.

FROM --platform=$BUILDPLATFORM docker.io/library/golang:1.26-trixie AS bridge
ARG TARGETARCH
RUN apt-get update \
 && apt-get install -y --no-install-recommends gcc-x86-64-linux-gnu libc6-dev-amd64-cross \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY whatsapp/src/whatsapp-bridge/go.mod whatsapp/src/whatsapp-bridge/go.sum ./
RUN go mod download
COPY whatsapp/src/whatsapp-bridge/ ./
RUN test "$TARGETARCH" = amd64 \
 && CGO_ENABLED=1 GOOS=linux GOARCH=amd64 CC=x86_64-linux-gnu-gcc \
    go build -trimpath -ldflags "-s -w" -o /out/whatsapp-bridge .

FROM docker.io/library/python:3.11-slim-trixie
COPY --from=ghcr.io/astral-sh/uv:0.9 /uv /usr/local/bin/uv
WORKDIR /app/whatsapp-mcp-server
COPY whatsapp/src/whatsapp-mcp-server/pyproject.toml whatsapp/src/whatsapp-mcp-server/uv.lock ./
RUN UV_PYTHON_DOWNLOADS=never uv sync --frozen --no-dev --no-install-project --python /usr/local/bin/python3.11
COPY whatsapp/src/whatsapp-mcp-server/ ./
COPY --from=bridge /out/whatsapp-bridge /app/bin/whatsapp-bridge
COPY whatsapp-entrypoint.sh /app/entrypoint.sh
COPY whatsapp-serve.py /app/whatsapp-mcp-server/serve_docker.py
RUN mkdir -p /app/whatsapp-bridge/store \
 && chmod 0755 /app/entrypoint.sh \
 && chown -R 1000:1000 /app
# HOME inside the store volume: the bridge keeps its media outbox under
# $HOME/.local/share/whatsapp-mcp, and uid 1000 has no home in this image.
ENV HOME=/app/whatsapp-bridge/store/.home \
    WHATSAPP_BRIDGE_PORT=8091 \
    WHATSAPP_API_URL=http://127.0.0.1:8091/api \
    WHATSAPP_MCP_HOST=0.0.0.0 \
    WHATSAPP_MCP_PORT=8092
USER 1000:1000
EXPOSE 8092
ENTRYPOINT ["/app/entrypoint.sh"]
