# Configuration Guide

All personal overlays and model/provider definitions are **gitignored**. The repository ships generic `.example` templates so fresh clones and CI work out of the box without leaking workstation-specific endpoints or credentials.

---

## 1. Local Patch Files & `.example` Templates

| Tracked Template | Local Gitignored Override | Rebuild Required? |
|---|---|---|
| [models.patch.yml.example](../models.patch.yml.example) | `models.patch.yml` | **No** (mounted `:ro` at runtime) |
| [mcp.patch.yml.example](../mcp.patch.yml.example) | `mcp.patch.yml` | **No** (mounted `:ro` at runtime) |
| [egress-allowlist.txt.example](../egress-allowlist.txt.example) | `egress-allowlist.txt` | **No** (read by `dsh-sbx` on the host) |
| [egress-docs.txt.example](../egress-docs.txt.example) | `egress-docs.txt` | **No** (read by `dsh-sbx --docs-only` on the host) |
| [hardened-base.patch.yml.example](../hardened-base.patch.yml.example) | `hardened-base.patch.yml` | Yes (`./scripts/build.sh`) |
| [hardened-tui.patch.yml.example](../hardened-tui.patch.yml.example) | `hardened-tui.patch.yml` | Yes (`./scripts/build.sh`) |
| [hardened-web.patch.yml.example](../hardened-web.patch.yml.example) | `hardened-web.patch.yml` | Yes (`./scripts/build.sh`) |

- **`dsh-sbx`** automatically mounts `models.patch.yml` and `mcp.patch.yml` if present, falling back to their `.example` templates (override per run with `--models-file <path>` / `--mcp-file <path>` or `DSH_MODELS_FILE` / `DSH_MCP_FILE`). `mcp.patch.yml` carries non-SearXNG MCP servers; the SearXNG MCP row stays in `hardened-base.patch.yml`.
- **Egress allowlists:** `dsh-sbx` reads local `egress-allowlist.txt` / `egress-docs.txt` when present, otherwise falls back to `egress-allowlist.txt.example` / `egress-docs.txt.example`. Override per run with `DSH_ALLOWLIST_FILE` / `DSH_DOCS_ALLOWLIST_FILE`; use `--allow-file` for extra entries and `--no-allowlist` to skip the default.
- **`Dockerfile`** automatically bakes local `hardened-*.patch.yml` overrides if present, falling back to `hardened-*.patch.yml.example` in fresh clones and CI.
- **Single source of truth for default model/provider:** Do **not** set `LOCAL_LLM_PROVIDER`, `LOCAL_LLM_BASE_URL`, or `LOCAL_LLM_MODEL` in `Sandboxfile`. Editing `agent-default-model` in `models.patch.yml` automatically applies to `tui`, `headless`, `web`, and `acp` on the next launch with zero image rebuilds.

---

## 2. Configuring LLM Providers (`models.patch.yml`)

Create your local config once:

```bash
cp models.patch.yml.example models.patch.yml
```

### Local OpenAI-Compatible Servers (vLLM, llama.cpp, Ollama, LiteLLM, LM Studio, Radiance)

`Sandboxfile` allows host loopback TCP port `8000` (`host:tcp:8000`) by default, reachable inside the VM at `http://host.microsandbox.internal:8000/v1`:

```yaml
- id: llm-pi-ai
  config:
    providers:
      local:
        displayName: Local LLM (OpenAI-Compatible)
        apiKeyEnv: LOCAL_LLM_API_KEY
        api: openai-completions
        baseURL: !!js process.env.LOCAL_LLM_BASE_URL || 'http://host.microsandbox.internal:8000/v1'
        compat:
          maxTokensField: max_tokens
          supportsDeveloperRole: false
          supportsStore: false
          thinkingFormat: openai
        models:
          - id: my-coder-model
            name: My Local Coder
            contextWindow: 131072
            maxTokens: 16384
            input: [text, image]

- id: agent-default-model
  config:
    provider: !!js process.env.LOCAL_LLM_PROVIDER || 'local'
    model: !!js process.env.LOCAL_LLM_MODEL || 'my-coder-model'
```

- **Different local port (e.g., Ollama on `:11434`):** Add a provider pointing at `http://host.microsandbox.internal:11434/v1` and pass `--allow host:tcp:11434` (or add `host:tcp:11434` to `Sandboxfile`).
- **Per-session overrides:** `dsh-sbx --provider ollama --model qwen2.5-coder:32b` (or switch interactively via `/model` inside DSH).

### Remote API Providers with Host-Side `--secret` Proxying

**Never** pass real API keys via plain `-e` environment variables. Declare the provider in `models.patch.yml` (referencing an `apiKeyEnv`), export the key on your **host** shell, and pass `--secret 'ENV[:OPTS]@HOST[,HOST...]'`:

```yaml
- id: llm-pi-ai
  config:
    providers:
      my-gateway:
        displayName: My Custom Gateway
        apiKeyEnv: MY_GATEWAY_API_KEY
        api: openai-completions        # also: openai-responses | anthropic-messages | google-generative-ai
        baseURL: https://llm.my-domain.com/v1
        headers:
          X-Tenant: dev
        models:
          - id: my-custom-model
            name: My Custom Model
            contextWindow: 131072
            maxTokens: 16384
```

```bash
export MY_GATEWAY_API_KEY="sk-..."
dsh-sbx --provider my-gateway --model my-custom-model \
  --secret 'MY_GATEWAY_API_KEY@llm.my-domain.com'
```

- **Zero guest exposure:** Inside the VM, DSH only sees the placeholder `$MSB_MY_GATEWAY_API_KEY`.
- **Automatic allowlist + TLS intercept:** `--secret` automatically enables `--tls-intercept` and allows `<host>:tcp:443`. (Combining `--secret` with `--no-tls-intercept` fails closed.)
- **Exfiltration kill-switch:** Default `--secret-action block-and-terminate` terminates the microVM if code attempts to transmit the placeholder to any non-matching host.
- **Placement & multi-host options:**
  - Specific headers: `--secret 'MY_KEY:headers=[X-Api-Key]@llm.my-domain.com'`
  - Query or body: `--secret 'MY_KEY:query@llm.my-domain.com'` or `--secret 'MY_KEY:body@llm.my-domain.com'`
  - Multiple hosts: `--secret 'MY_KEY@api1.my-domain.com,api2.my-domain.com'`

### Read-Only GitHub Access (`--github-ro` & `--github-mcp-ro`)

Create a **Fine-Grained Personal Access Token** on GitHub scoped strictly to the target repositories with **Read-only** permissions (`Contents`, `Issues`, `Pull requests`, `Metadata`, optionally `Actions`) and a short expiration, export it on your **host** shell, and choose either or both modes:

```bash
export GH_TOKEN="github_pat_..."

# 1. `gh` CLI + `git clone/fetch` over HTTPS (zero PAT inside VM):
dsh-sbx --github-ro

# 2. Official GitHub read-only MCP (`https://api.githubcopilot.com/mcp/readonly` + `X-MCP-Readonly: true`):
#    Can be combined with `--airgapped` so direct `github.com`/`api.github.com` egress stays blocked!
dsh-sbx --airgapped --github-mcp-ro

# 3. Both together:
dsh-sbx --github-ro --github-mcp-ro
```

- **Zero guest exposure:** `--github-ro` passes `GH_TOKEN@api.github.com,raw.githubusercontent.com,codeload.github.com` and pre-encodes `x-access-token:<PAT>` **on the host** into `GH_GIT_BASIC@github.com`. Inside the guest, `gh` sees `$MSB_GH_TOKEN` and `git` receives `http.https://github.com/.extraHeader = Authorization: Basic $MSB_GH_GIT_BASIC` via `GIT_CONFIG_*` env vars (never touching `/workspace/.git/config`).
- **Exfiltration kill-switch:** Any attempt inside the VM to send `$MSB_GH_TOKEN`, `$MSB_GH_GIT_BASIC`, or `$MSB_MCP_GITHUB_TOKEN` to another domain triggers `block-and-terminate`.
- **Optional separate token for MCP:** Export `MCP_GITHUB_TOKEN` if you want a distinct PAT from `GH_TOKEN`.
- **Host `gh auth token` is not a read-only token source:** `gh auth token` only prints the existing `gh` login token (minimum scopes `repo`, `read:org`, `gist`; long-lived). GitHub CLI cannot mint a short-lived read-only token. Use a fine-grained read-only PAT with short expiration as above, or a GitHub App installation token (one hour) minted on the host from the App's private key.

### Opt-In Git Identity, SSH Agent & GPG Signing (Zero Private Keys in VM)

Nothing from host `~/.gitconfig`, `~/.ssh`, or `~/.gnupg` is exposed by default. Pass explicit flags per session when needed—private SSH and GPG keys **never** enter the microVM:

```bash
# 1. Opt-in Git author/committer identity (host git config or explicit overrides):
dsh-sbx --git-identity
dsh-sbx --git-name "Alice Dev" --git-email "alice@example.com"

# 2. SSH agent forwarding over `msb --vsock` (private keys stay on host; pair with ssh-add -c or YubiKey):
dsh-sbx --ssh-agent --ssh-known-hosts ~/.ssh/known_hosts --allow github.com:tcp:22
#    Or use a dedicated/filtered agent socket:
dsh-sbx --ssh-agent-sock /tmp/dedicated-agent.sock --allow github.com:tcp:22

# 3. Git SSH commit/tag signing via forwarded host SSH agent (works completely --airgapped!):
#    Pass ONLY a .pub public key file, an `ssh-...` string, or `auto` (private key files are rejected):
dsh-sbx --airgapped --git-identity --ssh-sign ~/.ssh/id_ed25519.pub

# 4. Git GPG commit/tag signing via restricted host `S.gpg-agent.extra` over `--vsock` (works --airgapped!):
#    Exports ONLY the selected public key (:ro, cleaned up on exit); host pinentry/YubiKey approves every sign,
#    and GnuPG's extra-socket blocks secret key export, passphrase changes, and trustdb edits:
dsh-sbx --airgapped --git-identity --gpg-key <KEYID-or-auto>
```

- **No local `gpg-agent` in the image:** Only Alpine's public-key `gpg` binary is installed (`gpg.conf` enforces `no-autostart`), so guest `gpg` strictly delegates signing operations to the host `agent-extra-socket` over `--vsock`.
- **Fail-closed guards:** `--ssh-sign` refuses files containing `PRIVATE KEY`; `--ssh-sign` and `--gpg-key` are mutually exclusive; outbound SSH port `22` remains blocked by `smoltcp` unless explicitly allowed (`--allow <host>:tcp:22`).

---

## 2b. Local Companion Services: SearXNG & OCI Registry Mirror

`services/docker-compose.yml` runs 100% prebuilt, `@sha256:`-pinned, capability-hardened (`cap_drop: [ALL]`, `no-new-privileges`, loopback-only) companion services:

```bash
cd services
cp .env.example .env
sed -i "s/replace-with-openssl-rand-hex-32/$(openssl rand -hex 32)/" .env   # SEARXNG_SECRET
sed -i "s/replace-with-openssl-rand-hex-32/$(openssl rand -hex 32)/" .env   # MCP_SEARXNG_AUTH_TOKEN
podman compose --profile searxng up -d        # or: docker compose …
podman compose --profile registry up -d       # optional pull-through OCI mirror on 127.0.0.1:5000
```

- **Hardened SearXNG MCP (`MCP_SEARXNG_HARDEN=true`):** Enables Bearer auth (`MCP_SEARXNG_AUTH_TOKEN`) and strict DNS-rebinding Host/Origin validation on `mcp-searxng` in addition to its built-in DNS-resolving SSRF guard against private/loopback/metadata IPs. Export the matching `MCP_SEARXNG_AUTH_TOKEN` on your host shell so `dsh-sbx` forwards it. The Web profile's SearXNG row (listed under **Plugins → Connectors**) reads the token through the `${credential:MCP_SEARXNG_AUTH_TOKEN}` Authorization header template; non-Web profiles use the direct `mcp-searxng` row. When hardening is off, `dsh-sbx` supplies a non-secret placeholder token because the unhardened server ignores Authorization.
- **Pull-through OCI registry mirror (`--profile registry`):** Runs official `registry:3` in strict read-only pull-through cache mode (`REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io`, pushes disabled). Launch with `dsh-sbx --containers --registry-mirror` (or `--airgapped --containers --registry-mirror` for cached base images).

`dsh-sbx` exposes SearXNG automatically — `SEARXNG_URL=http://host.microsandbox.internal:8889` plus `--net-rule allow@host:tcp:8889` — and prints a note if nothing is listening. Disable per session with `--no-searxng` (or `--airgapped`), and re-enable after `--airgapped` with `--searxng`.

Inside the sandbox the agent queries it directly:

```bash
curl -s "$SEARXNG_URL/search?q=alpine+musl&format=json" | jq -r '.results[].url'
```

> DSH 0.2.2's own `web_search` tool is backed by a DeepSeek-style search API (`dsh-web-search-deepseek` / `dsh-web-deepseek-api`), not by SearXNG — there is no SearXNG provider upstream. `SEARXNG_URL` is the supported way to give the agent real search results today.

## 2c. Official DSH Connector Plugins (Linear)

The image pins the official `@deepseek-ai/dsh-linear` connector in [deps/cli/package.json](../deps/cli/package.json). On boot, `dsh-entrypoint.sh` merges the package dependency and bundle entry into the writable web profile manifest (`<DSH_HOME>/profiles/web/package.json`), so the **Linear** plugin is enabled for the web profile and appears on the Plugins page. The bundle itself inserts the `linear` row and requires `dsh-web-app`'s MCP manager, so it is deliberately not added to the TUI/headless/ACP profiles.

- **Connect an account:** open **Plugins → Linear → Connect Linear** in the Web UI. The plugin registers Linear's hosted MCP endpoint (`https://mcp.linear.app/mcp`) with the shared MCP manager and stores the OAuth grant under the fixed credential key `mcp-client/linear`.
- **Egress:** the default [egress-allowlist.txt.example](../egress-allowlist.txt.example) (or local `egress-allowlist.txt` override) permits `linear.app` and `*.linear.app` (MCP endpoint plus OAuth discovery/registration/token hosts). The browser authorization page opens on the host; `--airgapped`, `--docs-only`, or a custom allowlist needs these entries added explicitly.
- **OAuth callback:** DSH derives the callback URL from the Web host's bind origin. The entrypoint binds DSH to loopback and proxies that listener on the guest `eth0` IPv4 where the host `-p 127.0.0.1:<port>:<port>` forward lands, so the callback is `http://127.0.0.1:<port>/mcp/oauth/callback/<hash>` — a loopback HTTP redirect that OAuth providers accept — and travels through the same forwarded port as the Web UI.
- **Rebuild required:** changing the pinned connector version or its config requires `./scripts/build.sh` so the package and entrypoint change are baked into the image.

## 2d. Additional Official Web Bundles

`dsh-entrypoint.sh` also enables these optional bundles shipped with DSH in the web profile:

- **`@deepseek-ai/dsh-client-ui-connectors`** — adds the **Connectors** tab to the Plugins page (official connector list, plus adding, editing, testing, and importing custom MCP servers).
- **`@deepseek-ai/dsh-experimental-forge-bundle`** — enables the change-request panel and Git worktree tooling (`worktree`, `tool-worktree`, `forge`, `forge-github`, `forge-gitlab`, `forge-session`, `forge-panel`).
- **`@deepseek-ai/dsh-experimental-session-search`** — adds tools to search and read earlier sessions from the current workspace.
- **`@deepseek-ai/dsh-timeline`** — task trees, a live progress bar, and timed reports for long-running sessions.
- **`@deepseek-ai/dsh-session-auto-resume`** — resumes sessions interrupted by a Host restart (asks first when the previous Host stopped soon after starting).
- **`@deepseek-ai/dsh-experimental-terminal-bundle`** — long-lived commands in terminals visible in the sidebar.
- **`@deepseek-ai/dsh-experimental-inspector-profile`** — Developer tools: raw session logs, Chat-node inspection, NodeJS/Slot inspector, and Statistics view. It also starts a local NodeJS inspector and unredacted Host fetch capture; disable it when not debugging.
- **`@deepseek-ai/dsh-office-frame-forwarding-bundle`** — Experimental native read-only Office preview. It renders only when the Host runs inside Desktop; in Web the existing PDF/spreadsheet preview remains.

These packages are already in the DSH dependency tree, so no separate `deps/cli` pin is needed; the entrypoint merely appends them to `dsh.profile.bundles` in the writable web profile manifest. The forge panel's GitHub state runs the guest `gh` CLI with its own credential store (it deliberately scrubs `GH_TOKEN`/`GITHUB_TOKEN`); sign in inside the guest with `gh auth login --hostname github.com` to authenticate Forge. `dsh-sbx --github-ro` proxies credentials for the `gh` and `git` tools, but does not authenticate the Forge panel.

## 2e. Non-SearXNG MCP Servers (`mcp.patch.yml`)

`dsh-sbx` mounts the local `mcp.patch.yml` (or the tracked `mcp.patch.yml.example` fallback) read-only at `/etc/dsh/mcp.patch.yml`; the entrypoint applies it after the hardened/profile/model overlays for every profile. Keep the SearXNG rows in `hardened-base.patch.yml` and add all other MCP servers here. SearXNG's web profile row uses `@deepseek-ai/dsh-mcp-manager/server` (static config, default `:8890` URL) so it appears under **Plugins → Connectors** like other custom MCP servers; non-web profiles keep a direct `@deepseek-ai/dsh-mcp-client` row.

- Use `@deepseek-ai/dsh-mcp-client` for static rows (for example the GitHub read-only MCP).
- Use `@deepseek-ai/dsh-mcp-manager/server` for OAuth servers managed from the **Connectors** tab; keep the row's `config` free of `!!js` expressions so the tab can read and edit it.
- Guard manager-backed rows so non-Web profiles skip them: `disabled: !!js "ctx.get('profileContext')?.name !== 'web'"` (the `ctx.get('mcpManager') === undefined` form fails to load).
- Per-run override: `--mcp-file <path>` or `DSH_MCP_FILE`.

Example Grafana Cloud MCP row for the local overlay:

```yaml
- insert:
    - id: mcp-server-grafana
      name: '@deepseek-ai/dsh-mcp-manager/server'
      disabled: !!js "ctx.get('profileContext')?.name !== 'web'"
      config:
        serverName: grafana
        transport: streamable-http
        url: https://mcp.grafana.com/mcp/cubbit.grafana.net
        oauth:
          credentialKey: mcp-client/grafana
        toolLoading: on-demand
```

Grafana Cloud exposes a per-stack Streamable HTTP endpoint at `https://mcp.grafana.com/mcp/<stack>.grafana.net` with OAuth 2.1 (scopes `grafana:read`, `grafana:query`, and `grafana:write`; set `oauth.scope` to request a subset). Authorize from **Plugins → Connectors → grafana → Connect** (browser consent runs on the host). `mcp.grafana.com` is in the default egress allowlist; the local override also permits `cubbit.grafana.net`.

---

## 3. Egress Allowlist Tiers

`scripts/dsh-sbx` enforces deny-by-default egress on the host (`smoltcp` + `--tls-intercept`, `strict: true`). Choose the tier matching your repository's sensitivity:

| Mode | Command | Allowed Outbound Traffic |
|---|---|---|
| **Default allowlist** | `dsh-sbx` | Local LLM `:8000` and HTTPS `:443` domains in local `egress-allowlist.txt` or [egress-allowlist.txt.example](../egress-allowlist.txt.example) |
| **Docs-only tier** | `dsh-sbx --docs-only --no-searxng` | Local LLM `:8000` and read-only technical docs in local `egress-docs.txt` or [egress-docs.txt.example](../egress-docs.txt.example) (zero UGC/git/package upload hosts) |
| **Custom allowlist** | `dsh-sbx --no-allowlist --allow-file ./allow.txt` | Local LLM `:8000` and only endpoints in `./allow.txt` |
| **Strict air-gap** | `dsh-sbx --airgapped` (or `--no-allowlist`) | Local LLM `:8000` only (zero internet) |

### Custom Rules & Modifiers

```bash
# Add one-off domains, URLs, or custom host/LAN ports (automatically normalized & deduplicated):
dsh-sbx --allow example.com --allow '*.mycorp.internal' --allow host:tcp:9000

# Replace default allowlist with a project-specific allowlist file:
dsh-sbx --no-allowlist --allow-file ./project-allowlist.txt

# Escape hatch for certificate-pinned endpoints (switches to DNS/IP filtering; cannot be combined with --secret):
dsh-sbx --no-tls-intercept --allow pinned.example.com

# Inspect the resolved `msb` invocation without booting a VM:
dsh-sbx --dry-run --airgapped
```

---

## 4. Locale, Resources, State & Web UI

- **English UI defaults:** `DSH_TUI_LANG=en` and `LANG=en_US.UTF-8` are pinned in `Dockerfile` and `Sandboxfile`.
- **Resources & guest disk size:** Override defaults (`2 vCPU / 2G RAM / 20G disk`, or `4 vCPU / 4G RAM / 20G disk` with `--containers`) per session via `--cpus <N>`, `--memory <SIZE>`, and `--disk <SIZE>` (or `DSH_ROOT_DISK` / `DSH_FLAT_DISK_SIZE`); `--disk` also sizes the `--containers` Docker data disk mounted at `/var/lib/docker`.
- **State isolation:** By default, 6 shared named volumes persist DSH/TUI/Podman state across projects. Isolate state per project with `--state <name>` (mounts dedicated `dsh-state-<name>` volume) or discard everything on exit with `--ephemeral-state`.
- **Git author metadata:** Strictly opt-in via `--git-identity`, `--git-name <name>`, and `--git-email <email>` (forwards `GIT_AUTHOR_*` / `GIT_COMMITTER_*` without exposing any keys or `~/.gitconfig`).
- **Resuming sessions:** `dsh-sbx --resume <session-id>` (or `DSH_TUI_RESUME_SESSION=<id> dsh-sbx`).
- **Hardened Web UI:** `dsh-sbx web` (or `dsh-sbx --web-port 3081 web`) binds DSH to loopback behind a guest ingress proxy on the `eth0` IPv4, and publishes **only** `127.0.0.1:<port>` on the host with `--public-url` and `--trusted-host` fencing. This keeps OAuth redirect URIs loopback so providers accept them.

---

## 5. Image-Baked Skills (`skills/`)

Skills in [skills/](../skills/README.md) are baked read-only into `/opt/dsh-skills` during the image build. DSH discovers them through its user-dsh root `<DSH_HOME>/skills` (a symlink to `/opt/dsh-skills`, created in the image and re-created by `dsh-entrypoint.sh` for `--ephemeral-state`), so no `skill-filesystem` `customSkillDirs` config is needed and the web profile's per-preset `skill-filesystem` rows pick them up too:

```bash
# Add an upstream skill repo as a commit-SHA-pinned git submodule (tracked by Renovate `git-submodules`):
./scripts/skills.sh add https://github.com/<owner>/<repo>.git [optional-name]
./scripts/skills.sh list
./scripts/skills.sh remove <name>

# Or drop a local skill folder (`skills/<name>/SKILL.md`) or flat file (`skills/<name>.md`), then rebuild:
./scripts/build.sh
```

- **Auto-detected layouts:** Flat `skills/<name>.md`, root `skills/<name>/SKILL.md`, and nested multi-harness repos (`skills/<repo>/skills/<name>/SKILL.md` or `.agents/skills/<name>/SKILL.md`).
- **Naming:** directory bundles are staged under their frontmatter `name`, which DSH requires to be kebab-case alongside a `description` (invalid skills are skipped silently; `./scripts/skills.sh check` catches this).
- **Build hygiene:** VCS metadata, tests, evals, and JS lockfiles inside skill repos are stripped during Stage 1 so Trivy never flags a skill's dev tooling, and `/opt/dsh-skills` is owned by `root:root` (`a+rX,a-w`).
- **Precedence:** Project-level skills in `<workspace>/.dsh/skills` or `<workspace>/.agents/skills` still override the user-dsh root.
