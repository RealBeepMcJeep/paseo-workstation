# syntax=docker/dockerfile:1
# Paseo workstation: the Paseo daemon driving Claude Code, Codex and Pi, with
# bladebro + headless Chromium, dev toolchains and language servers.
#
# CI (.github/workflows/build.yml) passes exact versions from
# scripts/probe-versions.sh. For a local build:
#   docker build $(scripts/probe-versions.sh | sed 's/^/--build-arg /') -t paseo-workstation .
#
# Layers run from slowest- to fastest-changing, so a new agent CLI release
# rebuilds only the last layers.

ARG NODE_IMAGE=mirror.gcr.io/library/node:22-trixie-slim
ARG GOLANG_IMAGE=mirror.gcr.io/library/golang:1-trixie

# Caddy for the relay to the *.<domain> proxy (workstation-proxy), built from source
# at an exact version; no extra modules. Go verifies every module download against
# its checksum database (sum.golang.org).
FROM ${GOLANG_IMAGE} AS caddy
ARG CADDY_VERSION
ARG XCADDY_VERSION
RUN : "${CADDY_VERSION:?}" "${XCADDY_VERSION:?}" \
    && go install "github.com/caddyserver/xcaddy/cmd/xcaddy@${XCADDY_VERSION}" \
    && CGO_ENABLED=0 xcaddy build "$CADDY_VERSION" --output /caddy

FROM ${NODE_IMAGE}

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive
USER 0
WORKDIR /tmp

# System packages. chromium/xvfb/xauth/fonts: headless browsing for bladebro
# and projects; x11vnc: workstation-view (take over a bladebro browser). ffmpeg:
# media work (yoto-mcp). libicu76: .NET globalization.
# DEBIAN_REFRESH is the ISO week from the probe: it changes weekly, so Debian
# security updates are picked up at least once a week.
ARG DEBIAN_REFRESH
# Unpinned on purpose: the weekly refresh is how security updates arrive.
# hadolint ignore=DL3008
RUN echo "Debian refresh: ${DEBIAN_REFRESH:-unset}" \
    && apt-get -o Acquire::Retries=3 update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
         bash ca-certificates curl git tini tmux less file procps openssh-client \
         ripgrep fd-find jq sqlite3 tree zip unzip xz-utils lbzip2 \
         poppler-utils shellcheck ffmpeg \
         build-essential cmake pkg-config \
         python3 python3-venv python3-tomlkit \
         libicu76 \
         chromium xvfb xauth x11vnc fonts-liberation fonts-noto-color-emoji \
    && ln -s /usr/bin/fdfind /usr/local/bin/fd \
    && rm -rf /var/lib/apt/lists/*

# UID/GID 568 matches the TrueNAS app datasets.
RUN groupadd --gid 568 paseo \
    && useradd --uid 568 --gid 568 --create-home --home-dir /home/paseo --shell /bin/bash paseo \
    && mkdir -p /workspace \
    && chown 568:568 /workspace

# Toolchains live under /opt so the /home/paseo bind mount cannot hide them.
# Caches (cargo registry, NuGet, uv, npm) stay in the persistent home.
ENV HOME=/home/paseo \
    LANG=C.UTF-8 \
    PASEO_HOME=/home/paseo/.paseo \
    PASEO_LISTEN=0.0.0.0:6767 \
    PASEO_WEB_UI_ENABLED=true \
    PASEO_LOG_FORMAT=json \
    PASEO_LOG_LEVEL=info \
    ONNXRUNTIME_NODE_INSTALL=skip \
    CLAUDE_CONFIG_DIR=/home/paseo/.claude \
    CODEX_HOME=/home/paseo/.codex \
    XDG_CONFIG_HOME=/home/paseo/.config \
    XDG_DATA_HOME=/home/paseo/.local/share \
    XDG_STATE_HOME=/home/paseo/.local/state \
    XDG_CACHE_HOME=/home/paseo/.cache \
    RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/home/paseo/.cargo \
    DOTNET_ROOT=/opt/dotnet \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1 \
    PATH=/opt/cargo/bin:/opt/dotnet:/opt/dotnet-tools:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/home/paseo/.local/bin:/home/paseo/.cargo/bin:/home/paseo/.dotnet/tools

# Rust with WASM, at exactly the stable version the probe found. rust-src lets
# rust-analyzer resolve std. /opt/rustup is owned by 568 so repos pinning another
# toolchain can install it at runtime (lost on recreate, re-downloaded on demand).
# rustup-init is checked against its published SHA-256 before it runs.
ARG RUST_STABLE
RUN : "${RUST_STABLE:?}" \
    && rustup_dist=https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu \
    && curl --proto '=https' --tlsv1.2 -fsSLO "$rustup_dist/rustup-init" \
    && expected="$(curl --proto '=https' --tlsv1.2 -fsSL "$rustup_dist/rustup-init.sha256" | cut -d' ' -f1)" \
    && echo "$expected  rustup-init" | sha256sum -c \
    && chmod 755 rustup-init \
    && CARGO_HOME=/opt/cargo ./rustup-init -y --no-modify-path --profile minimal \
         --default-toolchain "$RUST_STABLE" \
         --component rustfmt,clippy,rust-analyzer,rust-src \
         --target wasm32-unknown-unknown \
    && rm rustup-init \
    && chown -R 568:568 /opt/rustup

# .NET: SDK 8 for net8.0 mods/tests, the current LTS SDK, and the newest supported
# SDK (LTS or STS; the same as LTS when that is newest). csharp-ls and ilspycmd
# install at exactly the versions the probe found and run on whichever runtime they
# target: csharp-ls 0.29.0 ships only net11.0. The newest SDK is the default for
# any project without a global.json pinning another (SDKs install oldest first).
# SDK-style net48/net472/net40 targets build through reference-assembly packages
# restored from NuGet. Tools install as root and run as 568, so the trees
# end world-readable and -runnable: some tool packages ship native binaries without
# execute for others (ilspycmd 11.2: rwxr-----, "Permission denied" for 568).
ARG DOTNET8_SDK
ARG DOTNET_LTS_CHANNEL
ARG DOTNET_LTS_SDK
ARG DOTNET_LATEST_CHANNEL
ARG DOTNET_LATEST_SDK
ARG CSHARP_LS_VERSION
ARG ILSPYCMD_VERSION
RUN : "${DOTNET8_SDK:?}" "${DOTNET_LTS_SDK:?}" "${DOTNET_LATEST_SDK:?}" \
    && echo ".NET SDKs: $DOTNET8_SDK, $DOTNET_LTS_SDK (LTS channel ${DOTNET_LTS_CHANNEL:-?}) and $DOTNET_LATEST_SDK (newest, channel ${DOTNET_LATEST_CHANNEL:-?})" \
    && curl -fsSL https://dot.net/v1/dotnet-install.sh -o dotnet-install.sh \
    && bash dotnet-install.sh --version "$DOTNET8_SDK" --install-dir /opt/dotnet --no-path \
    && bash dotnet-install.sh --version "$DOTNET_LTS_SDK" --install-dir /opt/dotnet --no-path \
    && bash dotnet-install.sh --version "$DOTNET_LATEST_SDK" --install-dir /opt/dotnet --no-path \
    && export DOTNET_CLI_HOME=/tmp/dotnet-home NUGET_PACKAGES=/tmp/nuget \
    && /opt/dotnet/dotnet tool install --tool-path /opt/dotnet-tools csharp-ls ${CSHARP_LS_VERSION:+--version "$CSHARP_LS_VERSION"} \
    && /opt/dotnet/dotnet tool install --tool-path /opt/dotnet-tools ilspycmd ${ILSPYCMD_VERSION:+--version "$ILSPYCMD_VERSION"} \
    && chmod -R a+rX /opt/dotnet /opt/dotnet-tools \
    && rm -rf dotnet-install.sh /tmp/dotnet-home /tmp/nuget

# Single-binary tools from upstream releases, at the probe's exact versions. Every
# download is checked before install: uv and ruff against their published SHA-256
# files; marksman, yq and gh against the SHA-256 GitHub recorded for the release
# asset (captured by the probe, so it is part of the fingerprint); tea against
# its published .sha256 file.
ARG UV_VERSION
ARG RUFF_VERSION
ARG MARKSMAN_VERSION
ARG MARKSMAN_SHA256
ARG YQ_VERSION
ARG YQ_SHA256
ARG GH_VERSION
ARG GH_SHA256
ARG TEA_VERSION
ARG NOVNC_VERSION
ARG NOVNC_SHA256
RUN : "${UV_VERSION:?}" "${RUFF_VERSION:?}" "${MARKSMAN_VERSION:?}" "${MARKSMAN_SHA256:?}" \
      "${YQ_VERSION:?}" "${YQ_SHA256:?}" "${GH_VERSION:?}" "${GH_SHA256:?}" "${TEA_VERSION:?}" \
      "${NOVNC_VERSION:?}" "${NOVNC_SHA256:?}" \
    && gh_release() { echo "https://github.com/$1/releases/download/$2/$3"; } \
    && fetch_verified() { curl -fsSLO "$(gh_release "$@")" && curl -fsSLO "$(gh_release "$1" "$2" "$3.sha256")" && sha256sum -c "$3.sha256"; } \
    && verify() { echo "$1  $2" | sha256sum -c; } \
    && fetch_verified astral-sh/uv "$UV_VERSION" uv-x86_64-unknown-linux-gnu.tar.gz \
    && tar -xzf uv-x86_64-unknown-linux-gnu.tar.gz --strip-components=1 -C /usr/local/bin \
         uv-x86_64-unknown-linux-gnu/uv uv-x86_64-unknown-linux-gnu/uvx \
    && fetch_verified astral-sh/ruff "$RUFF_VERSION" ruff-x86_64-unknown-linux-gnu.tar.gz \
    && tar -xzf ruff-x86_64-unknown-linux-gnu.tar.gz --strip-components=1 -C /usr/local/bin \
         ruff-x86_64-unknown-linux-gnu/ruff \
    && curl -fsSL -o marksman "$(gh_release artempyanykh/marksman "$MARKSMAN_VERSION" marksman-linux-x64)" \
    && verify "$MARKSMAN_SHA256" marksman \
    && install -m 755 marksman /usr/local/bin/marksman \
    && curl -fsSL -o yq "$(gh_release mikefarah/yq "$YQ_VERSION" yq_linux_amd64)" \
    && verify "$YQ_SHA256" yq \
    && install -m 755 yq /usr/local/bin/yq \
    && gh_asset="gh_${GH_VERSION#v}_linux_amd64" \
    && curl -fsSL -o gh.tar.gz "$(gh_release cli/cli "$GH_VERSION" "$gh_asset.tar.gz")" \
    && verify "$GH_SHA256" gh.tar.gz \
    && tar -xzf gh.tar.gz --strip-components=2 -C /usr/local/bin "$gh_asset/bin/gh" \
    && tea_file="tea-${TEA_VERSION#v}-linux-amd64" \
    && curl -fsSLO "https://dl.gitea.com/tea/${TEA_VERSION#v}/$tea_file" \
    && curl -fsSLO "https://dl.gitea.com/tea/${TEA_VERSION#v}/$tea_file.sha256" \
    && sha256sum -c "$tea_file.sha256" \
    && install -m 755 "$tea_file" /usr/local/bin/tea \
    && curl -fsSL -o novnc.tar.gz "https://github.com/novnc/noVNC/archive/refs/tags/$NOVNC_VERSION.tar.gz" \
    && verify "$NOVNC_SHA256" novnc.tar.gz \
    && mkdir -p /opt/novnc \
    && tar -xzf novnc.tar.gz --strip-components=1 -C /opt/novnc \
    && rm -rf /opt/novnc/.github /opt/novnc/docs /opt/novnc/snap /opt/novnc/tests /opt/novnc/utils \
    && chmod -R a+rX /opt/novnc \
    && rm -f ./*.tar.gz ./*.sha256 marksman yq "$tea_file"

# npm language servers. typescript@6 stays on major 6: TypeScript 7 (the Go
# port) ships no tsserver.js for typescript-language-server.
ARG PYRIGHT_VERSION=latest
ARG TS_LS_VERSION=latest
ARG TYPESCRIPT_VERSION=6
ARG YAML_LS_VERSION=latest
RUN npm install -g --no-audit --no-fund \
         "pyright@$PYRIGHT_VERSION" \
         "typescript-language-server@$TS_LS_VERSION" \
         "typescript@$TYPESCRIPT_VERSION" \
         "yaml-language-server@$YAML_LS_VERSION" \
    && npm cache clean --force

# Paseo daemon from npm. Installing only @getpaseo/cli nests the server under
# the CLI (upstream's image installs every package, so its server is top
# level); accept either layout.
ARG PASEO_VERSION=latest
RUN npm install -g --no-audit --no-fund "@getpaseo/cli@$PASEO_VERSION" \
    && npm cache clean --force \
    && root="$(npm root -g)" \
    && for entry in "$root/@getpaseo/cli/node_modules/@getpaseo/server" "$root/@getpaseo/server"; do \
         entry="$entry/dist/scripts/supervisor-entrypoint.js"; \
         if [ -f "$entry" ]; then break; fi; \
       done \
    && node --check "$entry" \
    && echo "$entry" > /etc/paseo-server-entry

# Agent CLIs and bladebro change most often, so they come last. Pi recommends
# --ignore-scripts. Image rebuilds own updates (see ENV below).
ARG CLAUDE_CODE_VERSION=latest
ARG CODEX_VERSION=latest
ARG PI_VERSION=latest
ARG BLADEBRO_VERSION=latest
RUN npm install -g --no-audit --no-fund \
         "@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION" \
         "@openai/codex@$CODEX_VERSION" \
         "bladebro@$BLADEBRO_VERSION" \
    && npm install -g --ignore-scripts --no-audit --no-fund \
         "@earendil-works/pi-coding-agent@$PI_VERSION" \
    && npm cache clean --force

COPY --from=caddy /caddy /usr/local/bin/caddy
COPY rootfs/ /
# Belt and braces: the repo is edited on a dataset without exec bits, where Git
# can record new scripts as 644.
RUN chmod 755 /usr/local/bin/workstation-* /usr/local/bin/bladebro-mcp /usr/local/bin/caddy

# Updates come from new images, not in-app updaters. CHROME_PATH and
# BLADE_* configure bladebro for the image's Chromium (an idle browser stays 30
# minutes, so a person taking over with workstation-view has time); --no-sandbox because
# Chromium's own sandbox cannot start under no-new-privileges and the default
# seccomp profile (the container is the boundary).
ENV CLAUDE_CODE_PLUGIN_DIRS=/opt/claude-plugins/pyright-lsp:/opt/claude-plugins/csharp-lsp:/opt/claude-plugins/rust-analyzer-lsp:/opt/claude-plugins/typescript-lsp:/opt/claude-plugins/marksman-lsp:/opt/claude-plugins/yaml-lsp \
    DISABLE_AUTOUPDATER=1 \
    PI_SKIP_VERSION_CHECK=1 \
    BLADE_NO_UPDATE_CHECK=1 \
    BLADE_IDLE_TIMEOUT=1800 \
    BLADE_CHROME_FLAGS=--no-sandbox \
    CHROME_PATH=/usr/bin/chromium

# Build checks run as the runtime user; any failure fails the build, so a
# broken image is never published. Versions are recorded in the image.
USER 568:568
WORKDIR /workspace
RUN workstation-check | tee /tmp/versions.txt
USER 0
ARG BUILD_INPUTS=""
RUN install -D -m 644 /tmp/versions.txt /etc/paseo-workstation/versions.txt \
    && printf '%s\n' "$BUILD_INPUTS" | tr ' ' '\n' > /etc/paseo-workstation/build-inputs.txt \
    && rm /tmp/versions.txt

USER 568:568
EXPOSE 6767
HEALTHCHECK --interval=30s --timeout=5s --start-period=120s --start-interval=5s --retries=3 \
  CMD ["node", "-e", "require('http').get('http://127.0.0.1:6767/api/health',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))"]
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/workstation-start"]
