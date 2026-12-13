# Hardened, hash-pinned multi-stage Alpine Linux image for DeepSeek Harness (DSH).
# - Both builder and runtime stages pin the exact SHA-256 base digest (auto-updated by Renovate)
# - Multi-stage build keeps Corepack/pnpm caches and stores completely out of runtime layers
# - Alpine OS packages patched via `apk upgrade --no-cache` (use `./scripts/build.sh --no-cache` for fresh OS patches)
# - pnpm itself is SHA-512 hash-pinned via Corepack `packageManager`
# - `@deepseek-ai/dsh`, `@honcho-ai/dsh-honcho`, and `@deepseek-harness-tui/dsh-tui`
#   are installed strictly from SHA-512 `pnpm-lock.yaml` files (`--frozen-lockfile --ignore-scripts`)
# - Zero Node package managers (pnpm/npm/npx/corepack/yarn) survive into the runtime image

# ============================================================================
# Stage 1: Dependency Builder (SHA-512 pinned Corepack + pnpm lockfile install)
# ============================================================================
FROM node:24-alpine@sha256:0b019592717d952c939500c73f855a8441f7b6d0b9ad4b4cdcaf086c7de477c4 AS builder

ENV COREPACK_HOME=/opt/corepack-cache \
    NODE_ENV=production \
    XDG_DATA_HOME=/root/.local/share

RUN mkdir -p /opt/dsh-cli /opt/dsh-profiles-seed/dsh-tui

COPY deps/cli/package.json deps/cli/pnpm-workspace.yaml deps/cli/pnpm-lock.yaml /opt/dsh-cli/
COPY deps/dsh-tui/package.json deps/dsh-tui/pnpm-workspace.yaml deps/dsh-tui/pnpm-lock.yaml deps/dsh-tui/cordis.patch.yml /opt/dsh-profiles-seed/dsh-tui/

RUN --mount=type=cache,id=dsh-corepack-cache,target=/opt/corepack-cache \
    --mount=type=cache,id=dsh-pnpm-store,target=/root/.local/share/pnpm \
    corepack enable pnpm \
    && corepack prepare "$(node -p 'require("/opt/dsh-cli/package.json").packageManager')" --activate \
    && pnpm --dir /opt/dsh-cli install --frozen-lockfile --ignore-scripts \
    && pnpm --dir /opt/dsh-profiles-seed/dsh-tui install --frozen-lockfile --ignore-scripts \
    && ln -sfn /opt/dsh-cli/node_modules /opt/dsh-profiles-seed/node_modules \
    && chmod -R a+rX,a-w /opt/dsh-cli /opt/dsh-profiles-seed

# ============================================================================
# Stage 2: Hardened Runtime Image (Zero Package Managers, Read-Only Seeds)
# ============================================================================
FROM node:24-alpine@sha256:0b019592717d952c939500c73f855a8441f7b6d0b9ad4b4cdcaf086c7de477c4 AS runtime

ENV DSH_HOME=/home/node/.dsh \
    DSH_TELEMETRY_DISABLED=1 \
    DSH_TUI_LANG=en \
    LANG=en_US.UTF-8 \
    NETAVARK_FW=none \
    NODE_ENV=production

# 1. Apply latest Alpine patches, install CLI tools + rootless Podman & kubectl, configure runtime
#    directories, and strip ALL Node package managers (and zero doas/sudo) in one layer.
RUN apk upgrade --no-cache \
    && apk add --no-cache \
      bash \
      bat \
      ca-certificates \
      crun \
      curl \
      diffutils \
      fd \
      fuse-overlayfs \
      fzf \
      git \
      jq \
      kubectl \
      less \
      passt \
      patch \
      podman \
      procps-ng \
      ripgrep \
      shadow-subids \
      su-exec \
      tree \
    && chmod 4755 /usr/bin/newuidmap /usr/bin/newgidmap \
    && mkdir -p \
      /lib/modules \
      /etc/containers \
      /etc/dsh \
      /home/node/.dsh/profiles \
      /home/node/.dsh/sessions \
      /home/node/.dsh/storages \
      /home/node/.dsh/attachments \
      /home/node/.dsh/cache \
      /home/node/.dsh-tui \
      /home/node/.honcho \
      /home/node/.kube \
      /home/node/.local/share/containers \
      /workspace \
    && chmod 0755 /etc/dsh \
    && printf 'node:100000:65536\n' > /etc/subuid \
    && printf 'node:100000:65536\n' > /etc/subgid \
    && printf '[engine]\ncgroup_manager = "cgroupfs"\nevents_logger = "file"\nruntime = "crun"\n\n[network]\nnetwork_backend = "netavark"\nfirewall_driver = "none"\ndefault_rootless_network_cmd = "pasta"\n' > /etc/containers/containers.conf \
    && chown -R 1000:1000 /home/node /workspace \
    && rm -rf \
       /usr/local/bin/pnpm /usr/local/bin/pnpx \
       /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
       /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn* \
       /usr/local/lib/node_modules/pnpm /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
       /root/.npm /root/.cache /root/.local /tmp/*

# 2. Copy root-owned, read-only DSH CLI and profile seed tree once from builder stage.
COPY --from=builder --chown=root:root /opt/dsh-cli /opt/dsh-cli
COPY --from=builder --chown=root:root /opt/dsh-profiles-seed /opt/dsh-profiles-seed
RUN ln -sf /opt/dsh-cli/node_modules/.bin/dsh /usr/local/bin/dsh

# 3. Install immutable hardening overlays and helper launchers (root:root, read-only to UID 1000).
#    Uses local gitignored `hardened-*.patch.yml` when present, falling back cleanly to the
#    tracked `hardened-*.patch.yml.example` templates in fresh clones and CI.
COPY --chown=root:root --chmod=0444 hardened-*.patch.yml* /tmp/dsh-patches/
RUN for p in hardened-base.patch.yml hardened-tui.patch.yml hardened-web.patch.yml; do \
      if [ -f "/tmp/dsh-patches/$p" ]; then \
        cp "/tmp/dsh-patches/$p" "/etc/dsh/$p"; \
      else \
        cp "/tmp/dsh-patches/${p}.example" "/etc/dsh/$p"; \
      fi; \
      chmod 0444 "/etc/dsh/$p"; \
    done \
    && rm -rf /tmp/dsh-patches
COPY --chown=root:root --chmod=0755 dsh-entrypoint.sh /usr/local/bin/dsh-sandbox

# 4. Validate the actual final runtime image (zero package managers, real entrypoint materialization,
#    shared /opt/dsh-profiles-seed/node_modules symlink) across all four profiles at build time.
USER 1000:1000
WORKDIR /workspace
RUN DSH_HOME=/tmp/dsh-build-check /usr/local/bin/dsh-sandbox tui --dump-config > /dev/null \
    && DSH_HOME=/tmp/dsh-build-check /usr/local/bin/dsh-sandbox web --dump-config > /dev/null \
    && DSH_HOME=/tmp/dsh-build-check /usr/local/bin/dsh-sandbox headless --dump-config > /dev/null \
    && DSH_HOME=/tmp/dsh-build-check /usr/local/bin/dsh-sandbox acp --dump-config > /dev/null \
    && rm -rf /tmp/dsh-build-check

ENTRYPOINT ["/usr/local/bin/dsh-sandbox"]
CMD ["tui"]
