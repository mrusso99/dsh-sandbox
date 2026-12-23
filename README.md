# dsh-sandbox

Hardened, hash-pinned **Alpine Linux (`node:24-alpine`, musl)** KVM microVM sandbox for **DeepSeek Harness (DSH)** (`@deepseek-ai/dsh` and `@deepseek-harness-tui/dsh-tui`), powered by **microsandbox (`msb v0.8.5+`)**.

## Highlights

- **Hardware KVM boundary:** Ephemeral `libkrun` microVM (`UID 1000:1000`, `security: restricted`), exposing only your current project directory at `/workspace` (refuses `/` and `$HOME`).
- **Host-enforced egress firewall:** Deny-by-default `smoltcp` netstack (`Sandboxfile`: local OpenAI-compatible LLM on `host:tcp:8000` only), layered by `scripts/dsh-sbx` with a local gitignored `egress-allowlist.txt` (falling back to `egress-allowlist.txt.example`; HTTPS `:443` + `--tls-intercept`), read-only `--docs-only` (`egress-docs.txt` / `.example`), `--no-allowlist`, `--allow-file`, and one-flag `--airgapped` lockdown.
- **Zero-exposure API keys & read-only GitHub:** Host-side `--secret 'ENV@HOST'` credential proxying with automatic exfiltration kill-switch (`block-and-terminate`), plus `--github-ro` (`gh` CLI + `git` HTTPS over `--secret`) and `--github-mcp-ro` (official read-only GitHub MCP) — real tokens never enter the VM.
- **100% hash-pinned supply chain:** Multi-stage Alpine `Dockerfile` (`@sha256:` pinned), Corepack SHA-512 `pnpm`, SHA-512 `pnpm-lock.yaml` (`--frozen-lockfile --ignore-scripts`), read-only `/opt/dsh-profiles-seed`, zero Node package managers in runtime, automated Trivy + Copacetic CI patching, and SLSA build provenance attestations.
- **Zero-rebuild config:** Host-mounted read-only `models.patch.yml` works with any OpenAI-compatible backend (vLLM, llama.cpp, Ollama, LiteLLM, LM Studio, Radiance, or remote APIs), and `mcp.patch.yml` carries non-SearXNG MCP servers. All local `*.patch.yml` overrides and allowlists are gitignored, with tracked `.example` templates.
- **Hardened local companion services:** Prebuilt, SHA-pinned SearXNG + MCP (`services/docker-compose.yml`, optional `MCP_SEARXNG_HARDEN=true`) and pull-through OCI registry mirror (`--profile registry` + `--registry-mirror`).
- **Opt-in capabilities:** Workspace isolation (`--ro`, `--copy-workspace`, `--worktree`, `--review`), per-project or ephemeral state (`--state <name>`, `--ephemeral-state`), resource overrides (`--cpus`, `--memory`, `--disk`), opt-in Git identity + zero-private-key SSH/GPG agent forwarding over `--vsock` (`--git-identity`/`--git-name`/`--git-email`, `--ssh-agent`, `--ssh-sign`, `--gpg-key`), hardened loopback-only Web UI (`dsh-sbx web`), VM-local Docker daemon (`docker`/`compose`/`buildx` + `$DOCKER_HOST`) and rootless Podman (`--containers`), and selective read-only `kubectl` passthrough (`--k8s-kubeconfig` / `--k8s-context`).

---

## Quick Start

### Prerequisites
- Linux `x86_64`/`arm64` with `/dev/kvm` access, or Apple-silicon macOS (microsandbox's Hypervisor.framework backend) — the published image is a **multi-arch manifest list** (`linux/amd64` + `linux/arm64`), so `msb` pulls the matching platform automatically
- **Docker or Podman** (optional — only needed for local OCI image builds and `--ci` container tests)
- **microsandbox (`msb v0.8.5+`)** ([superradcompany/microsandbox](https://github.com/superradcompany/microsandbox))

### 1. Configure & Build

```bash
# Optional: customize your local models/providers (gitignored; falls back to .example if omitted)
cp models.patch.yml.example models.patch.yml

# On Apple silicon (arm64) build locally once: the published tag only resolves to linux/arm64
# after CI publishes the multi-arch manifest list, and an amd64-only pull fails with ENOEXEC.
# First run auto-pulls ghcr.io/mrusso99/dsh-sandbox:<DSH_VERSION> (`pull_policy: missing`),
# or build locally and load into microsandbox (required for custom local hardened-*.patch.yml overrides):
./scripts/build.sh                      # auto-detects engine (docker/podman) and arch
# ./scripts/build.sh --platform linux/arm64          # force one platform
# ./scripts/build.sh --platform linux/amd64,linux/arm64 --push   # multi-arch manifest list (registry only)

# Optional: add a shell alias
alias dsh-sbx="$PWD/scripts/dsh-sbx"
```

### 2. Launch DSH

```bash
cd /path/to/your/project

dsh-sbx                                    # Interactive dsh-tui (English default)
dsh-sbx --resume <session-id>              # Resume a previous TUI session
dsh-sbx --model local-fast                 # Override model for this session (or /model inside DSH)
dsh-sbx web                                # Hardened Web UI bound strictly to http://127.0.0.1:3080/
dsh-sbx headless --json "audit src/"       # One-shot headless run
```

### 3. Tighter Isolation & Remote Keys

```bash
# Strict air-gap (local LLM :8000 only — disables default egress allowlist):
dsh-sbx --airgapped

# Read-only docs tier (reference docs only; excludes GitHub/GitLab/HF/registries):
dsh-sbx --docs-only --no-searxng

# Untrusted third-party repo review (read-only mount or isolated git worktree + ephemeral state):
dsh-sbx --airgapped --ephemeral-state --ro
dsh-sbx --airgapped --ephemeral-state --worktree      # auto-audits & preserves if dirty

# Read-only GitHub access for `gh` CLI, `git` HTTPS, and/or official GitHub MCP (zero PAT inside VM):
export GH_TOKEN="github_pat_..."                      # Fine-Grained Read-Only PAT
dsh-sbx --github-ro                                   # gh CLI + git HTTPS via host --secret proxy
dsh-sbx --airgapped --github-mcp-ro                   # official GitHub read-only MCP only

# Opt-in Git identity & zero-private-key SSH/GPG signing over --vsock (works even --airgapped):
dsh-sbx --airgapped --git-identity --ssh-sign ~/.ssh/id_ed25519.pub
dsh-sbx --airgapped --git-identity --gpg-key auto

# VM-local Docker daemon + rootless Podman (+ optional host pull-through cache):
dsh-sbx --containers --registry-mirror

# Remote LLM provider without ever exposing the API key inside the VM:
export MY_API_KEY="sk-..."
dsh-sbx --provider my-gateway --model my-model --secret 'MY_API_KEY@llm.example.com'
```

### 4. Verify Everything

```bash
./scripts/test.sh --static                 # Fast offline config, syntax, gitignore & CLI unit checks
./scripts/test.sh --ci                     # Static + container hardening + 4-profile patches + mock-LLM E2E
./scripts/test.sh                          # Static + live KVM microsandbox boundary & integration suite
./scripts/test.sh --all                    # Run all three tiers
```

---

## Documentation

| Guide | Topics Covered |
|---|---|
| [docs/architecture.md](docs/architecture.md) | System architecture diagram, KVM/`smoltcp`/`--secret` trust boundaries, threat model & residual risks, multi-stage Alpine image layout, supply-chain pinning & CI/CD |
| [docs/configuration.md](docs/configuration.md) | `.example` override model, configuring local/remote LLM providers in `models.patch.yml`, `--secret` options, egress allowlist tiers, locale/sessions/Web UI |
| [docs/operations.md](docs/operations.md) | Building & OS patching (`--no-cache`), upgrading DSH & TUI, untrusted repo review workflow (`review-diff.sh`), `--containers`, read-only `kubectl` (`k8s-readonly-kubeconfig.sh`), testing & troubleshooting |

---

## Repository Layout

| Path | Role |
|---|---|
| `Dockerfile` & `.dockerignore` | Hash-pinned 2-stage Alpine build (`node:24-alpine@sha256:...`), CLI tools (`gh`, `make`, `ssh`, `gpg`, `socat`, `rg`, `fd`, `jq`, …), Docker engine/CLI (`docker-engine`, `docker-cli`, buildx, compose) + rootless `podman`/`podman-compose` & `kubectl`, zero package managers or `doas`/`sudo` in runtime |
| `versions.env` | Single source of truth for `DSH_VERSION`, `DSH_TUI_VERSION` |
| `deps/cli/` & `deps/dsh-tui/` | SHA-512 `pnpm-lock.yaml` lockfiles + Corepack SHA-512 `packageManager` + `pnpm-workspace.yaml` security overrides |
| `skills/` | Image-baked DSH skills (git submodules pinned to commit SHAs & managed by Renovate, plus local custom skills; baked read-only into `/opt/dsh-skills` and exposed at `<DSH_HOME>/skills`) |
| `hardened-{base,tui,web}.patch.yml.example` | Tracked generic Cordis overlays (local `hardened-*.patch.yml` overrides are gitignored; `Dockerfile` falls back to `.example`) |
| `models.patch.yml.example` | Tracked LLM/provider template (copy to gitignored `models.patch.yml`, mounted `:ro` with zero rebuilds) |
| `mcp.patch.yml.example` | Tracked non-SearXNG MCP server template (copy to gitignored `mcp.patch.yml`, mounted `:ro` with zero rebuilds) |
| `dsh-entrypoint.sh` | Guest entrypoint (`/usr/local/bin/dsh-sandbox`): `rshared` + `/dev/{fuse,net/tun}` setup, root `dockerd` startup (`$DOCKER_HOST=/var/run/docker.sock`) + rootless `podman.sock`, `su-exec` drop to UID `1000`, `--vsock` SSH/GPG agent bridges, `GH_GIT_BASIC` git header, registry mirror, profile seed symlinks |
| `Sandboxfile` | Air-gapped microsandbox floor (`policy: none`, `host:tcp:8000`, persistent state volumes, English locale) |
| `egress-allowlist.txt.example` & `egress-docs.txt.example` | Tracked default developer egress allowlist and stricter read-only docs allowlist; local `egress-allowlist.txt` / `egress-docs.txt` overrides are gitignored |
| `scripts/dsh-sbx` | Primary fail-closed microsandbox launcher |
| `scripts/build.sh` | Version-parity check, Docker build (`--no-cache`), and `msb load` |
| `scripts/test.sh`, `scripts/canary.sh`, `scripts/mock_llama_server.py` | Multi-tier regression suite, live KVM isolation canary, and offline OpenAI-compatible mock server |
| `scripts/k8s-readonly-kubeconfig.sh`, `scripts/review-diff.sh`, `scripts/skills.sh` | Short-lived read-only K8s ServiceAccount generator, post-session persistence-vector scanner, and skill submodule manager (`list`/`check`/`add`/`remove`/`update`) |
| `.github/workflows/{pr-tests,build-and-scan}.yml` & `renovate.json` | SHA-pinned PR regression tests (static + ShellCheck + container E2E), Trivy + Copacetic security CI, and Renovate automation |

---

## License

Licensed under the [GNU General Public License v3.0](LICENSE).
