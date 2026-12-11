ARG ELIXIR_IMAGE=mirror.gcr.io/hexpm/elixir:1.20.2-erlang-29.0.4-debian-trixie-20260713-slim
ARG NODE_IMAGE=mirror.gcr.io/library/node:22-trixie-slim
ARG RUNTIME_IMAGE=mirror.gcr.io/library/debian:trixie-20260713-slim

FROM ${NODE_IMAGE} AS node-toolchain

FROM ${ELIXIR_IMAGE} AS builder

ENV MIX_ENV=prod \
    LANG=C.UTF-8

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends \
      build-essential \
      git \
      ca-certificates \
      curl && \
    rm -rf /var/lib/apt/lists/*

# Bring in Node.js 22 + npm from the official Trixie image for asset & WASM verification
COPY --from=node-toolchain /usr/local/bin/node /usr/local/bin/node
COPY --from=node-toolchain /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -sf /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

WORKDIR /build

RUN mix local.hex --force && mix local.rebar --force

# Fetch and compile Elixir dependencies first for layer caching
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
COPY config/config.exs config/prod.exs config/runtime.exs config/
RUN mix deps.compile

# Install frontend dependencies
COPY assets/package.json assets/package-lock.json assets/
RUN npm --prefix assets ci --no-audit --no-fund

# Copy application sources and verify pinned Ghostty WASM integrity
COPY priv priv
COPY lib lib
COPY assets assets
COPY scripts scripts

RUN node -e 'import("./scripts/ghostty-wasm.mjs").then((m) => m.verifyWasm())' && \
    mix assets.deploy && \
    mix release --overwrite

FROM ${RUNTIME_IMAGE} AS runtime

ARG REXWEB_VERSION=0.1.0
ARG REXWEB_REVISION
LABEL org.opencontainers.image.source="https://github.com/c2bw/rexweb" \
      org.opencontainers.image.version="${REXWEB_VERSION}" \
      org.opencontainers.image.revision="${REXWEB_REVISION}"

ENV LANG=C.UTF-8 \
    PHX_SERVER=true \
    PORT=4000 \
    REXWEB_BIND_IP=0.0.0.0 \
    REXWEB_DATA_DIR=/var/lib/rexweb \
    RELEASE_DISTRIBUTION=none \
    HOME=/var/lib/rexweb

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends \
      libstdc++6 \
      openssl \
      libncurses6 \
      ca-certificates \
      curl \
      openssh-client && \
    rm -rf /var/lib/apt/lists/* && \
    groupadd --gid 10001 rexweb && \
    useradd --uid 10001 --gid 10001 --home-dir /var/lib/rexweb --shell /usr/sbin/nologin rexweb && \
    mkdir -p /app /var/lib/rexweb /run/rexweb && \
    chown -R 10001:10001 /app /var/lib/rexweb /run/rexweb && \
    chmod 0700 /var/lib/rexweb /run/rexweb

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends procps libsctp1 && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY --from=builder --chown=10001:10001 /build/_build/prod/rel/rex_web ./

USER 10001:10001

VOLUME ["/var/lib/rexweb"]

EXPOSE 4000

STOPSIGNAL SIGTERM

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-4000}/healthz" >/dev/null || exit 1

ENTRYPOINT ["/app/bin/rex_web"]
CMD ["start"]
