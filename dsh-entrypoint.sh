#!/bin/sh
set -eu

# When started as guest UID 0 (e.g. `--containers` mode for rootless Podman, or accidental `--user 0`):
#   1. Apply rshared propagation and enable UID-1000 access to /dev/fuse and /dev/net/tun
#      for rootless Podman (`fuse-overlayfs` + `pasta`).
#   2. Permanently drop to unprivileged UID 1000:1000 via `su-exec` unless `DSH_ALLOW_ROOT=1`.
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
  fi
  if [ "${DSH_ALLOW_ROOT:-0}" != "1" ]; then
    unset DSH_MOUNT_RSHARED
    export HOME="${DSH_GUEST_HOME:-/home/node}"
    export USER="node"
    export LOGNAME="node"
    exec su-exec 1000:1000 /usr/local/bin/dsh-sandbox "$@"
  fi
fi

# Support isolated ephemeral state homes (e.g. `dsh-sbx --ephemeral-state`).
if [ -n "${DSH_GUEST_HOME:-}" ]; then
  export HOME="$DSH_GUEST_HOME"
  mkdir -p "$HOME" "$HOME/.dsh" "$HOME/.dsh-tui" "$HOME/.honcho" "$HOME/.kube"
fi

# Materialize lightweight symlinks from root-owned read-only /opt/dsh-profiles-seed
# into $DSH_HOME/profiles (keeps node_modules tamper-proof while letting DSH rewrite cordis.yml).
DSH_HOME="${DSH_HOME:-${HOME:-/home/node}/.dsh}"
export DSH_HOME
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
# so profile plugins (`dsh-tui`, `@honcho-ai/dsh-honcho`) resolve `@deepseek-ai/cordis`
# and `@deepseek-ai/schemastery` from the exact same instance as `/opt/dsh-cli`.
if [ -e "$PROFILES_DIR/node_modules" ] && [ ! -L "$PROFILES_DIR/node_modules" ]; then
  rm -rf "$PROFILES_DIR/node_modules"
fi
ln -sfn /opt/dsh-cli/node_modules "$PROFILES_DIR/node_modules"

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

# Layer base hardening patch + optional profile patch + optional host-mounted read-only models.patch.yml
run_dsh() {
  PROFILE="$1"
  PROFILE_PATCH="$2"
  shift 2
  if [ -n "$PROFILE_PATCH" ] && [ -r /etc/dsh/models.patch.yml ]; then
    exec dsh --profile "$PROFILE" \
      --patch /etc/dsh/hardened-base.patch.yml \
      --patch "$PROFILE_PATCH" \
      --patch /etc/dsh/models.patch.yml \
      "$@"
  elif [ -n "$PROFILE_PATCH" ]; then
    exec dsh --profile "$PROFILE" \
      --patch /etc/dsh/hardened-base.patch.yml \
      --patch "$PROFILE_PATCH" \
      "$@"
  elif [ -r /etc/dsh/models.patch.yml ]; then
    exec dsh --profile "$PROFILE" \
      --patch /etc/dsh/hardened-base.patch.yml \
      --patch /etc/dsh/models.patch.yml \
      "$@"
  else
    exec dsh --profile "$PROFILE" \
      --patch /etc/dsh/hardened-base.patch.yml \
      "$@"
  fi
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
    # DSH rejects wildcard `--host 0.0.0.0`. Pick the guest's concrete non-loopback IPv4
    # (preferring eth0 so host `-p 127.0.0.1:PORT:PORT` reaches the listener), falling back to 127.0.0.1.
    WEB_HOST="${DSH_WEB_HOST:-$(detect_web_host)}"
    run_dsh web \
      /etc/dsh/hardened-web.patch.yml \
      --no-open \
      --host "$WEB_HOST" \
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
