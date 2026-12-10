# syntax=docker/dockerfile:1
#
# colibri + Qwen3-Coder-30B-A3B Q3, CPU-only, for a 16 GB x86-64 server.
#
# Two stages. Stage 1 proves the engine compiles for a *portable* ISA and fails
# the build early if upstream breaks. Stage 2 keeps the full C sources and a
# compiler so that `coli setup`, `coli import`, `coli doctor --deep` and
# `coli convert` all work inside the container - not just `serve`.
#
# Why ARCH=x86-64-v3 and not -march=native:
#   A native build bakes in the *builder* CPU's instruction set. Build on a
#   modern host, run on the i7-6700 and you get SIGILL at the first AVX-512
#   instruction. x86-64-v3 = AVX2 + FMA + BMI1/2 + LZCNT + MOVBE, which
#   Skylake (6th gen) has. Same choice upstream's Dockerfile.slim makes.

ARG DEBIAN_RELEASE=stable-slim

# ---------------------------------------------------------------- stage 1
FROM debian:${DEBIAN_RELEASE} AS build

ARG ARCH=x86-64-v3

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential make ca-certificates \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /src
COPY vendor/colibri/c/ ./c/

# Engine binaries to build. colibri = the GLM engine; qwen36 also serves
# Ternary-Bonsai and Qwen3-Coder; qwen38 and inkling cover the other models in
# the README table. Building all 13 families would triple image size for models
# that cannot fit a 14 GB disk anyway.
ARG ENGINES="colibri qwen36 qwen38 inkling olmoe"

# Compile here first. If this fails, the image build stops with a readable
# error instead of producing a container that dies on first request.
RUN make -C c ${ENGINES} ARCH="${ARCH}" \
 && for e in ${ENGINES}; do test -x "c/${e}" || { echo "missing engine: $e"; exit 1; }; done

# ---------------------------------------------------------------- stage 2
FROM debian:${DEBIAN_RELEASE} AS runtime

ARG DEBIAN_FRONTEND=noninteractive

# curl      -> container healthcheck and `coli` download fallbacks
# libgomp1  -> OpenMP runtime the engine links against
# build-essential + git -> `coli setup` / `import` / `convert` work in-container
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      python3 libgomp1 curl ca-certificates \
      build-essential make git \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 --shell /bin/bash colibri

WORKDIR /app

# Copy the WHOLE tree, not just c/ and ui/. The CLI is invoked as
# `python3 /app/c/coli` and imports its siblings by relative path; if upstream
# ever moves a module or adds a root-level file the launcher needs, narrow
# COPYs break the container with a ModuleNotFoundError at startup.
# The prebuilt binary is copied afterwards so it always wins over any stale
# artefact in the source tree.
COPY vendor/colibri/ /app/
# One binary per engine family. `coli` resolves them by artifact name next to
# itself: engine_for() looks for /app/c/<family.engine_artifact>. qwen36 is what
# Ternary-Bonsai and Qwen3-Coder need; handing them the GLM binary instead
# fails with the misleading "this engine requires n_group=1 (GLM-5.2)".
COPY --from=build /src/c/colibri /app/c/colibri
COPY --from=build /src/c/qwen36  /app/c/qwen36
COPY --from=build /src/c/qwen38  /app/c/qwen38
COPY --from=build /src/c/inkling /app/c/inkling
COPY --from=build /src/c/olmoe   /app/c/olmoe

# Patch the chat UI's /v1 proxy so it can authenticate a browser that is not on
# this machine.
#
# ui/server.py injects the gateway key only via _session_auth_header(), which
# requires a loopback peer AND a loopback Host AND its own session cookie. Behind
# Docker's port mapping the peer is the bridge gateway (172.x), behind a tunnel it
# is cloudflared, behind a reverse proxy it is the proxy: never loopback. So the
# proxy forwarded /v1/models unauthenticated, the gateway answered 401, and the
# page rendered "No model / engine not reachable" while
#   curl -H "Authorization: Bearer $API_KEY" http://host:8000/v1/models
# answered fine. The patch injects the key server-side; it never reaches the
# browser. scripts/patch-ui-key.py fails the build loudly if upstream refactors
# the anchor, rather than shipping a UI that silently cannot authenticate.
COPY scripts/patch-ui-key.py /tmp/patch-ui-key.py
RUN python3 /tmp/patch-ui-key.py /app/ui/server.py \
 && rm -f /tmp/patch-ui-key.py

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh \
 && chown -R colibri:colibri /app

# Bind to a non-loopback address. Without COLI_ALLOW_INSECURE_BIND the engine
# refuses to listen on 0.0.0.0 at all (see docs/SETTINGS.md). Kept above the
# ENV block because a '#' comment inside a line continuation is not portable
# across Docker builders.
#
# COLI_ENGINE is deliberately NOT set. In c/coli, engine_for() returns the GLM
# binary for EVERY family when COLI_ENGINE is present, so setting it here made a
# Ternary-Bonsai checkpoint run on the GLM engine and die on "this engine
# requires n_group=1 (GLM-5.2)". Left unset, engine_for() resolves
# /app/c/<family.engine_artifact> per model, which is what we want.
ENV COLI_MODEL=/model \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    COLI_ALLOW_INSECURE_BIND=1

VOLUME ["/model"]
EXPOSE 8000 8790

USER colibri

# Ports are fixed inside the container; compose maps host ports onto them.
# Deliberately NOT ${API_PORT} - that variable is the HOST port, and curling it
# from inside the container would probe a port nothing listens on.
#
# The bearer token is attached only when one is configured: if /health sits
# behind auth, a bare probe marks the container permanently unhealthy.
HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --retries=5 \
  CMD if [ -n "$API_KEY" ]; then \
        curl -fsS -H "Authorization: Bearer $API_KEY" http://127.0.0.1:8000/health; \
      else \
        curl -fsS http://127.0.0.1:8000/health; \
      fi || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD []
