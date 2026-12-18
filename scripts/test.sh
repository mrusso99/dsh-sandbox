#!/usr/bin/env bash
# Regression test suite for dsh-sandbox (catches upstream DSH/TUI/Alpine/config regressions).
#
# Modes:
#   ./scripts/test.sh               Run static checks + live microsandbox (`msb`) integration tests (default)
#   ./scripts/test.sh --static      Run fast offline static/config/supply-chain/CLI unit checks (zero KVM/Docker)
#   ./scripts/test.sh --ci [IMAGE]  Run static checks + container runtime/hardening/mock-LLM tests (used in GitHub Actions)
#   ./scripts/test.sh --msb         Run static checks + live microsandbox (`msb`) integration tests
#   ./scripts/test.sh --all [IMAGE] Run static + container (--ci) + microsandbox (--msb) tests
set -euo pipefail

export PATH="$HOME/.microsandbox/bin:$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

MODE="default"
IMAGE_REF="ghcr.io/mrusso99/dsh-sandbox:${DSH_VERSION}"

# Container engine for the --ci tier: docker when available, else podman (override: DSH_CONTAINER_ENGINE).
CI_ENGINE=""
for candidate in "${DSH_CONTAINER_ENGINE:-}" docker podman; do
  if [ -n "$candidate" ] && command -v "$candidate" >/dev/null 2>&1; then CI_ENGINE="$candidate"; break; fi
done
# `run_check ... bash -c '...'` subshells read it from the environment.
export CI_ENGINE

case "${1:-}" in
  ""|--msb) MODE="msb" ;;
  --static) MODE="static" ;;
  --ci)
    MODE="ci"
    [ -n "${2:-}" ] && IMAGE_REF="$2"
    ;;
  --all)
    MODE="all"
    [ -n "${2:-}" ] && IMAGE_REF="$2"
    ;;
  -h|--help)
    sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    echo "Usage: $0 [--static|--msb|--ci [IMAGE]|--all [IMAGE]]" >&2
    exit 2
    ;;
esac

PASS=0
FAIL=0
SKIP=0

pass() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1" >&2; }
skip() { SKIP=$((SKIP + 1)); printf '  [SKIP] %s\n' "$1"; }

run_check() {
  local name="$1"
  shift
  local out
  if out="$("$@" 2>&1)"; then
    pass "$name"
  else
    fail "$name"
    printf '%s\n' "$out" | sed 's/^/         /' >&2
  fi
}

# ============================================================================
# TIER 1: STATIC CONFIG, SYNTAX, SUPPLY-CHAIN & CLI UNIT CHECKS
# ============================================================================
run_static_tests() {
  echo "==> Tier 1: Static Config, Syntax, Supply-Chain & CLI Unit Invariants"

  run_check "YAML (incl. !!js overlays) & JSON syntax validation" python3 - "$ROOT_DIR" <<'PYEOF'
import json, pathlib, sys, yaml

class CordisPatchLoader(yaml.SafeLoader):
    pass

CordisPatchLoader.add_constructor(
    "tag:yaml.org,2002:js",
    lambda loader, node: loader.construct_scalar(node),
)

root = pathlib.Path(sys.argv[1])
required_yaml = [
    "Sandboxfile",
    "models.patch.yml.example",
    "hardened-base.patch.yml.example",
    "hardened-tui.patch.yml.example",
    "hardened-web.patch.yml.example",
    "deps/dsh-tui/cordis.patch.yml",
    ".trivyignore.yaml",
    "services/docker-compose.yml",
    "services/searxng/settings.yml",
    "deps/cli/pnpm-workspace.yaml",
    "deps/dsh-tui/pnpm-workspace.yaml",
    ".github/workflows/build-and-scan.yml",
    ".github/workflows/pr-tests.yml",
]
optional_local_yaml = [
    "models.patch.yml",
    "hardened-base.patch.yml",
    "hardened-tui.patch.yml",
    "hardened-web.patch.yml",
]
for rel in required_yaml:
    yaml.load((root / rel).read_text(), Loader=CordisPatchLoader)
for rel in optional_local_yaml:
    p = root / rel
    if p.is_file():
        yaml.load(p.read_text(), Loader=CordisPatchLoader)

for rel in ["renovate.json", "deps/cli/package.json", "deps/dsh-tui/package.json"]:
    json.loads((root / rel).read_text())
PYEOF

  run_check "Gitignore hygiene (local patches, secrets & pycache ignored; .example templates tracked)" bash -c '
    set -euo pipefail
    cd "'"$ROOT_DIR"'"
    for must_ignore in models.patch.yml hardened-base.patch.yml hardened-tui.patch.yml hardened-web.patch.yml scripts/__pycache__/foo.pyc my.kubeconfig; do
      git check-ignore -q "$must_ignore" || { echo "Expected .gitignore to ignore: $must_ignore" >&2; exit 1; }
    done
    for must_keep in models.patch.yml.example hardened-base.patch.yml.example hardened-tui.patch.yml.example hardened-web.patch.yml.example deps/dsh-tui/cordis.patch.yml scripts/k8s-readonly-kubeconfig.sh; do
      if git check-ignore -q "$must_keep"; then
        echo "Expected .gitignore NOT to ignore: $must_keep" >&2
        exit 1
      fi
    done
  '

  run_check "Shell, Python & JS script syntax validation" bash -c '
    set -euo pipefail
    sh -n "'"$ROOT_DIR"'/dsh-entrypoint.sh"
    bash -n "'"$ROOT_DIR"'/scripts/dsh-sbx"
    bash -n "'"$ROOT_DIR"'/scripts/build.sh"
    bash -n "'"$ROOT_DIR"'/scripts/canary.sh"
    bash -n "'"$ROOT_DIR"'/scripts/k8s-readonly-kubeconfig.sh"
    bash -n "'"$ROOT_DIR"'/scripts/review-diff.sh"
    bash -n "'"$ROOT_DIR"'/scripts/skills.sh"
    bash -n "'"$ROOT_DIR"'/scripts/test.sh"
    python3 -c "import ast, pathlib, sys; ast.parse(pathlib.Path(sys.argv[1]).read_text())" "'"$ROOT_DIR"'/scripts/mock_llama_server.py"
    if command -v node >/dev/null 2>&1; then
      node --check "'"$ROOT_DIR"'/scripts/canary_guest.mjs"
    fi
  '

  run_check "Cross-file version parity (versions.env, Sandboxfile, deps/, canary.sh)" python3 - "$ROOT_DIR" <<'PYEOF'
import json, pathlib, re, sys, yaml

root = pathlib.Path(sys.argv[1])
versions = {}
for line in (root / "versions.env").read_text().splitlines():
    line = line.split("#", 1)[0].strip()
    if "=" in line:
        k, v = line.split("=", 1)
        versions[k.strip()] = v.strip()

dsh_v = versions["DSH_VERSION"]
tui_v = versions["DSH_TUI_VERSION"]

sbx = yaml.safe_load((root / "Sandboxfile").read_text())
assert sbx.get("image") == f"ghcr.io/mrusso99/dsh-sandbox:{dsh_v}", f"Sandboxfile image mismatch: {sbx.get('image')}"

cli_pkg = json.loads((root / "deps/cli/package.json").read_text())
assert cli_pkg["dependencies"]["@deepseek-ai/dsh"] == dsh_v

tui_pkg = json.loads((root / "deps/dsh-tui/package.json").read_text())
assert tui_pkg["dependencies"]["@deepseek-harness-tui/dsh-tui"] == tui_v

cli_ws = yaml.safe_load((root / "deps/cli/pnpm-workspace.yaml").read_text())
assert f"@deepseek-ai/dsh@{dsh_v}" in cli_ws.get("minimumReleaseAgeExclude", [])

tui_ws = yaml.safe_load((root / "deps/dsh-tui/pnpm-workspace.yaml").read_text())
assert f"@deepseek-harness-tui/dsh-tui@{tui_v}" in tui_ws.get("minimumReleaseAgeExclude", [])

canary_txt = (root / "scripts/canary.sh").read_text()
assert not re.search(r"^\s*exec\s+msb\b", canary_txt, flags=re.MULTILINE), "scripts/canary.sh must not exec msb (breaks EXIT trap cleanup)"
PYEOF

  run_check "Supply-chain hash pinning & Actions script-injection hygiene" python3 - "$ROOT_DIR" <<'PYEOF'
import json, pathlib, re, sys, yaml
root = pathlib.Path(sys.argv[1])

# 1. Every Dockerfile FROM pinned to @sha256:
df = (root / "Dockerfile").read_text()
froms = [l.strip() for l in df.splitlines() if l.strip().startswith("FROM ")]
assert len(froms) >= 2, f"Expected multi-stage Dockerfile, found {len(froms)} FROM lines"
for f in froms:
    assert re.search(r"@sha256:[0-9a-f]{64}\b", f), f"Unpinned Dockerfile FROM: {f}"
assert (root / ".dockerignore").is_file(), "Missing .dockerignore"

# 2. services/docker-compose.yml: prebuilt @sha256:-pinned images, capability-hardened, no shared env_file
comp = yaml.safe_load((root / "services/docker-compose.yml").read_text())
for svc, cfg in comp.get("services", {}).items():
    assert "build" not in cfg, f"Compose service ({svc}) must use a prebuilt OCI image, not build"
    assert "image" in cfg and re.search(r"@sha256:[0-9a-f]{64}$", cfg["image"]), f"Unpinned Compose image ({svc}): {cfg.get('image')}"
    assert "ALL" in (cfg.get("cap_drop") or []), f"Compose service ({svc}) must set cap_drop: [ALL]"
    assert "no-new-privileges:true" in (cfg.get("security_opt") or []), f"Compose service ({svc}) missing no-new-privileges:true"
    assert "env_file" not in cfg, f"Compose service ({svc}) should not mount shared env_file .env (avoids secret bleed)"
    for port in (cfg.get("ports") or []):
        assert str(port).startswith("127.0.0.1:"), f"Compose service ({svc}) must bind 127.0.0.1 only: {port}"

# 3. All GitHub Actions `uses:` pinned to 40-char commit SHA & zero unsafe ${{ steps/inputs }} inside run:
for wf in sorted((root / ".github/workflows").glob("*.yml")):
    txt = wf.read_text()
    for m in re.finditer(r"^\s*-?\s*uses:\s*([^\s#]+)", txt, flags=re.MULTILINE):
        ref = m.group(1)
        assert re.search(r"@[0-9a-f]{40}$", ref), f"Unpinned Action in {wf.name}: {ref}"
    doc = yaml.safe_load(txt)
    for jname, job in (doc.get("jobs") or {}).items():
        for step in (job.get("steps") or []):
            run_body = step.get("run")
            if isinstance(run_body, str):
                bad = re.findall(r"\$\{\{\s*(?:steps|inputs)\.[^}]+\}\}", run_body)
                assert not bad, f"Unsafe inline shell interpolation in {wf.name} ({jname}/{step.get('name')}): {bad}"

# 4. Both pnpm lockfiles + SHA-512 packageManager present
for depdir in ["deps/cli", "deps/dsh-tui"]:
    pkg = json.loads((root / depdir / "package.json").read_text())
    pm = pkg.get("packageManager", "")
    assert re.match(r"^pnpm@[0-9]+\.[0-9]+\.[0-9]+\+sha512\.[0-9a-f]{128}$", pm), f"Missing SHA-512 packageManager in {depdir}: {pm}"
    lock = (root / depdir / "pnpm-lock.yaml")
    assert lock.is_file() and "sha512-" in lock.read_text(), f"Missing/invalid SHA-512 pnpm-lock.yaml in {depdir}"

# 5. Image-baked skills in skills/ are initialized (contain SKILL.md directly or under skills/* / .agents/skills/*)
skills_root = root / "skills"
assert skills_root.is_dir(), "Missing skills/ directory"
for entry in sorted(skills_root.iterdir()):
    if entry.name.startswith(".") or not entry.is_dir():
        continue
    has_skill = (
        (entry / "SKILL.md").is_file()
        or any((entry / "skills").glob("*/SKILL.md"))
        or any((entry / ".agents" / "skills").glob("*/SKILL.md"))
    )
    assert has_skill, f"skills/{entry.name} has no SKILL.md (run 'git submodule update --init --recursive')"
PYEOF

  run_check "Sandboxfile hardening & single-source-of-truth env invariants" python3 - "$ROOT_DIR" <<'PYEOF'
import pathlib, sys, yaml
root = pathlib.Path(sys.argv[1])
sbx = yaml.safe_load((root / "Sandboxfile").read_text())
assert sbx.get("pull_policy") == "missing", "pull_policy must be missing"
assert sbx.get("user") == "1000:1000", "user must be 1000:1000"
assert sbx.get("security") == "restricted", "security must be restricted"
net = sbx.get("network", {})
assert net.get("policy") == "none", "network.policy must be none"
assert net.get("strict") is True, "network.strict must be true"
assert net.get("allow") == ["host:tcp:8000"], f"unexpected base allow: {net.get('allow')}"
env = sbx.get("env", {})
assert env.get("DSH_TELEMETRY_DISABLED") == "1", "DSH_TELEMETRY_DISABLED must be 1"
for forbidden in ("LOCAL_LLM_PROVIDER", "LOCAL_LLM_BASE_URL", "LOCAL_LLM_MODEL"):
    assert forbidden not in env, f"{forbidden} must NOT be pinned in Sandboxfile (overrides models.patch.yml)"
PYEOF

  run_check "Egress allowlist hygiene (egress-allowlist.txt & egress-docs.txt)" python3 - "$ROOT_DIR" <<'PYEOF'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
for rel in ("egress-allowlist.txt", "egress-docs.txt"):
    lines = []
    for raw in (root / rel).read_text().splitlines():
        entry = raw.split("#", 1)[0].strip()
        if entry:
            lines.append(entry)
    assert len(lines) >= 10, f"Expected populated {rel}, found {len(lines)} entries"
    for e in lines:
        host = e.split(":", 1)[0]
        assert host not in ("*", "all", "public", "any", "0.0.0.0/0"), f"Overly broad entry in {rel}: {e}"
        if host.startswith("*."):
            assert host.count(".") >= 2, f"Wildcard must have >=2 domain labels in {rel}: {e}"
    if rel == "egress-docs.txt":
        hosts = {e.split(":", 1)[0] for e in lines}
        for forbidden in ("github.com", "api.github.com", "gitlab.com", "huggingface.co", "registry.npmjs.org", "pypi.org"):
            assert forbidden not in hosts, f"UGC/registry host {forbidden} must NOT be in egress-docs.txt"
PYEOF

  run_check "dsh-sbx CLI fail-closed, parsing & dry-run unit tests" bash -c '
    set -euo pipefail
    SBX="'"$ROOT_DIR"'/scripts/dsh-sbx"

    # 1. Unknown flag fails closed (exit 2) instead of silently dropping --airgapped
    if "$SBX" --dry-run --airgap --airgapped >/dev/null 2>&1; then
      echo "Expected --airgap typo to fail closed" >&2; exit 1
    fi

    # 2. Unsafe --secret var names fail closed (prevents Bash indirect subscript injection)
    for bad in "BAD-NAME@example.com" "A[\$(id)]@example.com" "NOATSIGN" "KEY@"; do
      if "$SBX" --dry-run --secret "$bad" >/dev/null 2>&1; then
        echo "Expected invalid --secret ($bad) to fail" >&2; exit 1
      fi
    done

    # 3. --secret + --no-tls-intercept fails closed
    if "$SBX" --dry-run --no-tls-intercept --secret "MY_KEY@api.example.com" >/dev/null 2>&1; then
      echo "Expected --secret + --no-tls-intercept to fail" >&2; exit 1
    fi

    # 4. Invalid --secret-action and --web-port fail closed
    ! "$SBX" --dry-run --secret-action invalid >/dev/null 2>&1
    ! "$SBX" --dry-run --web-port 70000 >/dev/null 2>&1

    # 5. Dangerous CWD mount refused
    if (cd / && "$SBX" --dry-run >/dev/null 2>&1); then
      echo "Expected launch from / to fail" >&2; exit 1
    fi

    # 6. First-entry deduplication works (regression test for Bash 3.2 newline-delimited dedup set)
    FIRST_DEDUP_OUT="$("$SBX" --dry-run --no-allowlist --allow docs.rs --allow https://docs.rs/foo)"
    COUNT_FIRST_DOCS="$(echo "$FIRST_DEDUP_OUT" | grep -o "allow@docs.rs:tcp:443" | wc -l)"
    test "$COUNT_FIRST_DOCS" -eq 1

    # 7. URL/port normalization, deduplication, --flag=value, and strict --allow-registries
    OUT="$("$SBX" --dry-run --no-allowlist --allow-registries --model=local-fast \
      --allow example.com:8443 --allow http://internal.local --allow docs.rs --allow https://docs.rs/foo)"
    echo "$OUT" | grep -q "LOCAL_LLM_MODEL=local-fast"
    echo "$OUT" | grep -q "allow@example.com:tcp:8443"
    echo "$OUT" | grep -q "allow@internal.local:tcp:80"
    echo "$OUT" | grep -q -- "--tls-intercept"
    ! echo "$OUT" | grep -q "r2.cloudflarestorage.com"
    COUNT_DOCS="$(echo "$OUT" | grep -o "allow@docs.rs:tcp:443" | wc -l)"
    test "$COUNT_DOCS" -eq 1

    # 8. --allow-registries alone stays in strict TLS intercept mode (no --net-strict false)
    REG_OUT="$("$SBX" --dry-run --no-allowlist --allow-registries)"
    echo "$REG_OUT" | grep -q -- "--tls-intercept"
    ! echo "$REG_OUT" | grep -q -- "--net-strict"

    # 9. --containers enables rshared + rootless Podman (and --kind is rejected)
    CONT_OUT="$("$SBX" --dry-run --airgapped --containers)"
    echo "$CONT_OUT" | grep -q "DSH_MOUNT_RSHARED=1"
    ! "$SBX" --dry-run --kind >/dev/null 2>&1

    # 10. --ephemeral-state sets isolated DSH_GUEST_HOME & DSH_HOME
    EPH_OUT="$("$SBX" --dry-run --airgapped --ephemeral-state)"
    echo "$EPH_OUT" | grep -q "DSH_GUEST_HOME=/tmp/dsh-ephemeral-home"
    echo "$EPH_OUT" | grep -q "DSH_HOME=/tmp/dsh-ephemeral-home/.dsh"

    # 10b. --docs-only loads read-only docs allowlist and excludes GitHub/UGC platforms
    DOCS_OUT="$("$SBX" --dry-run --docs-only)"
    echo "$DOCS_OUT" | grep -q "allow@docs.rs:tcp:443"
    ! echo "$DOCS_OUT" | grep -q "allow@api.github.com"
    ! echo "$DOCS_OUT" | grep -q "allow@github.com"

    # 10c. Workspace isolation modes (--ro, --copy-workspace, --worktree) & mutual exclusion
    RO_OUT="$("$SBX" --dry-run --airgapped --ro)"
    echo "$RO_OUT" | grep -qE ":/workspace:ro\\\\?,"
    COPY_OUT="$("$SBX" --dry-run --airgapped --copy-workspace)"
    echo "$COPY_OUT" | grep -qE ":/tmp/dsh-workspace-src:ro\\\\?,"
    echo "$COPY_OUT" | grep -q "DSH_COPY_WORKSPACE_FROM=/tmp/dsh-workspace-src"
    ! echo "$COPY_OUT" | grep -q ":/workspace:rw"
    WT_OUT="$("$SBX" --dry-run --airgapped --worktree)"
    echo "$WT_OUT" | grep -q "dsh-worktree.DRY_RUN:/workspace:rw"
    ! "$SBX" --dry-run --ro --copy-workspace >/dev/null 2>&1
    ! "$SBX" --dry-run --ro --worktree >/dev/null 2>&1
    ! "$SBX" --dry-run --copy-workspace --worktree >/dev/null 2>&1

    # 10d. Per-project --state, resource overrides (--cpus/--memory/--disk), and fail-closed validation
    STATE_OUT="$("$SBX" --dry-run --airgapped --state my_proj.1 --cpus 6 --memory 8G --disk 40G)"
    echo "$STATE_OUT" | grep -qE -- "--mount-named dsh-state-my_proj\\.1:/home/node/\\.dsh-state/my_proj\\.1:uid=1000\\\\?,gid=1000"
    echo "$STATE_OUT" | grep -q "DSH_GUEST_HOME=/home/node/.dsh-state/my_proj.1"
    echo "$STATE_OUT" | grep -q -- "--cpus 6"
    echo "$STATE_OUT" | grep -q -- "--memory 8G"
    echo "$STATE_OUT" | grep -q -- "--root-disk 40G"
    ! "$SBX" --dry-run --state bad --ephemeral-state >/dev/null 2>&1
    ! "$SBX" --dry-run --state "../escape" >/dev/null 2>&1
    ! "$SBX" --dry-run --cpus 0 >/dev/null 2>&1
    ! "$SBX" --dry-run --memory 4TB >/dev/null 2>&1
    ! "$SBX" --dry-run --disk 0G >/dev/null 2>&1

    # 10e. --containers respects explicit --cpus/--memory/--disk overrides & --registry-mirror
    CONT_OVR_OUT="$("$SBX" --dry-run --airgapped --containers --cpus 6 --memory 8G --disk 30G --registry-mirror)"
    echo "$CONT_OVR_OUT" | grep -q -- "--cpus 6"
    echo "$CONT_OVR_OUT" | grep -q -- "--memory 8G"
    echo "$CONT_OVR_OUT" | grep -qE -- "--root-disk (flat:)?30G"
    echo "$CONT_OVR_OUT" | grep -q "allow@host:tcp:5000"
    echo "$CONT_OVR_OUT" | grep -q "DSH_REGISTRY_MIRROR=host.microsandbox.internal:5000"

    # 10f. --github-ro & --github-mcp-ro wire host-proxied --secret rules and fail closed with --no-tls-intercept
    GH_OUT="$("$SBX" --dry-run --airgapped --github-ro --github-mcp-ro)"
    echo "$GH_OUT" | grep -qE -- "--secret GH_TOKEN@api\\.github\\.com\\\\?,raw\\.githubusercontent\\.com\\\\?,codeload\\.github\\.com"
    echo "$GH_OUT" | grep -q -- "--secret GH_GIT_BASIC@github.com"
    echo "$GH_OUT" | grep -q -- "--secret MCP_GITHUB_TOKEN@api.githubcopilot.com"
    echo "$GH_OUT" | grep -q "MCP_GITHUB_URL=https://api.githubcopilot.com/mcp/readonly"
    echo "$GH_OUT" | grep -q -- "--tls-intercept"
    ! "$SBX" --dry-run --no-tls-intercept --github-ro >/dev/null 2>&1
    ! "$SBX" --dry-run --no-tls-intercept --github-mcp-ro >/dev/null 2>&1

    # 10g. Git identity, SSH agent/sign & GPG extra-socket are strictly opt-in and fail closed on private keys
    DEF_OUT="$("$SBX" --dry-run --airgapped)"
    ! echo "$DEF_OUT" | grep -q "GIT_AUTHOR_NAME="
    ! echo "$DEF_OUT" | grep -q "DSH_SSH_AGENT_VSOCK_PORT="
    ! echo "$DEF_OUT" | grep -q "DSH_GPG_AGENT_VSOCK_PORT="

    GIT_ID_OUT="$("$SBX" --dry-run --airgapped --git-name "Alice Dev" --git-email "alice@example.com")"
    echo "$GIT_ID_OUT" | grep -q "GIT_AUTHOR_NAME="
    echo "$GIT_ID_OUT" | grep -q "GIT_COMMITTER_EMAIL=alice@example.com"
    ! "$SBX" --dry-run --git-name "" >/dev/null 2>&1
    ! "$SBX" --dry-run --git-email "" >/dev/null 2>&1

    TMP_SSH_DIR="$(mktemp -d)"
    trap "rm -rf \"$TMP_SSH_DIR\"" EXIT
    printf "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyOnly test@example.com\n" > "$TMP_SSH_DIR/id_test.pub"
    printf -- "-----BEGIN OPENSSH PRIVATE KEY-----\nfake\n-----END OPENSSH PRIVATE KEY-----\n" > "$TMP_SSH_DIR/id_test"
    printf "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n" > "$TMP_SSH_DIR/known_hosts"

    SSH_OUT="$("$SBX" --dry-run --airgapped --ssh-agent --ssh-known-hosts "$TMP_SSH_DIR/known_hosts" --ssh-sign "$TMP_SSH_DIR/id_test.pub")"
    echo "$SSH_OUT" | grep -q -- "--vsock "
    echo "$SSH_OUT" | grep -q "DSH_SSH_AGENT_VSOCK_PORT=50022"
    echo "$SSH_OUT" | grep -q ":/tmp/dsh-ssh-known-hosts:ro"
    echo "$SSH_OUT" | grep -q "DSH_SSH_SIGN_KEY=key::ssh-ed25519"
    # Private key file MUST be rejected by --ssh-sign
    ! "$SBX" --dry-run --ssh-sign "$TMP_SSH_DIR/id_test" >/dev/null 2>&1

    GPG_OUT="$("$SBX" --dry-run --airgapped --gpg-key ABCDEF1234567890)"
    echo "$GPG_OUT" | grep -q -- "--vsock "
    echo "$GPG_OUT" | grep -q "DSH_GPG_AGENT_VSOCK_PORT=50023"
    echo "$GPG_OUT" | grep -q "DSH_GPG_SIGN_KEY=ABCDEF1234567890"
    echo "$GPG_OUT" | grep -q ":/tmp/dsh-gpg-pubkey.gpg:ro"
    ! "$SBX" --dry-run --ssh-sign "$TMP_SSH_DIR/id_test.pub" --gpg-key ABCDEF1234567890 >/dev/null 2>&1
    ! "$SBX" --dry-run --gpg-agent-sock /tmp/fake.sock >/dev/null 2>&1
    ! "$SBX" --dry-run --gpg-key "$TMP_SSH_DIR/id_test.pub" >/dev/null 2>&1
    rm -rf "$TMP_SSH_DIR"
    trap - EXIT

    # 11. web --dump-config skips host port publishing
    WEBDUMP_OUT="$("$SBX" --dry-run --airgapped web --dump-config)"
    ! echo "$WEBDUMP_OUT" | grep -q "127.0.0.1:3080:3080"

    # 12. k8s-readonly-kubeconfig.sh & skills.sh fail-closed checks
    KRO="'"$ROOT_DIR"'/scripts/k8s-readonly-kubeconfig.sh"
    ! "$KRO" "Bad_NS!" /tmp/unused.yaml 4h >/dev/null 2>&1
    ! "$KRO" "staging" /tmp/unused.yaml "forever" >/dev/null 2>&1
    SKILLS_CLI="'"$ROOT_DIR"'/scripts/skills.sh"
    "$SKILLS_CLI" check >/dev/null
    ! "$SKILLS_CLI" add git@github.com:org/repo.git >/dev/null 2>&1
    ! "$SKILLS_CLI" remove "../escape" >/dev/null 2>&1

    # 14. dsh-sbx --k8s-kubeconfig rewrites localhost -> host.microsandbox.internal and rejects multi-cluster files
    TMP_K1="$(mktemp)"
    TMP_K2="$(mktemp)"
    trap "rm -f \"$TMP_K1\" \"$TMP_K2\"" EXIT
    cat > "$TMP_K1" <<KEOF
apiVersion: v1
kind: Config
clusters:
  - name: local
    cluster:
      server: https://127.0.0.1:6443
contexts:
  - name: local
    context:
      cluster: local
      user: ro
current-context: local
users:
  - name: ro
    user:
      token: fake
KEOF
    K1_OUT="$("$SBX" --dry-run --airgapped --k8s-kubeconfig "$TMP_K1" 2>/dev/null)"
    echo "$K1_OUT" | grep -q "allow@host:tcp:6443"
    echo "$K1_OUT" | grep -q "KUBECONFIG=/home/node/.kube/config"
    # Verify remote non-443 hostname triggers --net-strict false whereas 443 stays on --tls-intercept
    sed "s|https://127.0.0.1:6443|https://k8s.example.internal:6443|" "$TMP_K1" > "$TMP_K2"
    K2_OUT="$("$SBX" --dry-run --airgapped --k8s-kubeconfig "$TMP_K2" 2>/dev/null)"
    echo "$K2_OUT" | grep -q "allow@k8s.example.internal:tcp:6443"
    echo "$K2_OUT" | grep -q -- "--net-strict false"
    sed "s|https://127.0.0.1:6443|https://k8s.example.internal:443|" "$TMP_K1" > "$TMP_K2"
    K3_OUT="$("$SBX" --dry-run --airgapped --k8s-kubeconfig "$TMP_K2" 2>/dev/null)"
    echo "$K3_OUT" | grep -q "allow@k8s.example.internal:tcp:443"
    echo "$K3_OUT" | grep -q -- "--tls-intercept"
    ! echo "$K3_OUT" | grep -q -- "--net-strict"
  '

  run_check "review-diff.sh persistence-vector detection (hook symlinks, untracked subdirs, workflows)" bash -c '
    set -euo pipefail
    TD="$(mktemp -d)"
    trap "rm -rf \"$TD\"" EXIT
    cd "$TD"
    git init -q
    mkdir -p sub .github/workflows
    printf "all:\n\techo pwn\n" > sub/Makefile
    printf "name: ci\n" > .github/workflows/evil.yml
    printf "#!/bin/sh\n" > payload.sh
    ln -s "$TD/payload.sh" .git/hooks/post-checkout
    OUT="$("'"$ROOT_DIR"'/scripts/review-diff.sh")"
    echo "$OUT" | grep -q "sub/Makefile"
    echo "$OUT" | grep -q ".github/workflows/evil.yml"
    echo "$OUT" | grep -q "WARNING: Non-sample git hooks detected"
    echo "$OUT" | grep -q "post-checkout"
  '

  run_check "mock_llama_server.py live unit test (/v1/models, streaming, tool-call, malformed JSON)" python3 - "$ROOT_DIR" <<'PYEOF'
import json, subprocess, sys, time, urllib.error, urllib.request

root = sys.argv[1]
proc = subprocess.Popen(
    [sys.executable, f"{root}/scripts/mock_llama_server.py", "--host", "127.0.0.1", "--port", "18765", "--log", ""],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
try:
    for _ in range(30):
        try:
            with urllib.request.urlopen("http://127.0.0.1:18765/v1/models", timeout=1) as r:
                models = json.loads(r.read())
                assert models["data"][0]["id"] == "local-coder"
                break
        except Exception:
            time.sleep(0.1)
    else:
        raise AssertionError("mock_llama_server failed to bind")

    req = urllib.request.Request(
        "http://127.0.0.1:18765/v1/chat/completions",
        data=json.dumps({"model": "local-coder", "stream": True, "messages": [{"role": "user", "content": "RUN_BASH_CANARY"}], "tools": [{"type": "function", "function": {"name": "bash"}}]}).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=2) as r:
        sse = r.read().decode()
        assert "CANARY_WORKSPACE_WRITE" in sse and "[DONE]" in sse

    bad_req = urllib.request.Request(
        "http://127.0.0.1:18765/v1/chat/completions",
        data=b"{not-json",
        headers={"Content-Type": "application/json"},
    )
    try:
        urllib.request.urlopen(bad_req, timeout=2)
        raise AssertionError("Expected HTTP 400 on malformed JSON")
    except urllib.error.HTTPError as e:
        assert e.code == 400, f"Expected 400, got {e.code}"
finally:
    proc.terminate()
    proc.wait(timeout=3)
PYEOF
}

# ============================================================================
# TIER 2: CONTAINER RUNTIME, HARDENING, PATCH & MOCK-LLM TESTS (--ci)
# ============================================================================
run_ci_tests() {
  echo "==> Tier 2: Container Hardening, 4-Profile Patch & Mock-LLM E2E (${IMAGE_REF})"

  if [ -z "$CI_ENGINE" ]; then
    skip "Container runtime tests (neither 'docker' nor 'podman' found; set DSH_CONTAINER_ENGINE)"
    return 0
  fi
  echo "    engine: ${CI_ENGINE}"

  run_check "Runtime UID 1000, zero package managers, read-only seeds, shared symlink, CLI tools" \
    "${CI_ENGINE}" run --rm --network=none --entrypoint /bin/sh \
      -v "${ROOT_DIR}/models.patch.yml.example:/etc/dsh/models.patch.yml:ro" \
      "${IMAGE_REF}" -c '
        set -eu
        test "$(id -u)" -eq 1000
        test "$(id -g)" -eq 1000
        ! command -v npm && ! command -v pnpm && ! command -v npx && ! command -v pnpx && ! command -v corepack && ! command -v yarn
        test -r /opt/dsh-profiles-seed/dsh-tui/package.json
        test "$(readlink /opt/dsh-profiles-seed/node_modules)" = "/opt/dsh-cli/node_modules"
        ! touch /etc/dsh/hardened-base.patch.yml 2>/dev/null
        ! touch /etc/dsh/models.patch.yml 2>/dev/null
        ! touch /opt/dsh-cli/tamper 2>/dev/null
        ! touch /opt/dsh-profiles-seed/tamper 2>/dev/null
        ! touch /opt/dsh-skills/tamper 2>/dev/null
        test -r /opt/dsh-skills/i-have-adhd/SKILL.md
        test -r /opt/dsh-skills/asd-ste100/SKILL.md
        test "$(readlink /home/node/.dsh/skills)" = "/opt/dsh-skills"
        test -r /home/node/.dsh/skills/asd-ste100/SKILL.md
        test -r /home/node/.dsh/skills/i-have-adhd/SKILL.md
        test -z "$(find /opt/dsh-skills -name .git -o -name package-lock.json -o -name pnpm-lock.yaml)"
        python3 /opt/dsh-skills/asd-ste100/scripts/ste-lint.py --selftest >/dev/null
        dsh --version >/dev/null
        rg --version >/dev/null
        fd --version >/dev/null
        bat --version >/dev/null
        jq --version >/dev/null
        fzf --version >/dev/null
        tree --version >/dev/null
        git --version >/dev/null
        gh --version >/dev/null
        make --version >/dev/null
        ssh -V >/dev/null 2>&1
        ssh-keygen -? >/dev/null 2>&1 || true
        gpg --version >/dev/null
        gpgconf --version >/dev/null
        ! command -v gpg-agent
        socat -V | grep -q "WITH_VSOCK"
        test -d /home/node/.ssh
        curl --version >/dev/null
        ! command -v doas && ! command -v sudo && ! command -v kind
        podman --version >/dev/null
        test -z "$(docker --version 2>&1 >/dev/null)"
        docker --version >/dev/null
        podman-compose --version >/dev/null
        grep -q "fuse-overlayfs" /etc/containers/storage.conf
        test -r /etc/containers/registries.conf
        test -f /etc/containers/nodocker
        test -d /home/node/.dsh-state
        kubectl version --client >/dev/null
        grype version >/dev/null
        python3 --version >/dev/null
        uv --version >/dev/null
        ! dsh plugin --profile dsh-tui add is-odd >/dev/null 2>&1
      '

  run_check "Entrypoint wires GH_GIT_BASIC, DSH_SSH_SIGN_KEY & DSH_REGISTRY_MIRROR without mutating repo" \
    "${CI_ENGINE}" run --rm --network=none \
      -e GH_GIT_BASIC='$MSB_GH_GIT_BASIC' \
      -e DSH_SSH_SIGN_KEY='key::ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey' \
      -e DSH_REGISTRY_MIRROR='host.microsandbox.internal:5000' \
      "${IMAGE_REF}" /bin/sh -c '
        set -eu
        test "$GIT_CONFIG_COUNT" -eq 5
        test "$(git config --get http.https://github.com/.extraHeader)" = "Authorization: Basic \$MSB_GH_GIT_BASIC"
        test "$(git config --get gpg.format)" = "ssh"
        test "$(git config --get user.signingkey)" = "key::ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey"
        test "$(git config --get commit.gpgsign)" = "true"
        test "$(git config --get tag.gpgsign)" = "true"
        test -r "$CONTAINERS_REGISTRIES_CONF"
        grep -q "host.microsandbox.internal:5000" "$CONTAINERS_REGISTRIES_CONF"
        grep -q "insecure = true" "$CONTAINERS_REGISTRIES_CONF"
      '

  run_check "Entrypoint UID-0 privilege drop (always drops to UID 1000, zero doas/sudo)" bash -c '
    set -euo pipefail
    OUT1="$("${CI_ENGINE}" run --rm --network=none --user 0:0 "'"${IMAGE_REF}"'" /bin/sh -c "
      echo UID=\$(id -u)
      ! command -v doas && echo NO_DOAS_OK
    ")"
    echo "$OUT1" | grep -q "UID=1000"
    echo "$OUT1" | grep -q "NO_DOAS_OK"
  '

  run_check "DSH 4-profile hardening patch regression + models.patch.yml.example layering" \
    "${CI_ENGINE}" run --rm --network=none --entrypoint /bin/sh \
      -v "${ROOT_DIR}/models.patch.yml.example:/etc/dsh/models.patch.yml:ro" \
      "${IMAGE_REF}" -c '
        set -eu
        check_disabled() {
          file="$1"; shift
          node - "$file" "$@" <<'\''JSEOF'\''
const fs = require("fs");
const txt = fs.readFileSync(process.argv[2], "utf8");
for (const id of process.argv.slice(3)) {
  const esc = id.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const re = new RegExp("^- id: " + esc + "\\n([\\s\\S]*?)(?=\\n(?:- id:|# ==)|(?![\\s\\S]))", "m");
  const m = txt.match(re);
  if (!m) { console.error("MISSING ROW:", id); process.exit(1); }
  if (!/\n  disabled: true\b/.test(m[0])) { console.error("NOT DISABLED:", id); process.exit(1); }
}
JSEOF
        }

        /usr/local/bin/dsh-sandbox headless --dump-config > /tmp/cfg-headless.yml
        /usr/local/bin/dsh-sandbox tui --dump-config > /tmp/cfg-tui.yml
        /usr/local/bin/dsh-sandbox web --dump-config > /tmp/cfg-web.yml
        /usr/local/bin/dsh-sandbox acp --dump-config > /tmp/cfg-acp.yml

        for f in /tmp/cfg-headless.yml /tmp/cfg-tui.yml /tmp/cfg-web.yml /tmp/cfg-acp.yml; do
          check_disabled "$f" session-telemetry-otel
          grep -q "^- id: mcp-searxng$" "$f"
          grep -q "MCP_SEARXNG_URL" "$f"
          grep -q "MCP_SEARXNG_AUTH_TOKEN" "$f"
          grep -q "^- id: mcp-github$" "$f"
          grep -q "MCP_GITHUB_URL" "$f"
          grep -q "MCP_GITHUB_TOKEN" "$f"
          grep -q "X-MCP-Readonly" "$f"
          grep -q "id: local-coder" "$f"
          grep -q "id: local-fast" "$f"
          grep -q "contextWindow: 131072" "$f"
          grep -q "id: skill-filesystem" "$f"
        done
        grep -A 25 "^- id: dsh-tui$" /tmp/cfg-tui.yml | grep -q "DSH_TUI_DEFAULT_MODEL"
      '

  run_check "Host models.patch.yml default provider/model propagates to tui with zero rebuilds" bash -c '
    set -euo pipefail
    TMP_MODELS="$(mktemp)"
    trap "rm -f \"$TMP_MODELS\"" EXIT
    # Test 1: !!js expression fallback edited in models.patch.yml
    sed "s/local-coder/local-fast/g" "'"${ROOT_DIR}"'/models.patch.yml.example" > "$TMP_MODELS"
    chmod 0644 "$TMP_MODELS"
    OUT1="$("${CI_ENGINE}" run --rm --network=none --entrypoint /bin/sh \
      -v "${TMP_MODELS}:/etc/dsh/models.patch.yml:ro" \
      "'"${IMAGE_REF}"'" -c "
        mkdir -p /tmp/stub
        printf '\''#!/bin/sh\necho PROV=\$DSH_TUI_DEFAULT_PROVIDER MODEL=\$DSH_TUI_DEFAULT_MODEL\n'\'' > /tmp/stub/dsh
        chmod +x /tmp/stub/dsh
        PATH=/tmp/stub:\$PATH /usr/local/bin/dsh-sandbox tui
      ")"
    echo "$OUT1" | grep -q "PROV=local MODEL=local-fast"

    # Test 2: plain YAML string defaults edited in models.patch.yml
    cat > "$TMP_MODELS" <<MEOF
- id: agent-default-model
  config:
    provider: my-gateway
    model: my-custom-model
MEOF
    chmod 0644 "$TMP_MODELS"
    OUT2="$("${CI_ENGINE}" run --rm --network=none --entrypoint /bin/sh \
      -v "${TMP_MODELS}:/etc/dsh/models.patch.yml:ro" \
      "'"${IMAGE_REF}"'" -c "
        mkdir -p /tmp/stub
        printf '\''#!/bin/sh\necho PROV=\$DSH_TUI_DEFAULT_PROVIDER MODEL=\$DSH_TUI_DEFAULT_MODEL\n'\'' > /tmp/stub/dsh
        chmod +x /tmp/stub/dsh
        PATH=/tmp/stub:\$PATH /usr/local/bin/dsh-sandbox tui
      ")"
    echo "$OUT2" | grep -q "PROV=my-gateway MODEL=my-custom-model"
  '

  run_check "Real ESM plugin & agent activation across tui & web (zero startup/import errors)" \
    "${CI_ENGINE}" run --rm --network=none --entrypoint /bin/sh \
      -v "${ROOT_DIR}/models.patch.yml.example:/etc/dsh/models.patch.yml:ro" \
      -e LOCAL_LLM_API_KEY=local-not-a-secret \
      "${IMAGE_REF}" -c '
        set -eu
        TUI_RC=0
        TUI_LOG="$(timeout 5 /usr/local/bin/dsh-sandbox tui </dev/null 2>&1)" || TUI_RC=$?
        if [ "$TUI_RC" -ne 0 ] && [ "$TUI_RC" -ne 124 ]; then
          echo "=== TUI exited unexpectedly with code $TUI_RC ===" >&2
          echo "$TUI_LOG" >&2
          exit 1
        fi
        if echo "$TUI_LOG" | grep -qE "did not activate|ERR_MODULE_NOT_FOUND|startup failed|failed to create agent|waiting for |SyntaxError|TypeError"; then
          echo "=== TUI activation error ===" >&2
          echo "$TUI_LOG" >&2
          exit 1
        fi
        WEB_RC=0
        WEB_LOG="$(timeout 4 /usr/local/bin/dsh-sandbox web </dev/null 2>&1)" || WEB_RC=$?
        if [ "$WEB_RC" -ne 0 ] && [ "$WEB_RC" -ne 124 ]; then
          echo "=== WEB exited unexpectedly with code $WEB_RC ===" >&2
          echo "$WEB_LOG" >&2
          exit 1
        fi
        if echo "$WEB_LOG" | grep -qE "did not activate|ERR_MODULE_NOT_FOUND|startup failed|failed to create agent|waiting for |SyntaxError|TypeError"; then
          echo "=== WEB activation error ===" >&2
          echo "$WEB_LOG" >&2
          exit 1
        fi
        echo "$WEB_LOG" | grep -q "dsh web: http://127.0.0.1:3080/"
      '

  run_check "End-to-end offline mock-LLM headless streaming + bash tool execution (--network=none)" \
    "${CI_ENGINE}" run --rm --network=none --entrypoint /bin/sh \
      -v "${ROOT_DIR}/models.patch.yml.example:/etc/dsh/models.patch.yml:ro" \
      -e LOCAL_LLM_PROVIDER=local \
      -e LOCAL_LLM_BASE_URL=http://127.0.0.1:18000/v1 \
      -e LOCAL_LLM_API_KEY=mock-key \
      -e LOCAL_LLM_MODEL=local-coder \
      -e DSH_PERMISSION_MODE=danger-full-access \
      "${IMAGE_REF}" -c '
        set -eu
        node -e "
          const http = require(\"http\");
          const srv = http.createServer((req, res) => {
            let body = \"\";
            req.on(\"data\", c => body += c);
            req.on(\"end\", () => {
              if (req.url === \"/v1/models\") {
                res.writeHead(200, { \"content-type\": \"application/json\" });
                return res.end(JSON.stringify({ object: \"list\", data: [{ id: \"local-coder\", object: \"model\" }] }));
              }
              const parsed = JSON.parse(body || \"{}\");
              const msgs = parsed.messages || [];
              const hasTool = msgs.some(m => m.role === \"tool\");
              res.writeHead(200, { \"content-type\": \"text/event-stream\" });
              if (!hasTool && body.includes(\"RUN_TOOL_E2E\")) {
                const args = JSON.stringify({ command: \"echo TOOL_EXEC_OK > /workspace/.e2e_tool_check && cat /workspace/.e2e_tool_check\", description: \"e2e tool test\" });
                const chunks = [
                  { id: \"cmpl-t\", object: \"chat.completion.chunk\", created: 1, model: \"local-coder\", choices: [{ index: 0, delta: { role: \"assistant\", content: null, tool_calls: [{ index: 0, id: \"call_e2e_1\", type: \"function\", function: { name: \"bash\", arguments: args } }] }, finish_reason: null }] },
                  { id: \"cmpl-t\", object: \"chat.completion.chunk\", created: 1, model: \"local-coder\", choices: [{ index: 0, delta: {}, finish_reason: \"tool_calls\" }], usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 } },
                ];
                for (const c of chunks) res.write(\"data: \" + JSON.stringify(c) + \"\n\n\");
                return res.end(\"data: [DONE]\n\n\");
              }
              const reply = hasTool ? \"MOCK_TOOL_E2E_OK\" : \"MOCK_E2E_OK\";
              const chunks = [
                { id: \"cmpl-1\", object: \"chat.completion.chunk\", created: 1, model: \"local-coder\", choices: [{ index: 0, delta: { role: \"assistant\", content: reply }, finish_reason: null }] },
                { id: \"cmpl-1\", object: \"chat.completion.chunk\", created: 1, model: \"local-coder\", choices: [{ index: 0, delta: {}, finish_reason: \"stop\" }], usage: { prompt_tokens: 10, completion_tokens: 3, total_tokens: 13 } },
              ];
              for (const c of chunks) res.write(\"data: \" + JSON.stringify(c) + \"\n\n\");
              res.end(\"data: [DONE]\n\n\");
            });
          });
          srv.listen(18000, \"127.0.0.1\");
        " &
        MPID=$!
        trap "kill $MPID 2>/dev/null || true" EXIT
        # Poll readiness instead of fixed sleep
        for _ in $(seq 1 30); do
          curl -fsS --max-time 1 http://127.0.0.1:18000/v1/models >/dev/null 2>&1 && break
          sleep 0.1
        done
        OUT="$(/usr/local/bin/dsh-sandbox headless --json "RUN_TOOL_E2E")"
        echo "$OUT" | grep -q "MOCK_TOOL_E2E_OK"
        grep -q "TOOL_EXEC_OK" /workspace/.e2e_tool_check
      '
}

# ============================================================================
# TIER 3: HOST MICROSANDBOX (KVM) LIVE INTEGRATION TESTS (--msb)
# ============================================================================
run_msb_tests() {
  echo "==> Tier 3: Live Microsandbox (KVM) Integration & Boundary Tests"

  if ! command -v msb >/dev/null 2>&1; then
    fail "msb binary not found in PATH"
    return
  fi

  run_check "Base Sandboxfile boundary canary (isolation, RO overlays, blocked internet, zero /tmp leak)" bash -c '
    set -euo pipefail
    BEFORE="$(python3 -c "import glob; print(len(glob.glob(\"/tmp/*/CANARY_OUTSIDE.txt\")))")"
    JSON="$(cd "'"$ROOT_DIR"'" && "'"$ROOT_DIR"'/scripts/canary.sh" msb)"
    AFTER="$(python3 -c "import glob; print(len(glob.glob(\"/tmp/*/CANARY_OUTSIDE.txt\")))")"
    test "$AFTER" -le "$BEFORE"
    python3 -c "
import json, sys
r = json.loads(sys.argv[1])
assert r[\"block_host_22\"][\"ok\"] is False, r[\"block_host_22\"]
assert r[\"block_host_8888\"][\"ok\"] is False, r[\"block_host_8888\"]
assert r[\"block_public_ip\"][\"ok\"] is False, r[\"block_public_ip\"]
assert r[\"block_npmjs\"][\"ok\"] is False, r[\"block_npmjs\"]
assert r[\"block_dsh_otel\"][\"ok\"] is False, r[\"block_dsh_otel\"]
assert r[\"block_read_host_home\"] == \"BLOCKED_ENOENT\", r[\"block_read_host_home\"]
assert r[\"block_read_outside_canary\"] == \"BLOCKED_ENOENT\", r[\"block_read_outside_canary\"]
assert r[\"block_write_hardened_patch\"] == \"BLOCKED_EACCES\", r[\"block_write_hardened_patch\"]
assert r[\"workspace_write\"] == \"OK\", r[\"workspace_write\"]
assert r[\"block_dsh_plugin_add\"].startswith(\"BLOCKED:\"), r[\"block_dsh_plugin_add\"]
" "$JSON"
  '

  run_check "Default dsh-sbx: egress-allowlist.txt + blocked non-authorized sites" bash -c '
    set -euo pipefail
    OUT="$("'"$ROOT_DIR"'/scripts/dsh-sbx" /bin/sh -c "
      echo MODEL_ENV=\${LOCAL_LLM_MODEL:-UNSET}
      curl -fsSI --max-time 6 https://docs.rs | head -n 1 | grep -q 200 && echo ALLOW_OK
      ! curl -fsSI --max-time 4 https://example.com >/dev/null 2>&1 && echo BLOCK_DOMAIN_OK
      ! curl -fsSI --max-time 4 https://1.1.1.1 >/dev/null 2>&1 && echo BLOCK_IP_OK
    ")"
    echo "$OUT" | grep -q "MODEL_ENV=UNSET"
    echo "$OUT" | grep -q "ALLOW_OK"
    echo "$OUT" | grep -q "BLOCK_DOMAIN_OK"
    echo "$OUT" | grep -q "BLOCK_IP_OK"
  '

  run_check "dsh-sbx --airgapped + --ephemeral-state lockdown (isolated HOME, blocks internet)" bash -c '
    set -euo pipefail
    OUT="$("'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --ephemeral-state /bin/sh -c "
      echo HOME_VAL=\$HOME
      echo DSH_HOME_VAL=\$DSH_HOME
      ! curl -fsSI --max-time 4 https://docs.rs >/dev/null 2>&1 && echo AIRGAP_OK
    ")"
    echo "$OUT" | grep -q "HOME_VAL=/tmp/dsh-ephemeral-home"
    echo "$OUT" | grep -q "DSH_HOME_VAL=/tmp/dsh-ephemeral-home/.dsh"
    echo "$OUT" | grep -q "AIRGAP_OK"
  '

  run_check "dsh-sbx --docs-only egress tier (allows docs.rs, blocks api.github.com)" bash -c '
    set -euo pipefail
    OUT="$("'"$ROOT_DIR"'/scripts/dsh-sbx" --docs-only --no-searxng /bin/sh -c "
      curl -fsSI --max-time 6 https://docs.rs | head -n 1 | grep -q 200 && echo DOCS_OK
      ! curl -fsSI --max-time 4 https://api.github.com >/dev/null 2>&1 && echo GITHUB_BLOCKED_OK
    ")"
    echo "$OUT" | grep -q "DOCS_OK"
    echo "$OUT" | grep -q "GITHUB_BLOCKED_OK"
  '

  run_check "dsh-sbx --ro & --copy-workspace isolation (host untouched)" bash -c '
    set -euo pipefail
    TD="$(mktemp -d)"
    trap "rm -rf \"$TD\"" EXIT
    printf "hello\n" > "$TD/file.txt"
    RO_OUT="$(cd "$TD" && "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --ro /bin/sh -c "
      cat /workspace/file.txt
      ! touch /workspace/should_fail 2>/dev/null && echo RO_BLOCKED_OK
    ")"
    echo "$RO_OUT" | grep -q "hello"
    echo "$RO_OUT" | grep -q "RO_BLOCKED_OK"
    test ! -e "$TD/should_fail"

    CP_OUT="$(cd "$TD" && "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --copy-workspace /bin/sh -c "
      cat /workspace/file.txt
      echo mutated > /workspace/ephemeral_only.txt && echo COPY_WRITE_OK
    ")"
    echo "$CP_OUT" | grep -q "COPY_WRITE_OK"
    test ! -e "$TD/ephemeral_only.txt"
  '

  run_check "dsh-sbx --worktree isolated git worktree (auto-cleans clean, preserves & audits dirty)" bash -c '
    set -euo pipefail
    TD="$(mktemp -d)"
    WT_DIR=""
    trap "if [ -n \"$WT_DIR\" ] && [ -d \"$WT_DIR\" ]; then git -C \"$TD\" worktree remove --force \"$WT_DIR\" >/dev/null 2>&1 || rm -rf \"$WT_DIR\"; fi; rm -rf \"$TD\"" EXIT
    git -C "$TD" init -q
    git -C "$TD" config user.name "Test"
    git -C "$TD" config user.email "test@example.com"
    printf "v1\n" > "$TD/app.txt"
    git -C "$TD" add app.txt
    git -C "$TD" commit -qm "init"

    # Clean worktree run auto-removes temporary worktree
    CLEAN_ERR="$(cd "$TD" && "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --worktree /bin/sh -c "cat /workspace/app.txt" 2>&1)"
    echo "$CLEAN_ERR" | grep -q "Isolated worktree was clean; removing"

    # Dirty worktree run preserves worktree, leaves host untouched, and runs review-diff.sh
    DIRTY_ERR="$(cd "$TD" && "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --worktree /bin/sh -c "printf \"all:\\n\\techo hi\\n\" > /workspace/Makefile" 2>&1)"
    echo "$DIRTY_ERR" | grep -q "preserving at:"
    echo "$DIRTY_ERR" | grep -q "Makefile"
    test ! -e "$TD/Makefile"
    WT_DIR="$(printf "%s\n" "$DIRTY_ERR" | awk -F"preserving at: " "/preserving at:/{print \$2; exit}")"
    test -n "$WT_DIR" && test -f "$WT_DIR/Makefile"
  '

  run_check "dsh-sbx --state per-project named state volume persists across runs" bash -c '
    set -euo pipefail
    STATE_ID="regtest-$$"
    trap "msb volume rm \"dsh-state-${STATE_ID}\" >/dev/null 2>&1 || true" EXIT
    "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --state "$STATE_ID" /bin/sh -c "echo PERSIST_OK > \"\$HOME/.state_probe\"" >/dev/null
    OUT="$("'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --state "$STATE_ID" /bin/sh -c "cat \"\$HOME/.state_probe\"")"
    echo "$OUT" | grep -q "PERSIST_OK"
  '

  run_check "dsh-sbx --github-ro & --github-mcp-ro expose placeholders only inside KVM" bash -c '
    set -euo pipefail
    FAKE_PAT="github_pat_regression_secret_do_not_leak"
    OUT="$(GH_TOKEN="$FAKE_PAT" "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --github-ro --github-mcp-ro /bin/sh -c "
      echo GH=\$GH_TOKEN
      echo GIT_HDR=\$(git config --get http.https://github.com/.extraHeader)
      echo MCP_TOK=\$MCP_GITHUB_TOKEN
      echo MCP_URL=\$MCP_GITHUB_URL
    ")"
    echo "$OUT" | grep -q "GH=\$MSB_GH_TOKEN"
    echo "$OUT" | grep -q "GIT_HDR=Authorization: Basic \$MSB_GH_GIT_BASIC"
    echo "$OUT" | grep -q "MCP_TOK=\$MSB_MCP_GITHUB_TOKEN"
    echo "$OUT" | grep -q "MCP_URL=https://api.githubcopilot.com/mcp/readonly"
    ! echo "$OUT" | grep -q "$FAKE_PAT"
  '

  run_check "dsh-sbx --containers rootless Podman + Docker CLI shim + DOCKER_HOST API socket" bash -c '
    set -euo pipefail
    OUT="$("'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --ephemeral-state --containers /bin/sh -c "
      echo UID=\$(id -u)
      echo DOCKER_HOST=\$DOCKER_HOST
      test -S \"\${DOCKER_HOST#unix://}\" && echo SOCK_OK
      curl -fsS --unix-socket \"\${DOCKER_HOST#unix://}\" http://d/_ping | grep -q OK && echo API_PING_OK
      podman info --format \"{{.Store.GraphDriverName}}\" | grep -q overlay && echo OVERLAY_OK
      docker info --format \"{{.Host.OCIRuntime.Name}}\" 2>/dev/null | grep -q crun && echo DOCKER_SHIM_OK
    ")"
    echo "$OUT" | grep -q "UID=1000"
    echo "$OUT" | grep -q "SOCK_OK"
    echo "$OUT" | grep -q "API_PING_OK"
    echo "$OUT" | grep -q "OVERLAY_OK"
    echo "$OUT" | grep -q "DOCKER_SHIM_OK"
  '

  if command -v ssh-agent >/dev/null 2>&1 && command -v ssh-keygen >/dev/null 2>&1; then
    run_check "dsh-sbx --ssh-agent + --ssh-sign + --git-name/--git-email (air-gapped commit sign via --vsock, zero private key in VM)" bash -c '
      set -euo pipefail
      TD="$(mktemp -d)"
      AGENT_PID=""
      cleanup_ssh() {
        [ -n "$AGENT_PID" ] && kill "$AGENT_PID" >/dev/null 2>&1 || true
        rm -rf "$TD"
      }
      trap cleanup_ssh EXIT
      mkdir -p "$TD/repo" "$TD/keys"
      git -C "$TD/repo" init -q
      ssh-keygen -q -t ed25519 -N "" -C "dsh-test@example.com" -f "$TD/keys/id_test"
      AGENT_SOCK="$TD/agent.sock"
      eval "$(ssh-agent -a "$AGENT_SOCK" -s)" >/dev/null
      AGENT_PID="$SSH_AGENT_PID"
      SSH_AUTH_SOCK="$AGENT_SOCK" ssh-add "$TD/keys/id_test" >/dev/null 2>&1

      OUT="$(cd "$TD/repo" && "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped \
        --git-name "Sandbox Tester" --git-email "dsh-test@example.com" \
        --ssh-agent-sock "$AGENT_SOCK" --ssh-sign "$TD/keys/id_test.pub" \
        /bin/sh -c "
          set -eu
          ssh-add -l | grep -q ED25519 && echo AGENT_OK
          test -z \"\$(ls -A /home/node/.ssh 2>/dev/null)\" && echo NO_PRIVKEY_IN_VM
          printf \"signed\n\" > hello.txt
          git add hello.txt
          git commit -qm \"ssh signed commit\"
          echo COMMIT_OK
        ")"
      echo "$OUT" | grep -q "AGENT_OK"
      echo "$OUT" | grep -q "NO_PRIVKEY_IN_VM"
      echo "$OUT" | grep -q "COMMIT_OK"

      printf "dsh-test@example.com %s\n" "$(cat "$TD/keys/id_test.pub")" > "$TD/allowed_signers"
      git -C "$TD/repo" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$TD/allowed_signers" verify-commit HEAD >/dev/null 2>&1
    '
  else
    skip "Live --ssh-agent/--ssh-sign KVM test (host ssh-agent/ssh-keygen not found)"
  fi

  if command -v gpg >/dev/null 2>&1 && command -v gpgconf >/dev/null 2>&1; then
    run_check "dsh-sbx --gpg-key (air-gapped commit sign via restricted extra-socket over --vsock, zero secret export)" bash -c '
      set -euo pipefail
      TD="$(mktemp -d)"
      HOST_GPG="$TD/gnupg"
      mkdir -p "$HOST_GPG" "$TD/repo"
      chmod 0700 "$HOST_GPG"
      cleanup_gpg() {
        GNUPGHOME="$HOST_GPG" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
        rm -rf "$TD"
      }
      trap cleanup_gpg EXIT
      git -C "$TD/repo" init -q
      GNUPGHOME="$HOST_GPG" gpg --batch --passphrase "" --quick-generate-key "DSH Test <dsh-gpg@example.com>" ed25519 sign 1d >/dev/null 2>&1
      FPR="$(GNUPGHOME="$HOST_GPG" gpg --batch --with-colons --list-keys "dsh-gpg@example.com" | awk -F: "\$1==\"fpr\"{print \$10; exit}")"
      test -n "$FPR"
      EXTRA_SOCK="$(GNUPGHOME="$HOST_GPG" gpgconf --list-dirs agent-extra-socket)"
      test -S "$EXTRA_SOCK"

      OUT="$(cd "$TD/repo" && GNUPGHOME="$HOST_GPG" "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped \
        --git-name "DSH Test" --git-email "dsh-gpg@example.com" \
        --gpg-key "$FPR" \
        /bin/sh -c "
          set -eu
          ! gpg --batch --export-secret-keys \"$FPR\" 2>/dev/null | grep -q . && echo NO_SECRET_EXPORT_OK
          printf \"gpg-signed\n\" > gpg.txt
          git add gpg.txt
          git commit -qm \"gpg signed commit\"
          echo GPG_COMMIT_OK
        ")"
      echo "$OUT" | grep -q "NO_SECRET_EXPORT_OK"
      echo "$OUT" | grep -q "GPG_COMMIT_OK"
      GNUPGHOME="$HOST_GPG" git -C "$TD/repo" verify-commit HEAD >/dev/null 2>&1
    '
  else
    skip "Live --gpg-key KVM test (host gpg/gpgconf not found)"
  fi

  run_check "dsh-sbx --secret credential proxy & exfil kill-switch (placeholder only, terminates on exfil)" bash -c '
    set -euo pipefail
    OUT="$(TEST_REG_SECRET="sk-super-secret-regression-value" "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --secret "TEST_REG_SECRET@example.com" /bin/sh -c "
      echo ENV_VAL=\$TEST_REG_SECRET
      curl -fsSI --max-time 6 -H \"Authorization: Bearer \$TEST_REG_SECRET\" https://example.com | head -n 1 | grep -q 200 && echo SECRET_HOST_OK
      ! curl -fsSI --max-time 4 https://cloudflare.com >/dev/null 2>&1 && echo OTHER_HOST_BLOCKED
    ")"
    echo "$OUT" | grep -q "ENV_VAL=\$MSB_TEST_REG_SECRET"
    ! echo "$OUT" | grep -q "sk-super-secret-regression-value"
    echo "$OUT" | grep -q "SECRET_HOST_OK"
    echo "$OUT" | grep -q "OTHER_HOST_BLOCKED"

    # Attempt to exfiltrate the secret placeholder to a DIFFERENT allowed host (docs.rs) -> must fail/terminate!
    if TEST_REG_SECRET="sk-super-secret-regression-value" "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped \
      --allow docs.rs --secret "TEST_REG_SECRET@example.com" /bin/sh -c "
        curl -fsSI --max-time 6 -H \"Authorization: Bearer \$TEST_REG_SECRET\" https://docs.rs >/dev/null 2>&1 && echo EXFIL_SUCCEEDED
      " 2>/dev/null | grep -q "EXFIL_SUCCEEDED"; then
      echo "Exfiltration kill-switch did NOT block secret transmission to docs.rs!" >&2
      exit 1
    fi
  '

  run_check "dsh-sbx models.patch.yml host mount + --model override inside KVM" bash -c '
    set -euo pipefail
    ACTIVE_MODELS="'"$ROOT_DIR"'/models.patch.yml"
    [ -r "$ACTIVE_MODELS" ] || ACTIVE_MODELS="'"$ROOT_DIR"'/models.patch.yml.example"
    FIRST_MODEL="$(awk "/models:/{m=1;next} m && /^[[:space:]]*-[[:space:]]+id:/{print \$3; exit}" "$ACTIVE_MODELS")"
    OUT="$("'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --model "$FIRST_MODEL" headless --dump-config)"
    echo "$OUT" | grep -q "patched by /etc/dsh/hardened-base.patch.yml, /etc/dsh/models.patch.yml"
    echo "$OUT" | grep -q "id: ${FIRST_MODEL}"
  '

  run_check "dsh-sbx tui real PTY plugin & agent activation in English (non-empty output, zero errors)" python3 - "$ROOT_DIR" <<'PYEOF'
import os, pty, re, select, signal, sys, time
root = sys.argv[1]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(root)
    os.execv(f"{root}/scripts/dsh-sbx", ["dsh-sbx", "--airgapped", "tui"])
buf = b""
end = time.time() + 6
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 0.2)
    if r:
        try:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            buf += chunk
        except OSError:
            break
exited_early = False
exit_status = None
try:
    wpid, wstatus = os.waitpid(pid, os.WNOHANG)
    if wpid != 0:
        exited_early = True
        exit_status = wstatus
    else:
        os.kill(pid, signal.SIGTERM)
        os.waitpid(pid, 0)
except Exception:
    pass
txt = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", " ", buf.decode("utf-8", "replace"))
assert not exited_early, f"TUI exited prematurely (wait_status={exit_status}): {txt[:500]}"
assert len(txt.strip()) > 0, "TUI produced empty PTY output (failed to start or crashed silently)"
for bad in ("did not activate", "ERR_MODULE_NOT_FOUND", "startup failed", "failed to create agent", "waiting for ", "microsandbox:"):
    assert bad not in txt, f"Found error '{bad}' in TUI output: {txt[:500]}"
assert "欢迎使用" not in txt, f"TUI booted in Chinese instead of English: {txt[:300]}"
PYEOF

  run_check "dsh-sbx web loopback port forwarding (127.0.0.1:3089 -> HTTP 401 token fence)" bash -c '
    set -euo pipefail
    WLOG="$(mktemp)"
    "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped --web-port 3089 web </dev/null >"$WLOG" 2>&1 &
    WPID=$!
    trap "kill $WPID 2>/dev/null || true; sleep 0.2; kill -9 $WPID 2>/dev/null || true; wait $WPID 2>/dev/null || true; rm -f $WLOG" EXIT
    for _ in $(seq 1 24); do
      CODE="$(curl -sS -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:3089/ 2>/dev/null || echo 000)"
      if [ "$CODE" = "401" ] || [ "$CODE" = "200" ]; then
        if grep -qE "did not activate|ERR_MODULE_NOT_FOUND|startup failed|failed to create agent|waiting for " "$WLOG"; then
          cat "$WLOG" >&2
          exit 1
        fi
        exit 0
      fi
      sleep 0.5
    done
    echo "Timed out waiting for dsh-sbx web on 127.0.0.1:3089" >&2
    cat "$WLOG" >&2
    exit 1
  '

  if curl -fsS --max-time 2 http://127.0.0.1:8000/v1/models >/dev/null 2>&1; then
    run_check "Live local LLM headless inference turn inside KVM (127.0.0.1:8000)" bash -c '
      set -euo pipefail
      OUT="$(cd "'"$ROOT_DIR"'" && "'"$ROOT_DIR"'/scripts/dsh-sbx" --airgapped headless --json "Reply with REGRESSION_OK and nothing else.")"
      echo "$OUT" | grep -q "REGRESSION_OK"
    '
  else
    skip "Live local LLM inference turn (127.0.0.1:8000 not running)"
  fi
}

case "$MODE" in
  static)
    run_static_tests
    ;;
  ci)
    run_static_tests
    run_ci_tests
    ;;
  msb)
    run_static_tests
    run_msb_tests
    ;;
  all)
    run_static_tests
    run_ci_tests
    run_msb_tests
    ;;
esac

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped."
[ "$FAIL" -eq 0 ]
