#!/bin/sh
set -eu

# Start the in-VM Docker daemon as guest root (`--containers` mode). The agent is later
# permanently dropped to UID 1000 and reaches the daemon over /var/run/docker.sock.
start_dockerd() {
  if ! command -v dockerd >/dev/null 2>&1; then
    echo "[dsh-sandbox] warning: dockerd not found; Docker daemon disabled" >&2
    return 0
  fi
  dockerd >/tmp/dockerd.log 2>&1 &
  DOCKERD_PID=$!
  DOCKERD_TRIES=0
  while ! docker -H unix:///var/run/docker.sock info >/dev/null 2>&1; do
    if ! kill -0 "$DOCKERD_PID" 2>/dev/null; then
      break
    fi
    DOCKERD_TRIES=$((DOCKERD_TRIES + 1))
    [ "$DOCKERD_TRIES" -ge 60 ] && break
    sleep 1
  done
  # Allow the UID-1000 agent to talk to dockerd (isolated VM: no other untrusted users).
  [ -S /var/run/docker.sock ] && chmod 0666 /var/run/docker.sock
  if ! docker -H unix:///var/run/docker.sock info >/dev/null 2>&1; then
    echo "[dsh-sandbox] warning: dockerd did not become ready (see /tmp/dockerd.log)" >&2
    tail -n 20 /tmp/dockerd.log >&2 2>/dev/null || true
  fi
}

# When started as guest UID 0 (e.g. `--containers` mode for Docker + rootless Podman, or accidental `--user 0`):
#   1. Apply rshared propagation and enable UID-1000 access to /dev/fuse and /dev/net/tun
#      for rootless Podman (`fuse-overlayfs` + `pasta`).
#   2. Start the in-VM Docker daemon when requested (`DSH_DOCKERD=1`).
#   3. Permanently drop to unprivileged UID 1000:1000 via `su-exec` unless `DSH_ALLOW_ROOT=1`.
if [ "$(id -u)" -eq 0 ]; then
  if [ "${DSH_MOUNT_RSHARED:-0}" = "1" ]; then
    if ! mount --make-rshared /; then
      echo "[dsh-sandbox] warning: mount --make-rshared / failed" >&2
    fi
    [ -c /dev/fuse ] && chmod 0666 /dev/fuse
    [ -c /dev/net/tun ] && chmod 0666 /dev/net/tun
    mkdir -p /tmp/run-1000
    chown 1000:1000 /tmp/run-1000
    chmod 0700 /tmp/run-1000
    export XDG_RUNTIME_DIR="/tmp/run-1000"
    export DSH_CONTAINERS_READY=1
  fi
  if [ "${DSH_DOCKERD:-0}" = "1" ]; then
    if [ -n "${DSH_REGISTRY_MIRROR:-}" ]; then
      mkdir -p /etc/docker
      cat > /etc/docker/daemon.json <<DOCKEREOF
{
  "registry-mirrors": ["http://${DSH_REGISTRY_MIRROR}"],
  "insecure-registries": ["${DSH_REGISTRY_MIRROR}"]
}
DOCKEREOF
    fi
    start_dockerd
  fi
  if [ "${DSH_ALLOW_ROOT:-0}" != "1" ]; then
    unset DSH_MOUNT_RSHARED DSH_DOCKERD
    export HOME="${DSH_GUEST_HOME:-/home/node}"
    export USER="node"
    export LOGNAME="node"
    exec su-exec 1000:1000 /usr/local/bin/dsh-sandbox "$@"
  fi
fi

# Support isolated ephemeral or per-project state homes (`--ephemeral-state`, `--state <name>`).
if [ -n "${DSH_GUEST_HOME:-}" ]; then
  export HOME="$DSH_GUEST_HOME"
  export XDG_DATA_HOME="$HOME/.local/share"
  export XDG_CONFIG_HOME="$HOME/.config"
  mkdir -p "$HOME" "$HOME/.dsh" "$HOME/.dsh-tui" "$HOME/.kube" "$HOME/.local/share/containers" "$HOME/.config/containers"
fi

# Ephemeral workspace copy mode (`dsh-sbx --copy-workspace`): host dir is mounted `:ro`,
# copied once into UID-1000-owned ephemeral `/workspace` so the host stays 100% untouched.
if [ -n "${DSH_COPY_WORKSPACE_FROM:-}" ] && [ -d "${DSH_COPY_WORKSPACE_FROM}" ]; then
  cp -a "${DSH_COPY_WORKSPACE_FROM}/." /workspace/
  unset DSH_COPY_WORKSPACE_FROM
fi

# Opt-in host-side pull-through OCI registry cache (`dsh-sbx --registry-mirror`).
if [ -n "${DSH_REGISTRY_MIRROR:-}" ]; then
  MIRROR_CONF="${XDG_RUNTIME_DIR:-/tmp}/dsh-registries.conf"
  cat > "$MIRROR_CONF" <<REGEOF
unqualified-search-registries = ["docker.io"]

[[registry]]
prefix = "docker.io"
location = "registry-1.docker.io"

[[registry.mirror]]
location = "${DSH_REGISTRY_MIRROR}"
insecure = true
REGEOF
  export CONTAINERS_REGISTRIES_CONF="$MIRROR_CONF"
fi

# In `--containers` mode, start rootless Podman's API socket (kept available for Podman
# SDK users) and point `docker` CLI / compose / Testcontainers / Docker SDKs at the in-VM
# Docker daemon started by the root boot phase (`/var/run/docker.sock`).
if [ "${DSH_CONTAINERS_READY:-0}" = "1" ]; then
  unset DSH_CONTAINERS_READY CONTAINER_HOST
  PODMAN_RUN_DIR="${XDG_RUNTIME_DIR:-/tmp/run-1000}/podman"
  PODMAN_SOCK="${PODMAN_RUN_DIR}/podman.sock"
  if command -v podman >/dev/null 2>&1 && [ ! -S "$PODMAN_SOCK" ]; then
    mkdir -p "$PODMAN_RUN_DIR"
    chmod 0700 "$PODMAN_RUN_DIR"
    podman system service --time=0 "unix://${PODMAN_SOCK}" >/dev/null 2>&1 &
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      [ -S "$PODMAN_SOCK" ] && break
      sleep 0.05 2>/dev/null || sleep 1
    done
  fi
  export DOCKER_HOST="unix:///var/run/docker.sock"
fi

# Append a Git config entry purely via GIT_CONFIG_* env vars (never touches /workspace/.git/config).
add_git_cfg() {
  _k="$1"
  _v="$2"
  case "${GIT_CONFIG_COUNT:-0}" in
    ''|*[!0-9]*) _idx=0 ;;
    *) _idx="${GIT_CONFIG_COUNT:-0}" ;;
  esac
  export "GIT_CONFIG_KEY_${_idx}=$_k"
  export "GIT_CONFIG_VALUE_${_idx}=$_v"
  export GIT_CONFIG_COUNT=$((_idx + 1))
}

# Wire host-proxied read-only GitHub Git smart-HTTP auth (`dsh-sbx --github-ro`).
# `$GH_GIT_BASIC` is strictly an `$MSB_GH_GIT_BASIC` placeholder inside the VM;
# microsandbox substitutes the real base64 credential only on HTTPS requests to github.com.
if [ -n "${GH_GIT_BASIC:-}" ]; then
  add_git_cfg "http.https://github.com/.extraHeader" "Authorization: Basic ${GH_GIT_BASIC}"
fi

# Bridge host SSH agent over microsandbox `--vsock` (`dsh-sbx --ssh-agent`).
# Private keys remain strictly on the host; guest only talks to the forwarded agent socket.
if [ -n "${DSH_SSH_AGENT_VSOCK_PORT:-}" ]; then
  SSH_RUN_DIR="${XDG_RUNTIME_DIR:-/tmp/dsh-run-1000}"
  mkdir -p "$SSH_RUN_DIR"
  chmod 0700 "$SSH_RUN_DIR"
  SSH_SOCK="${SSH_RUN_DIR}/ssh-agent.sock"
  rm -f "$SSH_SOCK"
  if command -v socat >/dev/null 2>&1; then
    socat "UNIX-LISTEN:${SSH_SOCK},fork,mode=600" "VSOCK-CONNECT:2:${DSH_SSH_AGENT_VSOCK_PORT}" >/dev/null 2>&1 &
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      [ -S "$SSH_SOCK" ] && break
      sleep 0.05 2>/dev/null || sleep 1
    done
  fi
  export SSH_AUTH_SOCK="$SSH_SOCK"
  unset DSH_SSH_AGENT_VSOCK_PORT
fi

# Optional read-only known_hosts file (`dsh-sbx --ssh-known-hosts <file>`).
if [ -r /tmp/dsh-ssh-known-hosts ]; then
  add_git_cfg "core.sshCommand" "ssh -o UserKnownHostsFile=/tmp/dsh-ssh-known-hosts -o GlobalKnownHostsFile=/dev/null"
fi

# Optional Git SSH commit/tag signing via forwarded host SSH agent (`dsh-sbx --ssh-sign <pub>`).
if [ -n "${DSH_SSH_SIGN_KEY:-}" ]; then
  add_git_cfg "gpg.format" "ssh"
  add_git_cfg "user.signingkey" "${DSH_SSH_SIGN_KEY}"
  add_git_cfg "commit.gpgsign" "true"
  add_git_cfg "tag.gpgsign" "true"
  unset DSH_SSH_SIGN_KEY
fi

# Bridge host GnuPG restricted `extra-socket` over microsandbox `--vsock` (`dsh-sbx --gpg-key <id>`).
# Zero private keys enter the VM; only the public key is imported and host pinentry approves signing.
if [ -n "${DSH_GPG_AGENT_VSOCK_PORT:-}" ]; then
  GPG_RUN_HOME="${XDG_RUNTIME_DIR:-/tmp/dsh-run-1000}/gnupg"
  mkdir -p "$GPG_RUN_HOME"
  chmod 0700 "$GPG_RUN_HOME"
  export GNUPGHOME="$GPG_RUN_HOME"
  printf 'no-autostart\nuse-agent\n' > "${GNUPGHOME}/gpg.conf"
  chmod 0600 "${GNUPGHOME}/gpg.conf"
  if [ -r /tmp/dsh-gpg-pubkey.gpg ] && command -v gpg >/dev/null 2>&1; then
    gpg --batch --quiet --import /tmp/dsh-gpg-pubkey.gpg >/dev/null 2>&1 || true
  fi
  if command -v gpgconf >/dev/null 2>&1 && command -v socat >/dev/null 2>&1; then
    GPG_SOCK="$(gpgconf --list-dirs agent-socket)"
    mkdir -p "$(dirname "$GPG_SOCK")"
    chmod 0700 "$(dirname "$GPG_SOCK")"
    rm -f "$GPG_SOCK"
    socat "UNIX-LISTEN:${GPG_SOCK},fork,mode=600" "VSOCK-CONNECT:2:${DSH_GPG_AGENT_VSOCK_PORT}" >/dev/null 2>&1 &
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      [ -S "$GPG_SOCK" ] && break
      sleep 0.05 2>/dev/null || sleep 1
    done
  fi
  if [ -n "${DSH_GPG_SIGN_KEY:-}" ]; then
    add_git_cfg "gpg.format" "openpgp"
    add_git_cfg "user.signingkey" "${DSH_GPG_SIGN_KEY}"
    add_git_cfg "commit.gpgsign" "true"
    add_git_cfg "tag.gpgsign" "true"
    unset DSH_GPG_SIGN_KEY
  fi
  unset DSH_GPG_AGENT_VSOCK_PORT
fi

# Materialize lightweight symlinks from root-owned read-only /opt/dsh-profiles-seed
# into $DSH_HOME/profiles (keeps node_modules tamper-proof while letting DSH rewrite cordis.yml).
DSH_HOME="${DSH_HOME:-${HOME:-/home/node}/.dsh}"
export DSH_HOME

# Expose image-baked skills at the user-dsh discovery root `<DSH_HOME>/skills` for every
# profile and for ephemeral-state homes (web presets own their `skill-filesystem` rows).
if [ ! -e "$DSH_HOME/skills" ] && [ -d /opt/dsh-skills ]; then
  mkdir -p "$DSH_HOME"
  ln -sfn /opt/dsh-skills "$DSH_HOME/skills"
fi

PROFILES_DIR="$DSH_HOME/profiles"
SEED_DIR="/opt/dsh-profiles-seed"

if [ -d "$SEED_DIR" ]; then
  mkdir -p "$PROFILES_DIR"
  for pdir in "$SEED_DIR"/*; do
    [ -d "$pdir" ] || continue
    pname="$(basename "$pdir")"
    [ "$pname" = "node_modules" ] && continue
    if [ ! -e "$PROFILES_DIR/$pname/package.json" ]; then
      mkdir -p "$PROFILES_DIR/$pname"
      for item in "$pdir"/* "$pdir"/.[!.]* "$pdir"/..?*; do
        [ -e "$item" ] || [ -L "$item" ] || continue
        iname="$(basename "$item")"
        if [ "$iname" = "cordis.yml" ]; then
          cp "$item" "$PROFILES_DIR/$pname/$iname"
          chmod 0644 "$PROFILES_DIR/$pname/$iname"
        else
          ln -sfn "$item" "$PROFILES_DIR/$pname/$iname"
        fi
      done
    fi
  done
fi

# Always enforce the shared read-only CLI `node_modules` symlink at `$PROFILES_DIR/node_modules`
# so profile plugins (`dsh-tui`) resolve `@deepseek-ai/cordis`
# and `@deepseek-ai/schemastery` from the exact same instance as `/opt/dsh-cli`.
if [ -e "$PROFILES_DIR/node_modules" ] && [ ! -L "$PROFILES_DIR/node_modules" ]; then
  rm -rf "$PROFILES_DIR/node_modules"
fi
ln -sfn /opt/dsh-cli/node_modules "$PROFILES_DIR/node_modules"

# Enable official DSH web bundles in the web profile: the Linear connector (package
# pinned by deps/cli) plus the shipped optional Connectors tab and Change requests &
# worktrees bundles. The web profile manifest is writable state, so merge entries
# idempotently instead of seeding a read-only profile. The Linear bundle's patch inserts
# the `linear` row and needs dsh-web-app's mcpManager.
LINEAR_VERSION="$(node -p "require('/opt/dsh-cli/node_modules/@deepseek-ai/dsh-linear/package.json').version" 2>/dev/null || true)"
node - "$PROFILES_DIR/web/package.json" "$LINEAR_VERSION" <<'NODE'
const fs = require('node:fs')
const path = require('node:path')
const [manifestPath, linearVersion] = process.argv.slice(2)
const linear = '@deepseek-ai/dsh-linear'
const shippedWebBundles = [
  '@deepseek-ai/dsh-client-ui-connectors',
  '@deepseek-ai/dsh-experimental-forge-bundle',
  '@deepseek-ai/dsh-experimental-session-search',
  '@deepseek-ai/dsh-timeline',
  '@deepseek-ai/dsh-session-auto-resume',
  '@deepseek-ai/dsh-experimental-terminal-bundle',
  '@deepseek-ai/dsh-experimental-inspector-profile',
  '@deepseek-ai/dsh-office-frame-forwarding-bundle',
].filter(name => fs.existsSync(`/opt/dsh-cli/node_modules/${name}/package.json`))
let manifest
let changed = false
if (fs.existsSync(manifestPath)) {
  try {
    manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'))
  } catch {
    console.error(`[dsh-sandbox] warning: cannot parse ${manifestPath}; web bundles not enabled`)
    process.exit(0)
  }
  if (manifest === null || typeof manifest !== 'object' || Array.isArray(manifest)) {
    console.error(`[dsh-sandbox] warning: ${manifestPath} is not a JSON object; web bundles not enabled`)
    process.exit(0)
  }
} else {
  manifest = {
    name: 'dsh-profile-web',
    private: true,
    dependencies: {},
    dsh: { profile: { bundles: ['@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app'] } },
  }
  changed = true
}
const dependencies = manifest.dependencies ?? {}
if (linearVersion !== '' && dependencies[linear] === undefined) {
  dependencies[linear] = linearVersion
  changed = true
}
manifest.dependencies = dependencies
const dsh = manifest.dsh ?? {}
const profile = dsh.profile ?? {}
const bundles = Array.isArray(profile.bundles)
  ? profile.bundles
  : ['@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app']
if (linearVersion !== '' && !bundles.includes(linear)) {
  bundles.push(linear)
  changed = true
}
for (const name of shippedWebBundles) {
  if (!bundles.includes(name)) {
    bundles.push(name)
    changed = true
  }
}
profile.bundles = bundles
dsh.profile = profile
manifest.dsh = dsh
if (changed) {
  try {
    fs.mkdirSync(path.dirname(manifestPath), { recursive: true })
    fs.writeFileSync(manifestPath, JSON.stringify(manifest, undefined, 2) + '\n', { mode: 0o644 })
  } catch (error) {
    console.error(`[dsh-sandbox] warning: cannot update ${manifestPath}: ${error.message}`)
  }
}
NODE

# Extract default provider/model from host-mounted /etc/dsh/models.patch.yml (`agent-default-model`)
# so editing defaults in models.patch.yml also applies to `tui` mode with zero image rebuilds.
extract_model_default() {
  KEY="$1"
  FILE="$2"
  awk -v key="$KEY" '
    /^[[:space:]]*-[[:space:]]+id:[[:space:]]*agent-default-model([[:space:]]|#|$)/ { in_block=1; next }
    in_block && /^[[:space:]]*-[[:space:]]+id:/ { exit }
    in_block && $0 ~ "^[[:space:]]*" key ":[[:space:]]*" {
      val=$0
      sub("^[[:space:]]*" key ":[[:space:]]*", "", val)
      sub(/[[:space:]]+#.*$/, "", val)
      if (val ~ /^!!js[[:space:]]+/) {
        if (match(val, /\|\|[[:space:]]*'\''[^'\'']+'\''/)) {
          val=substr(val, RSTART, RLENGTH)
          sub(/^\|\|[[:space:]]*'\''/, "", val)
          sub(/'\''$/, "", val)
        } else if (match(val, /\|\|[[:space:]]*"[^"]+"/)) {
          val=substr(val, RSTART, RLENGTH)
          sub(/^\|\|[[:space:]]*"/, "", val)
          sub(/"$/, "", val)
        } else {
          next
        }
      } else {
        gsub(/^["'\'']|["'\'']$/, "", val)
      }
      sub(/[[:space:]]+$/, "", val)
      if (length(val) > 0) { print val; exit }
    }
  ' "$FILE"
}

# Prefer eth0 (then eth*/en*) so nested container bridges (`podman0`) do not hijack `dsh web`.
detect_web_host() {
  if command -v ip >/dev/null 2>&1; then
    IP_ADDR="$(ip -4 -o addr show dev eth0 scope global 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1]; exit}}')"
    if [ -n "$IP_ADDR" ]; then
      printf '%s\n' "$IP_ADDR"
      return 0
    fi
    IP_ADDR="$(ip -4 -o addr show scope global 2>/dev/null | awk '$2 ~ /^(eth|en)/ {for(i=1;i<=NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1]; exit}}')"
    if [ -n "$IP_ADDR" ]; then
      printf '%s\n' "$IP_ADDR"
      return 0
    fi
  fi
  node -e "const os=require('os'),ifs=os.networkInterfaces(),rank=k=>k==='eth0'?0:/^(eth|en)/.test(k)?1:2,order=Object.keys(ifs).sort((a,b)=>rank(a)-rank(b));for(const k of order)for(const a of ifs[k]||[])if(a.family==='IPv4'&&!a.internal){console.log(a.address);process.exit(0)}console.log('127.0.0.1')"
}

# Layer base hardening patch + optional profile patch + optional host-mounted read-only
# models.patch.yml and mcp.patch.yml overlays.
run_dsh() {
  PROFILE="$1"
  PROFILE_PATCH="$2"
  shift 2
  PATCH_ARGS="--patch /etc/dsh/hardened-base.patch.yml"
  if [ -n "$PROFILE_PATCH" ]; then
    PATCH_ARGS="$PATCH_ARGS --patch $PROFILE_PATCH"
  fi
  if [ -r /etc/dsh/models.patch.yml ]; then
    PATCH_ARGS="$PATCH_ARGS --patch /etc/dsh/models.patch.yml"
  fi
  if [ -r /etc/dsh/mcp.patch.yml ]; then
    PATCH_ARGS="$PATCH_ARGS --patch /etc/dsh/mcp.patch.yml"
  fi
  # Only fixed internal /etc/dsh paths are split here.
  # shellcheck disable=SC2086
  exec dsh --profile "$PROFILE" $PATCH_ARGS "$@"
}

MODE="${1:-tui}"
if [ "$#" -gt 0 ]; then
  shift
fi

case "$MODE" in
  tui)
    if [ -r /etc/dsh/models.patch.yml ]; then
      if [ -z "${LOCAL_LLM_PROVIDER:-}" ]; then
        TUI_DEF_PROV="$(extract_model_default provider /etc/dsh/models.patch.yml || true)"
        [ -n "$TUI_DEF_PROV" ] && export DSH_TUI_DEFAULT_PROVIDER="$TUI_DEF_PROV"
      fi
      if [ -z "${LOCAL_LLM_MODEL:-}" ]; then
        TUI_DEF_MODEL="$(extract_model_default model /etc/dsh/models.patch.yml || true)"
        [ -n "$TUI_DEF_MODEL" ] && export DSH_TUI_DEFAULT_MODEL="$TUI_DEF_MODEL"
      fi
    fi
    run_dsh dsh-tui /etc/dsh/hardened-tui.patch.yml "$@"
    ;;
  web)
    for arg in "$@"; do
      case "$arg" in
        --) break ;;
        --dump-config|--help|-h)
          run_dsh web /etc/dsh/hardened-web.patch.yml "$@"
          ;;
      esac
    done
    WEB_PORT="${DSH_WEB_PORT:-3080}"
    # DSH rejects wildcard `--host 0.0.0.0` and derives OAuth callback URLs from its
    # bind origin. OAuth servers reject plain-HTTP redirect URIs on non-loopback hosts
    # (e.g. Linear's DCR returns invalid_redirect_uri), so bind DSH to loopback and put a
    # TCP ingress proxy on the guest's eth0 IPv4 where the host's `-p ...:PORT:PORT`
    # forward lands. The browser still sees http://127.0.0.1:<port>/ for both the app and
    # the OAuth callback.
    WEB_INGRESS_HOST="${DSH_WEB_HOST:-$(detect_web_host)}"
    WEB_BIND_HOST="$WEB_INGRESS_HOST"
    if [ "$WEB_INGRESS_HOST" != "127.0.0.1" ] && [ "$WEB_INGRESS_HOST" != "::1" ]; then
      if command -v socat >/dev/null 2>&1; then
        socat "TCP-LISTEN:${WEB_PORT},bind=${WEB_INGRESS_HOST},reuseaddr,fork" "TCP:127.0.0.1:${WEB_PORT}" \
          >/tmp/dsh-web-ingress.log 2>&1 &
        WEB_PROXY_PID=$!
        sleep 0.2
        if kill -0 "$WEB_PROXY_PID" 2>/dev/null; then
          WEB_BIND_HOST="127.0.0.1"
        else
          echo "[dsh-sandbox] warning: web ingress proxy failed; binding DSH directly to ${WEB_INGRESS_HOST}" >&2
        fi
      else
        echo "[dsh-sandbox] warning: socat not found; binding DSH directly to ${WEB_INGRESS_HOST}" >&2
      fi
    fi
    run_dsh web \
      /etc/dsh/hardened-web.patch.yml \
      --no-open \
      --host "$WEB_BIND_HOST" \
      --port "$WEB_PORT" \
      --public-url "http://127.0.0.1:${WEB_PORT}/" \
      --trusted-host "127.0.0.1:${WEB_PORT}" \
      --trusted-host "localhost:${WEB_PORT}" \
      "$@"
    ;;
  headless)
    run_dsh headless "" "$@"
    ;;
  acp)
    run_dsh acp "" "$@"
    ;;
  *)
    exec "$MODE" "$@"
    ;;
esac
