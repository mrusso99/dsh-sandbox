# AGENTS.md — `dsh-sandbox`

Guidance for AI coding agents working in this repository.

## 1. Overview

`dsh-sandbox` is a hardened **Alpine Linux (`node:24-alpine`, musl)** microVM sandbox for **DeepSeek Harness (DSH)** running on Linux (`x86_64`/`arm64` + KVM) or Apple-silicon macOS via **microsandbox (`msb`)**. The published image is a **multi-arch manifest list** (`linux/amd64` + `linux/arm64`).

- **Default inference:** Any local OpenAI-compatible LLM server on host `127.0.0.1:8000` (vLLM, llama.cpp, Ollama, LiteLLM, Radiance, etc.), configured in gitignored host-mounted `models.patch.yml` (template: `models.patch.yml.example`).
- **Default network policy:** Deny-by-default host-side firewall (`Sandboxfile` `policy: none` -> `host:tcp:8000`), layered by `scripts/dsh-sbx` with local `egress-allowlist.txt` or tracked `egress-allowlist.txt.example` (HTTPS `:443` + `--tls-intercept`, blocking all unlisted websites, raw IPs, and DNS lookups). One-flag strict lockdown: `dsh-sbx --airgapped`.

## 2. Hard Rules & Invariants

Respect these rules strictly on every change:

1. **Official packages & images only — no community plugins or custom glue:**
   - Only install official DSH/vendor packages (`@deepseek-ai/dsh`, `@deepseek-harness-tui/dsh-tui`). Do **not** add community DSH plugins or custom MCP bridges unless the user explicitly asks.
   - GitHub Actions must use official SHA-pinned actions only (`aquasecurity/trivy-action`, `project-copacetic/copa-action`, `github/codeql-action/upload-sarif`, `docker/*`, `actions/checkout`) — no custom scanner converters or bespoke patch scripts.
2. **100% hash-pinned supply chain (Renovate-managed):**
   - `Dockerfile` `FROM` images must be `@sha256:` digest-pinned.
   - All GitHub Actions `uses:` must be pinned to 40-char commit SHAs with a trailing `# vX.Y.Z` comment.
   - `pnpm` is SHA-512 pinned via Corepack `packageManager` in `deps/cli/package.json` and `deps/dsh-tui/package.json`.
   - Dependencies are installed with `pnpm install --frozen-lockfile --ignore-scripts`; transitive security overrides (e.g. `undici`) go in `deps/cli/pnpm-workspace.yaml` (`overrides:`), **not** `package.json` (`pnpm v11` ignores `package.json` `pnpm.overrides`).
   - Zero Node package managers (`pnpm`, `pnpx`, `npm`, `npx`, `corepack`, `yarn`) may remain in the runtime image.
3. **Enforce boundaries outside DSH — do not disable internal Cordis plugins:**
   - Do **not** disable internal DSH rows (`plugin-manager`, `tool-plugin-manager`, `tool-web`, `dsh-tui-*`, `ui-*`) in `hardened-*.patch.yml`; other bundles depend on them via Cordis `inject` (disabling `plugin-manager` breaks `dsh-tui` agent creation).
   - Only `session-telemetry-otel` is disabled in `hardened-base.patch.yml`. Security boundaries are enforced externally via KVM, the host egress allowlist (`egress-allowlist.txt` local override or `.example`), read-only `/opt/dsh-profiles-seed`, and stripped package managers.
4. **Single source of truth for LLM config:**
   - Do **not** set `LOCAL_LLM_PROVIDER`, `LOCAL_LLM_BASE_URL`, or `LOCAL_LLM_MODEL` in `Sandboxfile` — doing so silently overrides defaults edited in `models.patch.yml`.
5. **Secrets & host hygiene:**
   - Never pass real external API keys via plain `-e` env vars; use `dsh-sbx --secret 'ENV[:OPTS]@HOST[,HOST...]'` (guest only sees `$MSB_<ENV>` placeholder).
   - Never mount host `~/.kube/config`, `~/.ssh`, or `~/.gnupg` wholesale; use `dsh-sbx --k8s-context` / `--k8s-kubeconfig` (`scripts/k8s-readonly-kubeconfig.sh`) and `--vsock` agent forwarding (`--ssh-agent`, `--ssh-sign`, `--gpg-key` via host `agent-extra-socket`) so private keys never enter the VM.
   - Never commit `.env` files or modify user dotfiles (`~/.zshrc`, etc.) outside this repo without explicit permission.

## 3. Repository Layout

| Path | Role | Rebuild image on edit? |
|---|---|---|
| `Dockerfile` | Hash-pinned 2-stage multi-stage Alpine image (`node:24-alpine@sha256:...`, an OCI index covering `linux/amd64` + `linux/arm64`), CLI tools (`gh`, `make`, `ssh`, `gpg`, `socat`, …), Docker engine/CLI (`docker-engine`, `docker-cli`, buildx, compose), rootless `podman`/`podman-compose`, `kubectl`, `grype`, `python3` & `uv`, `pnpm` install, package manager removal (zero `doas`/`sudo`/`kind`/`gpg-agent`) | Yes (`./scripts/build.sh`) |
| `versions.env` | Single source of truth for `DSH_VERSION`, `DSH_TUI_VERSION` | Yes |
| `deps/cli/` & `deps/dsh-tui/` | SHA-512 `pnpm-lock.yaml` manifests + Corepack SHA-512 `packageManager` | Yes |
| `skills/` | Git submodules (commit-SHA pinned, Renovate `git-submodules`) & local custom skills baked read-only into `/opt/dsh-skills`, discovered via the `<DSH_HOME>/skills` symlink (works in all profiles, incl. web presets) | Yes (`./scripts/build.sh`) |
| `hardened-{base,tui,web}.patch.yml.example` | Tracked generic DSH Cordis overlay templates (local `hardened-*.patch.yml` overrides are gitignored; baked into `/etc/dsh/`, `root:root 0444`) | Yes |
| `dsh-entrypoint.sh` | Guest entrypoint (`/usr/local/bin/dsh-sandbox`): `rshared` + `/dev/{fuse,net/tun}`, root `dockerd` (`$DOCKER_HOST=/var/run/docker.sock`) + rootless `podman.sock` (`--containers`), `su-exec` drop to UID 1000, `--vsock` SSH/GPG agent bridges, `GH_GIT_BASIC` git header, registry mirror config, profile seed symlinks, official Linear connector and web optional bundles merged into the web profile manifest, `tui`/`web`/`headless`/`acp` | Yes |
| `Sandboxfile` | Base strict air-gapped microsandbox config (`policy: none`, `host:tcp:8000`, persistent state volumes, English locale) | No |
| `models.patch.yml.example` | Tracked LLM & provider template (copy to gitignored `models.patch.yml`, mounted `:ro` -> `/etc/dsh/models.patch.yml`) | No |
| `mcp.patch.yml.example` | Tracked non-SearXNG MCP server template (copy to gitignored `mcp.patch.yml`, mounted `:ro` -> `/etc/dsh/mcp.patch.yml`; SearXNG stays in `hardened-base`) | No |
| `services/docker-compose.yml` | 100% prebuilt, capability-hardened SearXNG + MCP (`:8889`/`:8890`, optional `MCP_SEARXNG_HARDEN=true`) and pull-through OCI registry mirror (`--profile registry`, `:5000`, `registry:3`) | No |
| `egress-allowlist.txt.example` & `egress-docs.txt.example` | Tracked default developer HTTPS (`:443`) egress allowlist and stricter read-only docs allowlist (`--docs-only`) loaded by `scripts/dsh-sbx`; local `egress-allowlist.txt` / `egress-docs.txt` overrides are gitignored | No |
| `scripts/dsh-sbx` | Primary fail-closed microsandbox launcher (`--resume`, `--model`, `--provider`, `--secret`, `--github-ro`, `--github-mcp-ro`, `--git-identity`/`--git-name`/`--git-email`, `--ssh-agent`/`--ssh-sign`/`--ssh-known-hosts`, `--gpg-key`, `--allow`, `--allow-file`, `--docs-only`, `--airgapped`, `--ro`, `--copy-workspace`, `--worktree`, `--review`, `--ephemeral-state`, `--state`, `--cpus`, `--memory`, `--disk`, `--web-port`, `--containers`, `--registry-mirror`, `--k8s-*`, `--dry-run`) | No |
| `scripts/build.sh` | Verifies version parity, auto-detects the container engine (`docker`, else `podman`; `--engine` override) and the host arch (`linux/amd64`/`linux/arm64`), builds `ghcr.io/mrusso99/dsh-sandbox:<DSH_VERSION>` (`--platform <p>` / `--platform linux/amd64,linux/arm64 --push` for a manifest list, `--no-cache` supported), and loads it into `msb` via `<engine> save` (handles `msb 0.8.3` & `0.8.5+`) | No |
| `scripts/test.sh` | Multi-tier regression suite (`--static`, `--msb`, `--ci`, `--all`) | No |
| `scripts/canary.sh` + `scripts/canary_guest.mjs` | Live guest boundary isolation canary | No |
| `scripts/k8s-readonly-kubeconfig.sh` | Generates short-lived namespace-scoped read-only ServiceAccount kubeconfig (no `secrets`, no write/`exec`) | No |
| `scripts/review-diff.sh` | Post-session persistence-vector diff review (hooks & symlinks, `Makefile`, CI, `.cargo/`, `.npmrc`, `AGENTS.md`, etc.) | No |
| `scripts/skills.sh` | Manages image-baked DSH skills under `skills/` (`list`, `check`, `add <https-url> [name]`, `remove <name>`, `update [name]`; validates `SKILL.md` frontmatter and auto-rolls back invalid repos) | No |
| `.github/workflows/pr-tests.yml` | SHA-pinned PR regression gate on every PR (`contents: read`): `./scripts/test.sh --static`, ShellCheck, Markdown link check, and `./scripts/test.sh --ci` | No |
| `.github/workflows/build-and-scan.yml` | SHA-pinned CI: multi-arch (`linux/amd64` on `ubuntu-latest`, `linux/arm64` on `ubuntu-24.04-arm`) build, Trivy OS scan, `project-copacetic/copa-action`, `./scripts/test.sh --ci`, Trivy SARIF + High/Critical gate per arch, `docker buildx imagetools create` manifest list merge on GHCR, and `actions/attest-build-provenance` SLSA attestation | No |
| `renovate.json` | Automated weekly SHA/digest/lockfile/version/submodule pinning across Docker, Actions, `versions.env`, `Sandboxfile`, `deps/`, and `skills/` (never automerges DSH/plugin/skill updates) | No |
| `docs/{architecture,configuration,operations}.md` | Modular architecture, threat-model, configuration, and operations guides | No |

## 4. Critical Implementation Gotchas

- **Shared ESM `node_modules` symlink:** Both `/opt/dsh-profiles-seed/node_modules` (`Dockerfile`) and `$DSH_HOME/profiles/node_modules` (`dsh-entrypoint.sh`) **must** symlink to `/opt/dsh-cli/node_modules` so `dsh-tui` resolves `@deepseek-ai/cordis` and `@deepseek-ai/schemastery` from the single CLI module instance without `ERR_MODULE_NOT_FOUND`.
- **Official web bundles (Linear + shipped optional set):** `deps/cli` pins `@deepseek-ai/dsh-linear`; `dsh-entrypoint.sh` idempotently merges it into the writable `$DSH_HOME/profiles/web/package.json` dependencies and `dsh.profile.bundles`, and appends the shipped optional web bundles to `dsh.profile.bundles` (no dependency entry; they ship in the DSH dependency tree): Connectors, Forge, session search, timeline, session auto-resume, terminals, Developer tools (`inspector-profile`), and Office preview. The Linear bundle's patch inserts the `linear` row, which requires `dsh-web-app`'s MCP manager (not available in TUI/headless/ACP). Do not seed `web` as a read-only profile or insert duplicate bundle rows; keep `linear.app` and `*.linear.app` in the default egress allowlist. DSH derives OAuth redirect URIs from its web bind origin, so the entrypoint binds `127.0.0.1` and proxies from `eth0` (OAuth servers reject plain-HTTP non-loopback redirects). Forge GitHub status needs an in-guest `gh auth login --hostname github.com`; its provider scrubs `GH_TOKEN`/`GITHUB_TOKEN`, so `--github-ro` does not authenticate Forge. Developer tools starts a local NodeJS inspector and unredacted Host fetch capture; Office preview renders only in Desktop (Web retains the existing preview).
- **Host-mounted overlays & local allowlists:** `models.patch.yml`, `mcp.patch.yml`, `egress-allowlist.txt`, and `egress-docs.txt` are local/gitignored with tracked `.example` templates. `dsh-sbx` mounts `mcp.patch.yml` (or its `.example` fallback) read-only at `/etc/dsh/mcp.patch.yml`; `dsh-entrypoint.sh` applies it after `models.patch.yml`, for all profiles. Keep only non-SearXNG MCP servers in `mcp.patch.yml`; the SearXNG rows belong in `hardened-base.patch.yml` (web: static `@deepseek-ai/dsh-mcp-manager/server` row so it appears under Connections; non-web: direct `@deepseek-ai/dsh-mcp-client` row). Manager-backed rows (for example Grafana via `@deepseek-ai/dsh-mcp-manager/server`) need `disabled: !!js "ctx.get('profileContext')?.name !== 'web'"` so TUI/headless/ACP do not warn (`ctx.get('mcpManager') === undefined` fails to load), and their `config` must stay expression-free for the Connectors tab. `scripts/dsh-sbx` reads local egress allowlists first and falls back to their `.example` templates; both paths are covered by `scripts/test.sh` hygiene checks.
- **English locale defaults:** Alpine sets no locale by default and `dsh-tui` falls back to Chinese (`zh`) unless `DSH_TUI_LANG=en` and `LANG=en_US.UTF-8` are set (both are pinned in `Dockerfile` and `Sandboxfile`).
- **`dsh web` inside microsandbox:** DSH rejects `--host 0.0.0.0`; `dsh-entrypoint.sh` detects the guest `eth0` IPv4 via `ip -4` (falling back to Node), runs `socat` as an ingress proxy on `<eth0>:<port> -> 127.0.0.1:<port>`, binds DSH to `127.0.0.1` (keeping OAuth callback URLs loopback), passes `--public-url http://127.0.0.1:<port>/` + `--trusted-host`, and `dsh-sbx web` passes `--net-default-ingress allow -p 127.0.0.1:<port>:<port>`. Launcher flags (`--dump-config`, `--help`) must be handled before `--no-open`/`--host`.
- **In-VM Docker daemon + rootless Podman:** `--containers` uses `security: default` (Docker-in-Docker is incompatible with `restricted`), starts `dockerd` as guest root before `su-exec` drops to UID `1000`, and gives Docker a private ext4 data disk at `/var/lib/docker` (`--mount-owned`); `docker-cli` replaces `podman-docker` (both own `/usr/bin/docker`). Rootless Podman still needs `NETAVARK_FW=none`, `/lib/modules` present, `passt` (`pasta`), `fuse-overlayfs`, `chmod 4755 /usr/bin/newuidmap /usr/bin/newgidmap`, `mount --make-rshared /`, and `chmod 0666 /dev/fuse /dev/net/tun` at boot.
- **`msb` version compatibility:** `msb 0.8.3` lacks `msb load --materialize` and `msb check`; `scripts/build.sh` feature-detects both flags.
- **linux/arm64 musl native-dep workarounds (do not remove):** two DSH dependencies ship glibc-only arm64 prebuilds that break on Alpine arm64, and the `Dockerfile` builder stage compensates for both:
  1. **`koffi` 3.x** ships `linux_arm64` (glibc) *and* `musl_arm64`, and its loader tries the glibc build **first**. On musl that load aborts the whole process (`terminate called after throwing an instance of 'std::system_error'`) instead of throwing a catchable JS error, so the musl fallback never runs and every `bash` tool call dies. The Dockerfile deletes `@koromix/koffi-linux-*/linux_*`, leaving only the musl build (verified on amd64 too).
  2. **`node-pty`**'s `prebuilds/linux-arm64/pty.node` is dynamically linked to `ld-linux-aarch64.so.1` and cannot load on musl (the `linux-x64` prebuild is fine). The Dockerfile rebuilds it from its vendored sources with the node-gyp bundled in the SHA-pinned `node:24-alpine` image (`--nodedir=/usr/local`, no extra downloads), then drops the temporary `python3/make/g++` toolchain.
  Both are caught by the `linux/arm64` CI leg (`./scripts/test.sh --ci` includes a real bash-tool E2E) — an arm64 image that boots but cannot execute a tool still passes every other check.

## 5. Managing Image-Baked Skills (`skills/`)

Skills under `skills/` are baked read-only into `/opt/dsh-skills` (`root:root`, `a+rX,a-w`) at image build time. DSH discovers them via its user-dsh root `<DSH_HOME>/skills` (a symlink to `/opt/dsh-skills`, created in the image and re-created by `dsh-entrypoint.sh` for `--ephemeral-state`), so no `skill-filesystem` `customSkillDirs` config is needed — this also covers the web profile, whose presets mount their own `skill-filesystem` rows. Directory bundles are staged under their frontmatter `name` (DSH requires kebab-case `name` + `description`; invalid skills are skipped silently).

When the user asks to add, update, or remove a skill, always use **`./scripts/skills.sh`** (never hand-edit `.gitmodules` or use SSH URLs):

```bash
# List installed skills, staged paths, and pinned submodule SHAs:
./scripts/skills.sh list

# Add an upstream skill repo as a commit-SHA-pinned git submodule (HTTPS only; auto-validates SKILL.md & rolls back on error):
./scripts/skills.sh add https://github.com/<owner>/<repo>.git [optional-name]

# Validate all skills (initialized, valid name/description frontmatter, zero staging collisions):
./scripts/skills.sh check

# Update one or all skill submodules to latest upstream commit:
./scripts/skills.sh update [name]

# Cleanly remove a skill submodule (deinit + git rm + .git/modules cleanup) or local skill:
./scripts/skills.sh remove <name>
```

**Skill agent rules:**
- **Review before adding:** Before running `./scripts/skills.sh add`, inspect the upstream repo's `SKILL.md` and any bundled `scripts/` for suspicious network calls, prompt injection, or unexpected binaries.
- **Supported layouts:** `Dockerfile` automatically detects flat `skills/<name>.md`, root `skills/<name>/SKILL.md`, and nested multi-harness repos (`skills/<repo>/skills/<name>/SKILL.md` or `.agents/skills/<name>/SKILL.md`), stripping `.git`, `.github`, editor plugin wrappers, `tests/`, `evals/`, and JS `package*.json`/lockfiles so Trivy never flags skill dev tooling.
- **CI & Renovate:** `.gitmodules` must use `https://` URLs so `actions/checkout` (`submodules: recursive`) works without SSH keys. Renovate (`git-submodules` enabled in `renovate.json`) opens grouped `dsh-skills` PRs (`automerge: false`).
- **Tests:** If a newly added skill includes self-contained scripts or you want regression coverage, check `scripts/test.sh` (`--ci` verifies `/opt/dsh-skills` readability, immutability, the `<DSH_HOME>/skills` symlink, and zero `.git`/lockfile leakage).

## 6. Testing & Verification

Always validate changes before concluding:

```bash
# 1. Fast offline static/syntax/pin check (<1s; always run):
./scripts/test.sh --static

# 2. If image-baked files changed, rebuild & reload into msb:
./scripts/build.sh

# 3. Full live microsandbox regression suite (static + canary + allowlist + --airgapped + --ephemeral-state + --secret + English PTY tui + web + live local LLM):
./scripts/test.sh

# 4. CI container verification (runs in GitHub Actions without KVM):
./scripts/test.sh --ci
```
