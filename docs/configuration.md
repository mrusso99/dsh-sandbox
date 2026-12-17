# Configuration Guide

All personal overlays and model/provider definitions are **gitignored**. The repository ships generic `.example` templates so fresh clones and CI work out of the box without leaking workstation-specific endpoints or credentials.

---

## 1. Local Patch Files & `.example` Templates

| Tracked Template | Local Gitignored Override | Rebuild Required? |
|---|---|---|
| [models.patch.yml.example](../models.patch.yml.example) | `models.patch.yml` | **No** (mounted `:ro` at runtime) |
| [hardened-base.patch.yml.example](../hardened-base.patch.yml.example) | `hardened-base.patch.yml` | Yes (`./scripts/build.sh`) |
| [hardened-tui.patch.yml.example](../hardened-tui.patch.yml.example) | `hardened-tui.patch.yml` | Yes (`./scripts/build.sh`) |
| [hardened-web.patch.yml.example](../hardened-web.patch.yml.example) | `hardened-web.patch.yml` | Yes (`./scripts/build.sh`) |

- **`dsh-sbx`** automatically mounts `models.patch.yml` if present, falling back to `models.patch.yml.example` (override per run with `--models-file <path>` or `DSH_MODELS_FILE`).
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

---

## 2b. Local Search: SearXNG (optional companion service)

`services/docker-compose.yml` runs a hardened SearXNG (100% prebuilt, `@sha256:`-pinned images, `cap_drop: [ALL]`, `no-new-privileges`, bound strictly to `127.0.0.1:8889`):

```bash
cd services
cp .env.example .env
sed -i "s/replace-with-openssl-rand-hex-32/$(openssl rand -hex 32)/" .env   # required SEARXNG_SECRET
podman compose --profile searxng up -d        # or: docker compose …
```

`dsh-sbx` exposes it to the sandbox automatically — `SEARXNG_URL=http://host.microsandbox.internal:8889` plus `--net-rule allow@host:tcp:8889` — and prints a note if nothing is listening. Disable per session with `--no-searxng` (or `--airgapped`), and re-enable after `--airgapped` with `--searxng`.

Inside the sandbox the agent queries it directly:

```bash
curl -s "$SEARXNG_URL/search?q=alpine+musl&format=json" | jq -r '.results[].url'
```

> DSH 0.2.2's own `web_search` tool is backed by a DeepSeek-style search API (`dsh-web-search-deepseek` / `dsh-web-deepseek-api`), not by SearXNG — there is no SearXNG provider upstream. `SEARXNG_URL` is the supported way to give the agent real search results today.

---

## 3. Egress Allowlist Tiers

`scripts/dsh-sbx` enforces deny-by-default egress on the host (`smoltcp` + `--tls-intercept`, `strict: true`). Choose the tier matching your repository's sensitivity:

| Mode | Command | Allowed Outbound Traffic |
|---|---|---|
| **Default allowlist** | `dsh-sbx` | Local LLM `:8000` and HTTPS `:443` domains in [egress-allowlist.txt](../egress-allowlist.txt) |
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

## 4. Locale, Sessions & Web UI

- **English UI defaults:** `DSH_TUI_LANG=en` and `LANG=en_US.UTF-8` are pinned in `Dockerfile` and `Sandboxfile`.
- **Guest disk size:** `dsh-sbx` requests a 20G ephemeral root disk by default (msb's own default is small, and `apk add`/`podman pull` inside the guest fill it fast). Override per session with `DSH_ROOT_DISK=40G dsh-sbx …`; `--containers` uses `DSH_FLAT_DISK_SIZE` (defaults to the same value) as a flat ext4 disk. Persistent state does **not** live on that disk — it lives in the named volumes (`dsh-sessions`, `dsh-storages`, `dsh-attachments`, `dsh-cache`, `dsh-tui-state`, `dsh-containers`), which survive across sessions.
- **Resuming sessions:** `dsh-sbx --resume <session-id>` (or `DSH_TUI_RESUME_SESSION=<id> dsh-sbx`).
- **Hardened Web UI:** `dsh-sbx web` (or `dsh-sbx --web-port 3081 web`) binds DSH to the guest's `eth0` IPv4 and publishes **only** `127.0.0.1:<port>` on the host with `--public-url` and `--trusted-host` fencing.

---

## 5. Image-Baked Skills (`skills/`)

Skills in [skills/](../skills/README.md) are baked read-only into `/opt/dsh-skills` during the image build and loaded across all DSH profiles (including `--ephemeral-state`) via `skill-filesystem`'s `customSkillDirs` in [hardened-base.patch.yml.example](../hardened-base.patch.yml.example):

```bash
# Add an upstream skill repo as a commit-SHA-pinned git submodule (tracked by Renovate `git-submodules`):
./scripts/skills.sh add https://github.com/<owner>/<repo>.git [optional-name]
./scripts/skills.sh list
./scripts/skills.sh remove <name>

# Or drop a local skill folder (`skills/<name>/SKILL.md`) or flat file (`skills/<name>.md`), then rebuild:
./scripts/build.sh
```

- **Auto-detected layouts:** Flat `skills/<name>.md`, root `skills/<name>/SKILL.md`, and nested multi-harness repos (`skills/<repo>/skills/<name>/SKILL.md` or `.agents/skills/<name>/SKILL.md`).
- **Build hygiene:** VCS metadata, tests, evals, and JS lockfiles inside skill repos are stripped during Stage 1 so Trivy never flags a skill's dev tooling, and `/opt/dsh-skills` is owned by `root:root` (`a+rX,a-w`).
- **Precedence:** Project-level skills in `<workspace>/.dsh/skills` or `<workspace>/.agents/skills` still override `/opt/dsh-skills`.
