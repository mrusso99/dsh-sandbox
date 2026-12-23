# Hardened, hash-pinned multi-stage Alpine Linux image for DeepSeek Harness (DSH).
# - MULTI-ARCH: the pinned `node:24-alpine@sha256:...` digest is an OCI image INDEX covering
#   linux/amd64 + linux/arm64 (+s390x), so the same Dockerfile builds for x86_64 Linux/KVM hosts
#   and Apple-silicon macOS. CI builds both natively and publishes one manifest list.
# - Both builder and runtime stages pin the exact SHA-256 base digest (auto-updated by Renovate)
# - Multi-stage build keeps Corepack/pnpm caches and stores completely out of runtime layers
# - Alpine OS packages patched via `apk upgrade --no-cache` (use `./scripts/build.sh --no-cache` for fresh OS patches)
# - pnpm itself is SHA-512 hash-pinned via Corepack `packageManager`
# - `@deepseek-ai/dsh` and `@deepseek-harness-tui/dsh-tui`
#   are installed strictly from SHA-512 `pnpm-lock.yaml` files (`--frozen-lockfile --ignore-scripts`)
# - Zero Node package managers (pnpm/npm/npx/corepack/yarn) survive into the runtime image

# ============================================================================
# Stage 1: Dependency Builder (SHA-512 pinned Corepack + pnpm lockfile install)
# ============================================================================
FROM node:24.24.0-alpine@sha256:0b019592717d952c939500c73f855a8441f7b6d0b9ad4b4cdcaf086c7de477c4 AS builder

# BuildKit-provided platform architecture (amd64 / arm64) for the arch-specific native step below.
ARG TARGETARCH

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
    # node-pty's prebuilt linux-arm64 `pty.node` is dynamically linked against glibc
    # (`ld-linux-aarch64.so.1`), which cannot be loaded on musl — and DSH's bash tool needs it
    # (without it the tool spawn aborts with `std::system_error`). Its linux-x64 prebuild is fine.
    # Rebuild it from the vendored sources with the node-gyp bundled in the SHA-pinned base image
    # (no extra packages fetched), then drop the toolchain again.
    && if [ "$TARGETARCH" = "arm64" ]; then \
         apk add --no-cache --virtual .pty-build python3 make g++ \
         && ( cd /opt/dsh-cli/node_modules/node-pty \
              && node /usr/local/lib/node_modules/npm/node_modules/node-gyp/bin/node-gyp.js rebuild --nodedir=/usr/local ) \
         && rm -rf /opt/dsh-cli/node_modules/node-pty/build/Release/obj.target \
         && apk del .pty-build; \
       fi \
    # koffi ships a glibc and a musl prebuild and its loader tries the glibc one first.
    # On musl the glibc linux-arm64 build ABORTS the process (C++ static init throws
    # `std::system_error` outside any JS try/catch) instead of throwing a catchable error,
    # so the loader never reaches the working `musl_arm64` build and DSH's bash tool dies.
    # This image is musl-only, so drop the glibc variant and let koffi load musl_*.
    && rm -rf /opt/dsh-cli/node_modules/@koromix/koffi-linux-*/linux_* \
    && ln -sfn /opt/dsh-cli/node_modules /opt/dsh-profiles-seed/node_modules \
    && chmod -R a+rX,a-w /opt/dsh-cli /opt/dsh-profiles-seed

# Stage bundled/submodule skills from `skills/` into read-only `/opt/dsh-skills`.
# Supports flat `skills/<name>.md`, root `skills/<name>/SKILL.md`, and nested multi-harness
# repos (`skills/<repo>/skills/<name>/SKILL.md` or `.agents/skills/<name>/SKILL.md`), while
# stripping VCS metadata, tests/evals, and JS lockfiles so Trivy never flags skill dev tooling.
# Directory bundles are staged under their frontmatter `name` so the on-disk directory name
# matches the skill name DSH discovers.
COPY skills/ /tmp/dsh-skills-src/
RUN set -eu \
    && mkdir -p /opt/dsh-skills \
    && skill_name() { \
         node -e 'const fs=require("fs");const t=fs.readFileSync(process.argv[1],"utf8");const m=t.match(/^---\r?\n([\s\S]*?)\r?\n---/);const n=m&&m[1].match(/^name:\s*["\x27]?([^"\x27\r\n]+)["\x27]?\s*$/m);if(n&&/^[a-z0-9][a-z0-9-]*$/.test(n[1].trim()))process.stdout.write(n[1].trim())' "$1"; \
       } \
    && copy_clean_skill() { \
         src="$1"; dst="/opt/dsh-skills/$2"; \
         rm -rf "$dst"; \
         cp -RL "$src" "$dst"; \
         rm -rf \
           "$dst/.git" "$dst/.github" "$dst/.gitignore" \
           "$dst/.claude-plugin" "$dst/.codex-plugin" "$dst/.devin-plugin" \
           "$dst/.cursor" "$dst/.opencode" "$dst/.agents" \
           "$dst/node_modules" "$dst/package.json" "$dst/package-lock.json" \
           "$dst/pnpm-lock.yaml" "$dst/yarn.lock" \
           "$dst/tests" "$dst/evals"; \
       } \
    && for entry in /tmp/dsh-skills-src/*; do \
         [ -e "$entry" ] || continue; \
         base="$(basename "$entry")"; \
         if [ -f "$entry" ]; then \
           case "$base" in \
             README.md|README.*.md) continue ;; \
             *.md) cp -L "$entry" "/opt/dsh-skills/$base" ;; \
           esac; \
         elif [ -d "$entry" ]; then \
           if [ -f "$entry/SKILL.md" ]; then \
             dst="$(skill_name "$entry/SKILL.md")"; \
             copy_clean_skill "$entry" "${dst:-$base}"; \
           else \
             found=0; \
             for sub in "$entry"/skills/*/SKILL.md "$entry"/.agents/skills/*/SKILL.md; do \
               [ -f "$sub" ] || continue; \
               sdir="$(dirname "$sub")"; \
               dst="$(skill_name "$sub")"; \
               copy_clean_skill "$sdir" "${dst:-$(basename "$sdir")}"; \
               found=1; \
             done; \
             if [ "$found" -eq 0 ]; then \
               echo "ERROR: skills/$base has no SKILL.md (did you run 'git submodule update --init --recursive'?)" >&2; \
               exit 1; \
             fi; \
           fi; \
         fi; \
       done \
    && rm -rf /tmp/dsh-skills-src \
    && chmod -R a+rX,a-w /opt/dsh-skills

# ============================================================================
# Stage 2: Hardened Runtime Image (Zero Package Managers, Read-Only Seeds)
# ============================================================================
FROM node:24.24.0-alpine@sha256:0b019592717d952c939500c73f855a8441f7b6d0b9ad4b4cdcaf086c7de477c4 AS runtime

ENV DSH_HOME=/home/node/.dsh \
    DSH_TELEMETRY_DISABLED=1 \
    DSH_TUI_LANG=en \
    LANG=en_US.UTF-8 \
    NETAVARK_FW=none \
    NODE_ENV=production

# 1. Apply latest Alpine patches, install CLI tools + Docker engine + rootless Podman & kubectl,
#    configure runtime directories, and strip ALL Node package managers (and zero doas/sudo) in
#    one layer. `docker-cli` (real Docker CLI) intentionally replaces `podman-docker`, which
#    conflicts on /usr/bin/docker; `podman`/`podman-compose` remain available as commands.
RUN apk upgrade --no-cache \
    && apk add --no-cache \
      bash \
      bat \
      ca-certificates \
      crun \
      curl \
      diffutils \
      docker-cli \
      docker-cli-buildx \
      docker-cli-compose \
      docker-engine \
      fd \
      fuse-overlayfs \
      fzf \
      git \
      github-cli \
      gpg \
      grype \
      jq \
      kubectl \
      less \
      make \
      openssh-client-default \
      passt \
      patch \
      podman \
      podman-compose \
      procps-ng \
      python3 \
      ripgrep \
      shadow-subids \
      socat \
      su-exec \
      tree \
      uv \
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
      /home/node/.dsh-state \
      /home/node/.kube \
      /home/node/.local/share/containers \
      /home/node/.ssh \
      /workspace \
    && chmod 0700 /home/node/.ssh \
    && chmod 0755 /etc/dsh \
    && printf 'node:100000:65536\n' > /etc/subuid \
    && printf 'node:100000:65536\n' > /etc/subgid \
    && printf '[engine]\ncgroup_manager = "cgroupfs"\nevents_logger = "file"\nruntime = "crun"\n\n[network]\nnetwork_backend = "netavark"\nfirewall_driver = "none"\ndefault_rootless_network_cmd = "pasta"\n' > /etc/containers/containers.conf \
    && printf '[storage]\ndriver = "overlay"\n\n[storage.options.overlay]\nmount_program = "/usr/bin/fuse-overlayfs"\n' > /etc/containers/storage.conf \
    && printf 'unqualified-search-registries = ["docker.io"]\n' > /etc/containers/registries.conf \
    && chown -R 1000:1000 /home/node /workspace \
    && rm -rf \
       /usr/local/bin/pnpm /usr/local/bin/pnpx \
       /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
       /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn* \
       /usr/local/lib/node_modules/pnpm /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
       /root/.npm /root/.cache /root/.local /tmp/*

# 2. Copy root-owned, read-only DSH CLI, profile seed tree, and baked skills once from builder stage.
COPY --from=builder --chown=root:root /opt/dsh-cli /opt/dsh-cli
COPY --from=builder --chown=root:root /opt/dsh-profiles-seed /opt/dsh-profiles-seed
COPY --from=builder --chown=root:root /opt/dsh-skills /opt/dsh-skills
# DSH scans `<DSH_HOME>/skills` (user-dsh root, rank 400) in every profile, including the
# web presets that mount their own `skill-filesystem` rows. Expose the root-owned, read-only
# baked skills there via a symlink (entrypoint re-creates it for --ephemeral-state homes).
RUN ln -sfn /opt/dsh-skills /home/node/.dsh/skills \
    && ln -sf /opt/dsh-cli/node_modules/.bin/dsh /usr/local/bin/dsh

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
