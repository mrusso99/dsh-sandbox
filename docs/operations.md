# Operations, Workflows & Troubleshooting

Day-to-day operational procedures for building, upgrading, auditing untrusted repositories, running nested containers/Kubernetes, and verifying sandbox invariants.

---

## 1. Building, Patching & Upgrading

Building the image is the **only** step that contacts npm or Alpine package registries.

```bash
# Standard cached build + load into microsandbox (`--materialize all` on msb 0.8.5+):
./scripts/build.sh

# Force fresh Alpine OS security patches (`apk upgrade --no-cache`):
./scripts/build.sh --no-cache
```

`scripts/build.sh` verifies cross-file version parity (`versions.env`, `Sandboxfile`, `deps/*/package.json`) before building, builds the 2-stage Alpine image, loads it into `msb`, and validates `Sandboxfile` via `msb check sandboxfile` when supported.

### Upgrading DSH or `dsh-tui`
1. Review the grouped Renovate PR (`deepseek-harness-and-plugins`, which updates `versions.env`, `Sandboxfile`, `deps/*/package.json`, `deps/*/pnpm-lock.yaml`, and `deps/*/pnpm-workspace.yaml` together and runs [build-and-scan.yml](../.github/workflows/build-and-scan.yml) automatically) — or update those files locally and refresh lockfiles in place with `pnpm install --lockfile-only --ignore-scripts`.
2. Review the upstream diff (`SAFETY.md`, `cordis.patch.yml`) and Trivy findings.
3. Rebuild and verify locally:
   ```bash
   ./scripts/build.sh --no-cache
   ./scripts/test.sh --all
   ```

### Installing Additional Guest Tools
Because `dsh-sbx` runs unprivileged (`1000:1000`, `security: restricted`), the agent cannot run `apk add`.
- **Reproducible (recommended):** Add the Alpine package to [Dockerfile](../Dockerfile) and run `./scripts/build.sh`.
- **Throwaway operator root shell (changes discarded on exit):**
  ```bash
  msb run --conf Sandboxfile --user 0:0 --security default --net public -- /bin/bash
  ```

---

## 2. Untrusted Repository Review Workflow

When auditing an untrusted third-party repository:

1. **Choose the strictest workspace & network isolation mode:**
   ```bash
   cd /path/to/untrusted-repo

   # Read-only inspection (VM cannot modify a single byte on the host):
   dsh-sbx --airgapped --ephemeral-state --ro

   # Ephemeral snapshot copy (agent can edit/build/test; host stays 100% untouched):
   dsh-sbx --airgapped --ephemeral-state --copy-workspace

   # Isolated detached git worktree (auto-audits with review-diff.sh & preserves only if dirty):
   dsh-sbx --airgapped --ephemeral-state --worktree

   # Or live rw mount with automatic post-session review:
   dsh-sbx --airgapped --ephemeral-state --review
   ```
2. **Audit persistence vectors before running any host command** (`git`, `make`, `npm`, `cargo`, `pytest`, IDE tasks):
   ```bash
   /path/to/dsh-sandbox/scripts/review-diff.sh
   ```
   `review-diff.sh` inspects all tracked, untracked (expanded via `-uall`), and gitignored files against high-risk execution targets (`Makefile`, `GNUmakefile`, `package.json`, `.npmrc`, `.cargo/`, `.github/workflows/`, `.envrc`, `.vscode/`, `Dockerfile`, etc.), prints `git config --local --list`, checks `.git/info/attributes`, and detects non-sample files **and symlinks** inside the real hooks directory (`git rev-parse --git-path hooks`).

---

## 3. Containers & Kubernetes Inside the MicroVM

### VM-Local Rootless Podman & Docker Compatibility (`--containers`)
Runs rootless Podman (`crun` + `pasta` + `fuse-overlayfs`) with `podman-docker` (`/usr/bin/docker` shim, silenced via `/etc/containers/nodocker`), `podman-compose`, and an auto-started Docker-compatible API socket (`$DOCKER_HOST` at `/tmp/run-1000/podman/podman.sock`) on an ephemeral `20G` disk (`4 vCPU`, `4G RAM`; override via `--cpus`/`--memory`/`--disk`). `dsh-entrypoint.sh` sets `mount --make-rshared /` and `chmod 0666 /dev/fuse /dev/net/tun` at boot, then permanently drops to UID `1000:1000` (zero `doas`/`sudo` in the image):

```bash
dsh-sbx --containers

# With optional host pull-through OCI registry mirror (`services/docker-compose.yml --profile registry`):
dsh-sbx --containers --registry-mirror

# Air-gapped container runs against pre-cached images in the host pull-through mirror:
dsh-sbx --airgapped --containers --registry-mirror
```

### Selective Real-Cluster `kubectl` Passthrough (Opt-In)
**Never** mount host `~/.kube/config` wholesale.

1. **Recommended — generate a short-lived, namespace-scoped, read-only ServiceAccount kubeconfig** (explicitly excludes `secrets` and all write/`exec` verbs):
   ```bash
   ./scripts/k8s-readonly-kubeconfig.sh staging ~/.kube/dsh-staging-ro.yaml 4h
   dsh-sbx --k8s-kubeconfig ~/.kube/dsh-staging-ro.yaml
   ```
2. **Or extract a single minified context from `~/.kube/config`:**
   ```bash
   dsh-sbx --k8s-context my-dev-cluster --k8s-namespace sandbox-ns
   ```
   `dsh-sbx` minifies and flattens strictly one cluster/context/user into a `0600` temp file in `$XDG_RUNTIME_DIR` (wiped on `EXIT`/`INT`/`TERM`/`HUP`), rewrites local API server URLs to `host.microsandbox.internal` while preserving TLS verification (`tls-server-name`), opens only that single API server port, and mounts `/home/node/.kube/config` read-only.

---

## 4. Testing & Verification

| Command | Scope | Requires |
|---|---|---|
| `./scripts/test.sh --static` | Offline YAML (incl. `!!js`), JSON, shell/JS/Python syntax, `.gitignore` hygiene, cross-file version parity, hash-pinning, Actions injection hygiene, `dsh-sbx` CLI unit tests, `review-diff.sh` & `mock_llama_server.py` unit tests | Python 3, Git |
| `./scripts/test.sh --ci [IMAGE]` | Tier 1 (`--static`) + container hardening, UID-0 drop (zero `doas`/`sudo`), 4-profile patch layering, `models.patch.yml` -> `tui` propagation, real ESM activation, offline mock-LLM streaming + bash tool execution (`--network=none`) | Docker (runs in GitHub Actions without KVM) |
| `./scripts/test.sh` (or `--msb`) | Tier 1 (`--static`) + live KVM boundary canary, default allowlist, `--airgapped` + `--ephemeral-state`, `--secret` placeholder & exfil kill-switch, English PTY `tui`, `web` port-forward, and live `:8000` inference turn (if running) | Linux KVM + `msb` |
| `./scripts/test.sh --all [IMAGE]` | All three tiers (`--static` + `--ci` + `--msb`) | Docker + Linux KVM + `msb` |
| `./scripts/canary.sh` | Standalone live KVM isolation canary | Linux KVM + `msb` |

### Offline Mock LLM Server (Testing Without a GPU)
When your local inference backend is stopped, run [scripts/mock_llama_server.py](../scripts/mock_llama_server.py) on `127.0.0.1:8000` to test DSH wire behavior, streaming, and bash tool-call flows end to end:

```bash
./scripts/mock_llama_server.py --port 8000 --model local-coder
```

---

## 5. Troubleshooting

- **`msb` refuses to start with ancestor permission error (`MSB_HOME`):** Ensure `$HOME` and `~/.microsandbox` are not group- or world-writable (`chmod 0700 ~/.microsandbox`).
- **TUI renders in Chinese instead of English:** Verify `DSH_TUI_LANG=en` and `LANG=en_US.UTF-8` are intact in `Dockerfile` and `Sandboxfile` (Alpine sets no locale by default).
- **Allowlisted HTTPS site fails TLS handshake (certificate pinning):** Pass `dsh-sbx --no-tls-intercept --allow <host>` (note: incompatible with `--secret`, and switches hostname filtering to DNS/IP matching).
- **`dsh-sbx` refuses to launch from `~` or `/`:** Intentional safety guard preventing accidental read-write mount of `$HOME` or system directories. `cd` into a project directory first (or set `DSH_ALLOW_DANGEROUS_MOUNT=1` if truly intended).
- **`dsh-sbx --dry-run ...`:** Use `--dry-run` to inspect the exact `msb` command line and `--net-rule` flags before launching.
- **`failed to exec "/usr/local/bin/dsh-sandbox" → Exec format error (ENOEXEC)` on Apple silicon:** The cached image is the wrong architecture (an amd64-only publish pulled on an arm64 host). Build for this host and load it under the Sandboxfile tag, which replaces the stale entry:
  ```bash
  msb image rm ghcr.io/mrusso99/dsh-sandbox:<DSH_VERSION>
  ./scripts/build.sh          # auto-detects podman/docker + linux/arm64
  ```
  Once CI has published the multi-arch manifest list (`:<ver>`, `:sha-<commit>`, `:latest`), plain `msb pull` resolves the right platform by itself.
