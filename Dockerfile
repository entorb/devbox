# syntax=docker/dockerfile:1

# Everything is installed inside the image at its latest version when build.
# Nothing from the host is mounted in: rebuild to update (docker build --no-cache --pull).

ARG NODE_MAJOR=26
ARG UBUNTU_VERSION=26.04

#
# => helper stages, only copied from
#

FROM ghcr.io/astral-sh/uv:latest AS uv
FROM node:${NODE_MAJOR}-trixie-slim AS node
FROM golang:latest AS go
FROM rust:latest AS rust

FROM ubuntu:${UBUNTU_VERSION}

#
# => Base apt packages
#

RUN DEBIAN_FRONTEND=noninteractive apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      curl \
      fd-find \
      ffmpeg \
      file \
      git \
      git-filter-repo \
      gh \
      htop \
      imagemagick \
      jq \
      less \
      librsvg2-bin \
      libxkbcommon-x11-0 \
      mc \
      ncdu \
      netcat-openbsd \
      openssh-client \
      python3 \
      python3-dev \
      ripgrep \
      rsync \
      shellcheck \
      sqlite3 \
      tree \
      tzdata \
      unzip \
      vim \
      xdotool

RUN rm -rf /var/lib/apt/lists/*

# German time: TZ env covers most tools, the symlink covers the ones that read /etc/localtime.
ENV TZ=Europe/Berlin
RUN ln -snf /usr/share/zoneinfo/Europe/Berlin /etc/localtime \
 && printf 'Europe/Berlin\n' > /etc/timezone

# the binary is fdfind on debian/ubuntu (name clash with fdclone); agents and muscle memory say fd
RUN ln -s /usr/bin/fdfind /usr/local/bin/fd

#
# => Env vars
#

# set before the installs below: npm_config_update_notifier and UV_LINK_MODE steer them,
# UV_TOOL_DIR keeps the tool venvs out of the resettable home volume.
# UV_PROJECT_ENVIRONMENT is relative, so uv resolves it per repo: the box builds its linux venv
# in <repo>/.venv-box and never touches the host's own .venv in the same bind-mounted repo.
ENV LANG=C.UTF-8 \
    npm_config_update_notifier=false \
    UV_LINK_MODE=copy \
    UV_PROJECT_ENVIRONMENT=.venv-box \
    UV_TOOL_DIR=/opt/uv-tools

#
# => Copy node from official node image
#

# node from the official image, same deal as uv: apt ships v22 + npm 9, NodeSource means one
# more apt repo to trust, and the tarball route means hand-rolled arch detection plus a sha check.
# Binary and npm only -- that image also carries yarn and corepack, neither of which is wanted.
# Its glibc is older than this base's, which is the direction that works.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
 && node --version

#
# => Copy uv from official uv image
#
COPY --from=uv /uv /uvx /usr/local/bin/

#
# => Copy go from official golang image
#

# GOPATH stays at the default ~/go, in the home volume: module cache and `go install` binaries
# are per-user state, like ~/.npm-global
COPY --from=go /usr/local/go /usr/local/go
ENV PATH=/usr/local/go/bin:/home/t/go/bin:$PATH
RUN go version

#
# => Copy rust from official rust image, + clippy, rustfmt, cargo-shear, cargo-deny
#

# toolchain and cargo tools root-owned in /usr/local, so they survive a home-volume reset.
# CARGO_HOME then moves to the home volume: registry cache and `cargo install` are per-user, like GOPATH.
COPY --from=rust /usr/local/rustup /usr/local/rustup
COPY --from=rust /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup \
    PATH=/home/t/.cargo/bin:/usr/local/cargo/bin:$PATH
RUN CARGO_HOME=/usr/local/cargo rustup component add clippy rustfmt \
 && CARGO_HOME=/usr/local/cargo cargo install --locked cargo-shear cargo-deny \
 && rm -rf /usr/local/cargo/registry /usr/local/cargo/git \
 && cargo --version
# the host's target/ holds darwin builds in the same bind mount; a separate dir avoids rebuild
# thrash and keeps host file watchers quiet. Per repo in /tmp: /code/<repo>/... builds into
# /tmp/<repo>; the container runs --rm, so the next box builds from scratch.
RUN mkdir -p /usr/local/devbox/bin \
 && printf '%s\n' '#!/bin/sh' \
      'if [ -z "${CARGO_TARGET_DIR-}" ]; then' \
      '  case $PWD in /code/?*) r=${PWD#/code/}; CARGO_TARGET_DIR=/tmp/${r%%/*} ;; *) CARGO_TARGET_DIR=/tmp/cargo-target ;; esac' \
      '  export CARGO_TARGET_DIR' \
      'fi' \
      'exec /usr/local/cargo/bin/cargo "$@"' > /usr/local/devbox/bin/cargo \
 && chmod 755 /usr/local/devbox/bin/cargo
ENV CARGO_HOME=/home/t/.cargo \
    PATH=/usr/local/devbox/bin:$PATH

#
# => npm 12, pnpm, biome via npm
#

# root-owned in /usr/local: the unprivileged user cannot overwrite these. The two agents are
# deliberately NOT here -- they go into the home volume below so they can update themselves.
# npm 12 blocks dependency lifecycle scripts by default; --allow-scripts opts pnpm back in
# (node 26 still ships npm 11, where the flag is silently ignored -- hence the explicit upgrade)
RUN npm install -g npm@12 \
 && npm install -g --allow-scripts=pnpm \
       pnpm \
       @biomejs/biome \
 && npm cache clean --force

#
# => ruff, prek, rumdl, mistral-vibe via uv
#

# python-based CLIs into /usr/local so they survive a home-volume reset, unlike ~/.local/bin
RUN UV_TOOL_BIN_DIR=/usr/local/bin uv tool install prek \
 && UV_TOOL_BIN_DIR=/usr/local/bin uv tool install rumdl \
 && UV_TOOL_BIN_DIR=/usr/local/bin uv tool install ruff \
 && UV_TOOL_BIN_DIR=/usr/local/bin uv tool install mistral-vibe \
 && vibe --version

#
# => rtk via install.sh
#

# upstream installer: verifies the release sha256 and rejects unsafe archive paths.
# RTK_INSTALL_DIR keeps it root-owned in /usr/local/bin, out of the resettable home volume.
RUN curl -fsSL https://raw.githubusercontent.com/rtk-ai/rtk/refs/heads/master/install.sh \
      | RTK_INSTALL_DIR=/usr/local/bin sh \
 && chown root:root /usr/local/bin/rtk \
 && rtk --version

#
# => codegraph via install.sh
#

# same route as rtk, root-owned: bundle in /opt, launcher in /usr/local/bin, both survive reset.
# Update is a rebuild, not `codegraph upgrade`: that would rewrite /opt as t and fail.
# Telemetry is off for the whole image: no usage stats leave the box.
ENV CODEGRAPH_TELEMETRY=0
RUN curl -fsSL https://raw.githubusercontent.com/colbymchenry/codegraph/main/install.sh \
      | CODEGRAPH_INSTALL_DIR=/opt/codegraph CODEGRAPH_BIN_DIR=/usr/local/bin sh \
 && codegraph --version

#
# => kiro-cli via install.sh
#

# root-owned like rtk: Q_INSTALL_GLOBAL puts the single binary in /usr/local/bin, survives reset.
# --no-modify-path: no shell rc edits; --force: never wait on a /dev/tty prompt. Update = rebuild.
# via a file, not a pipe: </dev/null would otherwise replace the piped script as bash's stdin
RUN curl -fsSL https://cli.kiro.dev/install -o /tmp/kiro-install \
 && Q_INSTALL_GLOBAL=1 bash /tmp/kiro-install --no-modify-path --force </dev/null \
 && rm /tmp/kiro-install \
 && kiro-cli --version

#
# => antigravity cli (agy) via install.sh
#

# root-owned in /usr/local/bin like kiro; its background self-update could not write there,
# so it is switched off: update = rebuild. The install script verifies the sha512.
ENV AGY_CLI_DISABLE_AUTO_UPDATE=true
RUN curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/agy-install \
 && bash /tmp/agy-install --dir /usr/local/bin </dev/null \
 && rm -rf /tmp/agy-install /root/.cache/antigravity \
 && agy --version

#
# => playwright + headless chromium
#

# browsers go to /opt, not the home volume: an existing volume is never reseeded, so a
# ~/.cache install would be missing for everyone who already has one. t owns the dir so
# `npx playwright install firefox` still works inside without sudo (by uid: the rename to t
# happens further down, the name does not exist yet here) -- though /opt is container-local,
# so an extra browser meant to stick wants PLAYWRIGHT_BROWSERS_PATH in the home volume.
# --only-shell: chromium-headless-shell only -- there is no display in here, and the full
# Chromium build is twice the size. Tests must leave `channel` unset to use it.
# --with-deps shells out to apt-get install without an update first, hence the update here.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
# TODO: remove the xvfb pin once a newer version lands in resolute-updates.
# resolute-updates ships xvfb 2:21.1.22-1ubuntu1.3 without its xserver-common on arm64,
# so apt can't solve. Block that one version; harmless once a newer xvfb lands, then delete.
RUN printf 'Package: xvfb\nPin: version 2:21.1.22-1ubuntu1.3\nPin-Priority: -1\n' \
      > /etc/apt/preferences.d/xvfb-broken
RUN apt-get update \
 && npx -y playwright@latest install --with-deps --only-shell chromium \
 && chown -R 1000:1000 /opt/ms-playwright \
 && rm -rf /var/lib/apt/lists/* /root/.npm

#
# => copy tool setup script
#

# shared with `devbox update`: one copy of the config that rtk and ctx7 do not own
COPY --chmod=755 scripts/tool-config.sh /usr/local/bin/tool-config

#
# => setup user t (renamed from ubuntu)
#

# these must exist and be t-owned before the launcher mounts AGENTS-template.md into the rules dirs,
# otherwise docker creates them root-owned and the agents cannot write their own state
# uid/gid stay 1000 -- only the names and the home path change, so bind-mounted files keep the
# same ownership as on the host. -m moves the existing home, so nothing from the base image is lost.
RUN groupmod -n t ubuntu \
 && usermod -l t -d /home/t -m ubuntu

RUN mkdir -p /home/t/.config/opencode/rules /home/t/.claude/rules \
 && chown -R t:t /home/t \
 && gpasswd -d t sudo

# Agents live in the home volume, owned by t, so their own updaters can replace them in
# place. That survives a rebuild (the volume is not reseeded) and keeps logins and keys intact.
# The trade-off is deliberate: an agent here CAN overwrite its own install, unlike /usr/local.
# allow-scripts as ENV, not a one-off flag: `claude update` / `opencode upgrade` reinstall via
# npm 12, which otherwise skips their postinstall and leaves a binary that refuses to start.
# The launcher passes the same list again, because -e beats this ENV and older images only
# name opencode-ai.
ENV NPM_CONFIG_PREFIX=/home/t/.npm-global \
    npm_config_allow_scripts=@anthropic-ai/claude-code,opencode-ai,@opencode/cli,@moonshot-ai/kimi-code,coderabbit \
    PATH=/home/t/.npm-global/bin:$PATH

#
# => switch to user t and create dir /code
#

USER t
WORKDIR /code

#
# => user-level install of opencode, claude and kimi
#

RUN npm install -g \
      @anthropic-ai/claude-code \
      @opencode/cli \
      @moonshot-ai/kimi-code \
      coderabbit \
 && npm cache clean --force

#
# => user-level run of rtk and context7
# => "formatter = true" to OpenCode config
#

# Agent config is seeded into the image as t, so the devbox-home volume inherits it when
# docker first creates it. rtk and ctx7 own their own instructions -- RTK.md and the @RTK.md
# reference in CLAUDE.md, the ctx7 rule, skill and MCP config, the opencode plugin.
# AGENTS-template.md is mounted into the rules dirs at runtime, alongside these, so nothing here is shadowed.
# Flags are not optional: a bare `ctx7 setup` starts an interactive device login that blocks the
# build until the code expires. --oauth writes the endpoint and defers the login to first use.
# --auto-patch likewise: rtk otherwise prompts before adding its Bash hook to settings.json and
# </dev/null answers N, leaving the hook uninstalled and only a "MANUAL STEP" notice behind.
RUN rtk init --global --auto-patch </dev/null \
 && rtk init --global --opencode --auto-patch </dev/null \
 && pnpm dlx ctx7@latest setup --claude   --mcp --oauth -y </dev/null \
 && pnpm dlx ctx7@latest setup --opencode --mcp --oauth -y </dev/null \
 && tool-config \
 && rm -rf /home/t/.cache/pnpm

CMD ["bash"]
