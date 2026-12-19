# rmcp control plane: API (:8787, loopback of its own netns), local MCP gateway
# (:8788) and the stdio MCP servers it spawns.
#
# Ubuntu 26.04 + NodeSource Node 22 on purpose: it matches the target host (Ubuntu 26.04: glibc 2.43,
# Node ABI 127), so native modules already staged under /data/local by the
# host install load unchanged. The runtime has no compiler, so a deploy whose
# npm install would fall back to a native source build fails fast instead of
# compiling on a 1.6 GiB box.
#
# Build on the Mac: podman build --platform linux/amd64 -f deploy/docker/rmcp.Dockerfile -t rmcp .

ARG NODE_MAJOR=22
ARG PNPM_VERSION=11.10.0

FROM docker.io/library/ubuntu:26.04 AS base
ARG NODE_MAJOR
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
 && curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | bash - \
 && apt-get install -y --no-install-recommends nodejs \
 && rm -rf /var/lib/apt/lists/*

FROM base AS build
ARG PNPM_VERSION
# Compilers only here, for any dependency of rmcp itself without a prebuild.
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 make g++ \
 && rm -rf /var/lib/apt/lists/*
RUN npm install -g pnpm@${PNPM_VERSION}
WORKDIR /app
COPY . .
# The bridge bundle (plain JS) is built natively before `podman build`
# (deploy/docker/ship.sh does it): esbuild's Go runtime crashes under amd64
# emulation on Apple Silicon ("fatal error: lfstack.push").
RUN test -f packages/bridge/dist/index.mjs \
 || { echo "packages/bridge/dist/index.mjs missing: run pnpm --filter @rmcp/bridge build first" >&2; exit 1; }
RUN pnpm install --frozen-lockfile

FROM base
COPY --from=build /app /app
WORKDIR /app
ENV NODE_ENV=production \
    RMCP_API_PORT=8787 \
    RMCP_DB_PATH=/data/rmcp.db \
    HOME=/data/home
USER 1000:1000
EXPOSE 8787 8788
CMD ["node_modules/.bin/tsx", "apps/api/src/index.ts"]
