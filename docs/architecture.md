# Architecture & Security Model

`dsh-sandbox` isolates **DeepSeek Harness (DSH)** (`@deepseek-ai/dsh` and `@deepseek-harness-tui/dsh-tui`) inside an ephemeral **KVM microVM** managed by **microsandbox (`msb`)**. Security boundaries are enforced **outside** the agent harness rather than by disabling internal Cordis plugins, preserving full DSH functionality while bounding blast radius.

---

## 1. System Architecture

```mermaid
flowchart LR
  subgraph Host["Linux (KVM) or Apple-Silicon macOS Host (unprivileged user)"]
    LLM["Local OpenAI-Compatible LLM\n127.0.0.1:8000"]
    Smoltcp["microsandbox Host Netstack\nsmoltcp + TLS SNI/Host Inspect\n+ --secret Substitution"]
    FS["Host Project Dir (./)\n+ models.patch.yml (:ro)"]
  end

  subgraph VM["Ephemeral KVM MicroVM (libkrun, UID 1000:1000, security: restricted)"]
    Entry["/usr/local/bin/dsh-sandbox\n(dsh-entrypoint.sh)"]
    DSH["DSH Runtime (Node 24 Alpine)\n/opt/dsh-cli (:ro)\n/opt/dsh-profiles-seed (:ro)"]
    Workspace["/workspace (virtiofs rw)"]
    State["Persistent Named Volumes\nor /tmp (--ephemeral-state)"]
    Entry --> DSH
    DSH --> Workspace
    DSH --> State
  end

  Net["Authorized HTTPS :443\n(local allowlist / .example)"]

  DSH -- "virtio-net" --> Smoltcp
  Smoltcp -- "host:tcp:8000" --> LLM
  Smoltcp -. "HTTPS :443 (SNI/Host verified)" .-> Net
  FS -- "virtiofs (RESOLVE_BENEATH)" --> Workspace
```

### Core Components

| Layer | Mechanism | Purpose |
|---|---|---|
| **Compute isolation** | Hardware KVM microVM (`libkrun` + separate guest kernel) | Isolates untrusted model-generated commands and Node.js code from the host kernel, processes, and `$HOME`. |
| **Filesystem scope** | `virtiofs` (`openat2(RESOLVE_BENEATH)`, `host-perms=mirror`) | Exposes only the caller's working directory at `/workspace` plus read-only `/etc/dsh/models.patch.yml`. Refuses dangerous mounts (`/`, `$HOME`, `/etc`, `/usr`, `/var`). |
| **Network policy** | Host userspace `smoltcp` (`policy: none`, `strict: true`) | Denies all unlisted domains, raw IPs, LAN/RFC1918, cloud metadata, host ports (`:22`, etc.), and DNS queries outside the explicit allowlist. |
| **Secret proxying** | `msb --secret ENV@HOST` + `--secret-violation-action block-and-terminate` | Guest only receives `$MSB_<ENV>` placeholder; host substitutes the real secret strictly on matching HTTPS hosts and kills the VM on exfiltration attempts. |
| **Runtime immutability** | Read-only `/opt/dsh-cli`, `/opt/dsh-profiles-seed`, `/etc/dsh/*.patch.yml` (`root:root 0444`), zero Node package managers | Prevents UID `1000` from tampering with installed harness code or installing arbitrary npm packages at runtime. |

---

## 2. Threat Model

**Adversary:** Prompt-injected instructions, malicious repository contents, or buggy tool calls executing inside the sandboxed DSH session as guest UID `1000`.

### Mitigated Risks
- **Host filesystem exfiltration / destruction:** Host `$HOME` (`~/.ssh`, `~/.kube`, `~/.gnupg`) is unreachable inside the microVM. `scripts/dsh-sbx` blocks accidental launches from `/` or `$HOME`, and opt-in SSH/GPG access (`--ssh-agent`, `--ssh-sign`, `--gpg-key`) bridges host agent sockets over `msb --vsock` (`S.gpg-agent.extra` for GPG) so private keys never enter the VM.
- **Host loopback / LAN pivoting:** Only explicitly allowed host loopback ports (`:8000`, or an opt-in minified K8s API port) are reachable via `host.microsandbox.internal`. Host `sshd` (`:22`) and all other ports are refused by `smoltcp`.
- **Unrestricted internet & telemetry exfiltration:** `session-telemetry-otel` is disabled in `hardened-base.patch.yml` and all non-allowlisted domains, raw IPs, and DNS lookups are blocked at the host firewall.
- **API key theft:** Remote API keys passed via `--secret` never exist in guest memory or environment variables; attempting to transmit the placeholder to another allowed domain terminates the VM.
- **Guest privilege escalation:** Default mode runs `security: restricted` (`no_new_privileges`, UID `1000:1000`), and the image contains **no `doas` or `sudo`**. Opting into `--containers` switches to `security: default` (required for Docker-in-Docker), performs one-time boot setup (`mount --make-rshared /`, `chmod 0666 /dev/fuse /dev/net/tun`), starts `dockerd` as guest root, and permanently drops the agent to UID `1000:1000` via `su-exec`; the agent can control the in-VM Docker daemon but remains bounded by the KVM microVM.

### Residual Risks & Operational Controls
- **Workspace persistence vectors:** Because `/workspace` (including `.git/`) is mounted read-write by default, a compromised session can modify `.git/hooks`, `.git/config`, `Makefile`, `package.json`, `.github/workflows/`, `.cargo/config.toml`, `.npmrc`, or `.envrc` that later execute on the host. Use `--ro`, `--copy-workspace`, or `--worktree` for stronger workspace isolation, and pass `--review` (or run `./scripts/review-diff.sh`) before executing host commands after an `rw` session.
- **Write-capable domains in the default egress allowlist (`egress-allowlist.txt` local override or `.example` template):** The default developer allowlist permits HTTPS `:443` to code-hosting/UGC platforms (`api.github.com`, `raw.githubusercontent.com`, `gitlab.com`, `huggingface.co`) and package registries. A prompt injection containing an attacker-supplied PAT can `POST` workspace contents to those platforms or download scripts via `curl`. Use `dsh-sbx --docs-only --no-searxng` (`egress-docs.txt` or its `.example` template), `dsh-sbx --airgapped`, or `--no-allowlist --allow-file <file>` for sensitive or untrusted repositories.
- **Host-side `mcp-searxng` URL reader (`web_url_read`):** When `--searxng` is enabled (default), `mcp-searxng` fetches pages from the host Docker network outside `smoltcp`/the egress allowlist (it enforces a DNS-resolving SSRF blocklist against loopback/RFC1918/metadata IPs, and `MCP_SEARXNG_HARDEN=true` adds Bearer auth + DNS-rebinding protection). Even though it only performs `GET` requests, a prompt-injected agent could encode small secrets into a URL query string (`https://attacker.tld/?d=...`). Pass `dsh-sbx --no-searxng` or `--airgapped` for sensitive or untrusted repositories.
- **Shared mutable state across sessions:** By default, 6 persistent named volumes (`dsh-sessions`, `dsh-storages`, `dsh-attachments`, `dsh-cache`, `dsh-tui-state`, `dsh-containers`) are shared across workspaces — `dsh-containers` keeps rootless-Podman image layers across sessions when running with `--containers`. Use `dsh-sbx --state <name>` for dedicated per-project state or `dsh-sbx --ephemeral-state` (isolating `HOME` and `DSH_HOME` under guest `/tmp`) when reviewing untrusted repos or running concurrent sessions.
- **Guest inner sandbox (`Landlock`):** Microsandbox's guest kernel (`libkrunfw`) omits Landlock, so `Sandboxfile` sets `DSH_PERMISSION_MODE=danger-full-access` inside the VM and relies on the outer KVM microVM + `virtiofs` + `smoltcp` boundary.

---

## 3. Multi-Stage Image & Runtime Entrypoint

[Dockerfile](../Dockerfile) uses a **2-stage multi-stage build** pinned to the exact `@sha256:` digest of `node:24-alpine` — an OCI **image index** covering `linux/amd64` and `linux/arm64`, so the same Dockerfile produces both platforms:

1. **Stage 1 (`builder`):** Activates SHA-512 hash-pinned `pnpm` via Corepack (`packageManager` in `deps/cli/package.json`) with BuildKit cache mounts (`dsh-corepack-cache`, `dsh-pnpm-store`), installs `/opt/dsh-cli` (`@deepseek-ai/dsh`) and `/opt/dsh-profiles-seed/dsh-tui` (`@deepseek-harness-tui/dsh-tui`) strictly via `pnpm install --frozen-lockfile --ignore-scripts`, symlinks `/opt/dsh-profiles-seed/node_modules -> /opt/dsh-cli/node_modules`, and removes write bits (`a+rX,a-w`).
2. **Stage 2 (`runtime`):** Applies `apk upgrade --no-cache`, installs CLI tools (`ripgrep`, `fd`, `bat`, `jq`, `fzf`, `tree`, `git`, `github-cli`, `gpg`, `openssh-client-default`, `socat`, `make`, `bash`, `curl`, `diffutils`, `patch`, `less`) plus the Docker engine/CLI (`docker-engine`, `docker-cli`, `docker-cli-buildx`, `docker-cli-compose`) and rootless Podman (`podman`, `podman-compose`, `fuse-overlayfs`, `passt`), `kubectl`, `grype`, `python3` and `uv` (zero `doas`/`sudo`/`kind`/`gpg-agent`), strips **all** Node package managers (`npm`, `npx`, `pnpm`, `pnpx`, `corepack`, `yarn`), copies `/opt/dsh-cli` and `/opt/dsh-profiles-seed` once from Stage 1 (zero pnpm store or Corepack cache in runtime layers), installs `/etc/dsh/hardened-*.patch.yml` (`root:root 0444`), and validates all 4 DSH profiles (`tui`, `web`, `headless`, `acp`) through the actual runtime entrypoint at build time.

### Multi-Arch Publishing
`.github/workflows/build-and-scan.yml` runs one job per architecture on **native** runners (`ubuntu-latest` = amd64, `ubuntu-24.04-arm` = arm64, no QEMU): each builds, Trivy-scans, Copacetic-patches, runs `./scripts/test.sh --ci`, and pushes `ghcr.io/mrusso99/dsh-sandbox:<ver>-<arch>`. A final `publish-multiarch` job merges the two with `docker buildx imagetools create` into the single `:<ver>`, `:sha-<commit>`, and `:latest` manifest lists, so `msb` resolves `linux/arm64` on Apple-silicon macOS and `linux/amd64` on x86_64 Linux+KVM hosts. Locally, `./scripts/build.sh` builds for the native platform; `--platform linux/amd64,linux/arm64 --push` builds a manifest list (which cannot be `msb load`ed).

**arm64/musl native-dependency workarounds (builder stage):** two upstream prebuilds are glibc-only for `linux-arm64` and break the image on Alpine/musl — `koffi` (whose loader tries its glibc build first, aborting the process with `std::system_error` before reaching the working `musl_arm64` build, which kills every `bash` tool call) and `node-pty` (`prebuilds/linux-arm64/pty.node` links `ld-linux-aarch64.so.1`). The Dockerfile deletes koffi's glibc variant directories and rebuilds `node-pty` from its vendored sources with the base image's bundled node-gyp. The `linux/arm64` CI leg runs the same bash-tool E2E, so a regression fails the build instead of shipping an image that boots but cannot execute tools.

### Why Shared ESM `node_modules` Matters
Both `/opt/dsh-profiles-seed/node_modules` (`Dockerfile`) and `$DSH_HOME/profiles/node_modules` (`dsh-entrypoint.sh`) symlink to `/opt/dsh-cli/node_modules` so profile plugins (`dsh-tui`) resolve `@deepseek-ai/cordis` and `@deepseek-ai/schemastery` from the single CLI module instance without `ERR_MODULE_NOT_FOUND` or duplicate-singleton failures.

### Why External Boundaries Replace Disabling Internal Cordis Plugins
Only `session-telemetry-otel` is disabled in `hardened-base.patch.yml`. Internal rows such as `plugin-manager`, `tool-web`, and `dsh-tui-*` are left enabled because other DSH bundles `inject` them via Cordis (disabling `plugin-manager` breaks `dsh-tui` agent creation). Runtime package installation is blocked structurally by read-only seeds and stripped `npm`/`pnpm`.

---

## 4. Supply-Chain Security & CI/CD

| Artifact | Pinning Mechanism | Automated Updates |
|---|---|---|
| Base OCI image (`Dockerfile`) | Exact `@sha256:` digest on both stages | Renovate (`docker-digests` weekly PR) |
| GitHub Actions (`.github/workflows/*.yml`) | 40-char commit SHAs + `# vX.Y.Z` comments | Renovate (`github-actions` weekly PR) |
| `pnpm` binary (`deps/*/package.json`) | Corepack SHA-512 `packageManager` | Renovate |
| DSH, TUI & transitive deps (`deps/*/pnpm-lock.yaml`) | SHA-512 integrity hashes + `--frozen-lockfile --ignore-scripts` (`overrides:` in `pnpm-workspace.yaml`) | Renovate (`deepseek-harness-and-plugins` grouped PR across `versions.env`, `Sandboxfile`, and `deps/`; never auto-merged) |
| Alpine OS CVEs | `apk upgrade --no-cache` + Trivy OS scan + `project-copacetic/copa-action` (OpenVEX) | `.github/workflows/build-and-scan.yml` (weekly + every PR/push) |

- **CI workflows:**
  - [pr-tests.yml](../.github/workflows/pr-tests.yml): Runs on **every PR** (zero path filters, `contents: read` — safe for forks & GitHub Branch Protection) with two stages: fast `static-and-lint` (`./scripts/test.sh --static`, ShellCheck, relative Markdown link validation) followed by `container-regression` (GHA-cached multi-stage build from tracked `.example` templates + `./scripts/test.sh --ci`).
  - [build-and-scan.yml](../.github/workflows/build-and-scan.yml): Builds the multi-stage Alpine image natively on `amd64` + `arm64` (Buildx GHA cache), scans OS CVEs with Trivy, patches fixable OS CVEs with Copacetic, executes `./scripts/test.sh --ci`, enforces a `HIGH,CRITICAL` fixable Trivy gate with SARIF upload to GitHub Security, publishes a merged multi-arch manifest list to GHCR on `main`, and attaches a signed SLSA build provenance attestation via `actions/attest-build-provenance`. Every Renovate PR triggers both workflows automatically.
