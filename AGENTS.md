# AGENTS.md — `dsh-sandbox`

Guidance for AI coding agents working in this repository.

## 1. Overview

`dsh-sandbox` is a hardened **Alpine Linux (`node:24-alpine`, musl)** microVM sandbox for **DeepSeek Harness (DSH)** running on Linux (`x86_64` + KVM) via **microsandbox (`msb`)**.

- **Default inference:** Any local OpenAI-compatible LLM server on host `127.0.0.1:8000` (vLLM, llama.cpp, Ollama, LiteLLM, Radiance, etc.), configured in gitignored host-mounted `models.patch.yml` (template: `models.patch.yml.example`).
- **Default companion services (`services/docker-compose.yml`):** Local **SearXNG** (`127.0.0.1:8889`) and **Honcho** (`127.0.0.1:8002`, consumed by the official `@honcho-ai/dsh-honcho` plugin).
- **Default network policy:** Deny-by-default host-side firewall (`Sandboxfile` `policy: none` -> `host:tcp:8000`), layered by `scripts/dsh-sbx` with `egress-allowlist.txt` (HTTPS `:443` + `--tls-intercept`, blocking all unlisted websites, raw IPs, and DNS lookups), SearXNG (`:8889`), and Honcho (`:8002`). One-flag strict lockdown: `dsh-sbx --airgapped`.

## 2. Hard Rules & Invariants

Respect these rules strictly on every change:

1. **Official packages & images only — no community plugins or custom glue:**
   - Only install official DSH/vendor packages (`@deepseek-ai/dsh`, `@deepseek-harness-tui/dsh-tui`, `@honcho-ai/dsh-honcho`). Do **not** add community DSH plugins or custom MCP bridges unless the user explicitly asks.
   - `services/docker-compose.yml` must use **100% prebuilt, `@sha256:`-pinned official OCI images** (zero `build:` blocks).
   - GitHub Actions must use official SHA-pinned actions only (`aquasecurity/trivy-action`, `project-copacetic/copa-action`, `github/codeql-action/upload-sarif`, `docker/*`, `actions/checkout`) — no custom scanner converters or bespoke patch scripts.
2. **100% hash-pinned supply chain (Renovate-managed):**
   - `Dockerfile` `FROM` and all `services/docker-compose.yml` images must be `@sha256:` digest-pinned.
   - All GitHub Actions `uses:` must be pinned to 40-char commit SHAs with a trailing `# vX.Y.Z` comment.
   - `pnpm` is SHA-512 pinned via Corepack `packageManager` in `deps/cli/package.json` and `deps/dsh-tui/package.json`.
   - Dependencies are installed with `pnpm install --frozen-lockfile --ignore-scripts`; transitive security overrides (e.g. `undici`) go in `deps/cli/pnpm-workspace.yaml` (`overrides:`), **not** `package.json` (`pnpm v11` ignores `package.json` `pnpm.overrides`).
   - Zero Node package managers (`pnpm`, `pnpx`, `npm`, `npx`, `corepack`, `yarn`) may remain in the runtime image.
3. **Enforce boundaries outside DSH — do not disable internal Cordis plugins:**
   - Do **not** disable internal DSH rows (`plugin-manager`, `tool-plugin-manager`, `tool-web`, `dsh-tui-*`, `ui-*`) in `hardened-*.patch.yml`; other bundles depend on them via Cordis `inject` (disabling `plugin-manager` breaks `dsh-tui` agent creation).
   - Only `session-telemetry-otel` is disabled in `hardened-base.patch.yml`. Security boundaries are enforced externally via KVM, host `egress-allowlist.txt`, read-only `/opt/dsh-profiles-seed`, and stripped package managers.
4. **Single source of truth for LLM config:**
   - Do **not** set `LOCAL_LLM_PROVIDER`, `LOCAL_LLM_BASE_URL`, or `LOCAL_LLM_MODEL` in `Sandboxfile` — doing so silently overrides defaults edited in `models.patch.yml`.
5. **Secrets & host hygiene:**
   - Never pass real external API keys via plain `-e` env vars; use `dsh-sbx --secret 'ENV[:OPTS]@HOST[,HOST...]'` (guest only sees `$MSB_<ENV>` placeholder).
   - Never mount host `~/.kube/config` wholesale; use `dsh-sbx --k8s-context` / `--k8s-kubeconfig` (`scripts/k8s-readonly-kubeconfig.sh`).
   - Never commit `services/.env` or modify user dotfiles (`~/.zshrc`, etc.) outside this repo without explicit permission.

## 3. Repository Layout

| Path | Role | Rebuild image on edit? |
|---|---|---|
| `Dockerfile` | Hash-pinned 2-stage multi-stage Alpine image (`node:24-alpine@sha256:...`), CLI tools, rootless Podman & `kubectl`, `pnpm` install, package manager removal (zero `doas`/`sudo`/`kind`) | Yes (`./scripts/build.sh`) |
| `versions.env` | Single source of truth for `DSH_VERSION`, `DSH_TUI_VERSION`, `DSH_HONCHO_VERSION` | Yes |
| `deps/cli/` & `deps/dsh-tui/` | SHA-512 `pnpm-lock.yaml` manifests + Corepack SHA-512 `packageManager` | Yes |
| `hardened-{base,tui,web}.patch.yml.example` | Tracked generic DSH Cordis overlay templates (local `hardened-*.patch.yml` overrides are gitignored; baked into `/etc/dsh/`, `root:root 0444`) | Yes |
| `dsh-entrypoint.sh` | Guest entrypoint (`/usr/local/bin/dsh-sandbox`): `rshared` + `/dev/{fuse,net/tun}` (`--containers`), `su-exec` drop to UID 1000, profile seed symlinks, `tui`/`web`/`headless`/`acp` | Yes |
| `Sandboxfile` | Base strict air-gapped microsandbox config (`policy: none`, `host:tcp:8000`, persistent state volumes, English locale) | No |
| `models.patch.yml.example` | Tracked LLM & provider template (copy to gitignored `models.patch.yml`, mounted `:ro` -> `/etc/dsh/models.patch.yml`) | No |
| `egress-allowlist.txt` | Default authorized HTTPS (`:443`) egress domain allowlist loaded by `scripts/dsh-sbx` | No |
| `scripts/dsh-sbx` | Primary fail-closed microsandbox launcher (`--resume`, `--model`, `--provider`, `--secret`, `--allow`, `--allow-file`, `--airgapped`, `--ephemeral-state`, `--web-port`, `--containers`, `--k8s-*`, `--dry-run`) | No |
| `scripts/build.sh` | Verifies version parity, builds `ghcr.io/mrusso99/dsh-sandbox:<DSH_VERSION>` (`--no-cache` supported), and loads into `msb` (handles `msb 0.8.3` & `0.8.5+`) | No |
| `scripts/test.sh` | Multi-tier regression suite (`--static`, `--msb`, `--ci`, `--all`) | No |
| `scripts/canary.sh` + `scripts/canary_guest.mjs` | Live guest boundary isolation canary | No |
| `scripts/k8s-readonly-kubeconfig.sh` | Generates short-lived namespace-scoped read-only ServiceAccount kubeconfig (no `secrets`, no write/`exec`) | No |
| `scripts/review-diff.sh` | Post-session persistence-vector diff review (hooks & symlinks, `Makefile`, CI, `.cargo/`, `.npmrc`, `AGENTS.md`, etc.) | No |
| `services/docker-compose.yml` | 100% prebuilt, capability-hardened host stack for SearXNG (`:8889`) & Honcho (`:8002`, `network_mode: host`, auto `alembic upgrade head`) | No |
| `.github/workflows/pr-tests.yml` | SHA-pinned PR regression gate on every PR (`contents: read`): `./scripts/test.sh --static`, ShellCheck, Markdown link check, and `./scripts/test.sh --ci` | No |
| `.github/workflows/build-and-scan.yml` | SHA-pinned CI: multi-stage build, Trivy OS scan, `project-copacetic/copa-action`, `./scripts/test.sh --ci`, Trivy SARIF + High/Critical gate | No |
| `renovate.json` | Automated weekly SHA/digest/lockfile/version pinning across Docker, Compose, Actions, `versions.env`, `Sandboxfile`, and `deps/` (never automerges DSH/plugin updates) | No |
| `docs/{architecture,configuration,operations}.md` | Modular architecture, threat-model, configuration, and operations guides | No |

## 4. Critical Implementation Gotchas

- **Shared ESM `node_modules` symlink:** Both `/opt/dsh-profiles-seed/node_modules` (`Dockerfile`) and `$DSH_HOME/profiles/node_modules` (`dsh-entrypoint.sh`) **must** symlink to `/opt/dsh-cli/node_modules` so `dsh-tui` and `@honcho-ai/dsh-honcho` resolve `@deepseek-ai/cordis` and `@deepseek-ai/schemastery` from the single CLI module instance without `ERR_MODULE_NOT_FOUND`.
- **English locale defaults:** Alpine sets no locale by default and `dsh-tui` falls back to Chinese (`zh`) unless `DSH_TUI_LANG=en` and `LANG=en_US.UTF-8` are set (both are pinned in `Dockerfile` and `Sandboxfile`).
- **`dsh web` inside microsandbox:** DSH rejects `--host 0.0.0.0`; `dsh-entrypoint.sh` prefers `eth0` via `ip -4` (falling back to Node), passes `--public-url http://127.0.0.1:<port>/` + `--trusted-host`, and `dsh-sbx web` passes `--net-default-ingress allow -p 127.0.0.1:<port>:<port>`. Launcher flags (`--dump-config`, `--help`) must be handled before `--no-open`/`--host`.
- **Local LLM + Honcho loopback networking:** Local inference servers often bind `127.0.0.1:8000`, so `honcho-api` and `honcho-deriver` run `network_mode: host` (hardened with `cap_drop: [ALL]`, `no-new-privileges`, `read_only: true`, bound strictly to `127.0.0.1:8002`, Postgres on `127.0.0.1:5433`, Redis on `127.0.0.1:6380`). `honcho-api` runs `/app/.venv/bin/alembic upgrade head` before `fastapi run` so vector schema migrations apply idempotently.
- **In-VM rootless Podman:** Microsandbox's `libkrunfw` kernel requires `NETAVARK_FW=none`, `/lib/modules` present, `passt` (`pasta`), `fuse-overlayfs`, `chmod 4755 /usr/bin/newuidmap /usr/bin/newgidmap`, `mount --make-rshared /`, and `chmod 0666 /dev/fuse /dev/net/tun` at boot before permanently dropping to UID `1000` (zero `doas`/`sudo`).
- **`msb` version compatibility:** `msb 0.8.3` lacks `msb load --materialize` and `msb check`; `scripts/build.sh` feature-detects both flags.

## 5. Testing & Verification

Always validate changes before concluding:

```bash
# 1. Fast offline static/syntax/pin/Compose check (<1s; always run):
./scripts/test.sh --static

# 2. If image-baked files changed, rebuild & reload into msb:
./scripts/build.sh

# 3. Full live microsandbox regression suite (static + canary + allowlist + --airgapped + --ephemeral-state + --secret + English PTY tui + web + live local LLM):
./scripts/test.sh

# 4. CI container verification (runs in GitHub Actions without KVM):
./scripts/test.sh --ci
```
