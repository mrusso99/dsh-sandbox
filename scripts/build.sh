#!/usr/bin/env bash
# Build the hardened Alpine DSH image and load it into microsandbox (`msb`).
# Engine: auto-detects `docker`, else `podman` (override with --engine or DSH_CONTAINER_ENGINE).
# Flags:
#   --no-cache         Pass `--no-cache` to force fresh Alpine OS security patches (`apk upgrade`).
#   --platform <p>     Target platform(s), e.g. linux/arm64 or linux/amd64,linux/arm64
#                      (default: this host's arch, auto-detected).
#   --push             Push the built image(s) to the registry named in IMAGE_TAG (required for multi-platform).
#   --engine <e>       Container engine: docker | podman (default: auto-detect).
#   -h, --help         Show this help.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

BUILD_FLAGS=()
PLATFORMS=""
PUSH=0
ENGINE="${DSH_CONTAINER_ENGINE:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-cache) BUILD_FLAGS+=(--no-cache); shift ;;
    --platform) [ "$#" -ge 2 ] || { echo "build.sh: --platform requires a value" >&2; exit 2; }; PLATFORMS="$2"; shift 2 ;;
    --platform=*) PLATFORMS="${1#*=}"; shift ;;
    --push) PUSH=1; shift ;;
    --engine) [ "$#" -ge 2 ] || { echo "build.sh: --engine requires docker|podman" >&2; exit 2; }; ENGINE="$2"; shift 2 ;;
    --engine=*) ENGINE="${1#*=}"; shift ;;
    -h|--help)
      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "build.sh: unknown option '$1' (expected --no-cache, --platform, --push, --engine or --help)" >&2
      exit 2 ;;
  esac
done

# Resolve the container engine: explicit choice wins, otherwise the first of docker/podman on PATH.
resolve_engine() {
  if [ -n "$ENGINE" ]; then
    case "$ENGINE" in
      docker|podman) ;;
      *) echo "build.sh: unsupported --engine '$ENGINE' (expected docker or podman)" >&2; exit 2 ;;
    esac
    command -v "$ENGINE" >/dev/null 2>&1 || { echo "build.sh: '$ENGINE' not found in PATH" >&2; exit 127; }
    return 0
  fi
  for candidate in docker podman; do
    if command -v "$candidate" >/dev/null 2>&1; then ENGINE="$candidate"; return 0; fi
  done
  echo "build.sh: neither 'docker' nor 'podman' found in PATH (install one, or pass --engine)" >&2
  exit 127
}

# Platform the local host can actually run, so we never `msb load` a foreign-arch image.
host_platform() {
  case "$(uname -m)" in
    x86_64|amd64) echo "linux/amd64" ;;
    aarch64|arm64) echo "linux/arm64" ;;
    *) echo "unknown" ;;
  esac
}

# Load pinned version tag from versions.env (exact SHA-512 deps live in deps/cli/pnpm-lock.yaml & deps/dsh-tui/pnpm-lock.yaml)
# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

# Pre-check cross-file version parity so we never build a tag that disagrees with Sandboxfile or deps/.
python3 - "$ROOT_DIR" "$DSH_VERSION" "$DSH_TUI_VERSION" <<'PYEOF'
import json, pathlib, sys, yaml

root = pathlib.Path(sys.argv[1])
dsh_ver, tui_ver = sys.argv[2], sys.argv[3]

sbx = yaml.safe_load((root / "Sandboxfile").read_text())
expected_img = f"ghcr.io/mrusso99/dsh-sandbox:{dsh_ver}"
assert sbx.get("image") == expected_img, f"Sandboxfile image '{sbx.get('image')}' != '{expected_img}'"

cli_pkg = json.loads((root / "deps/cli/package.json").read_text())
assert cli_pkg["dependencies"]["@deepseek-ai/dsh"] == dsh_ver, "deps/cli/package.json DSH_VERSION mismatch"

tui_pkg = json.loads((root / "deps/dsh-tui/package.json").read_text())
assert tui_pkg["dependencies"]["@deepseek-harness-tui/dsh-tui"] == tui_ver, "deps/dsh-tui/package.json DSH_TUI_VERSION mismatch"

skills_root = root / "skills"
if skills_root.is_dir():
    for entry in sorted(skills_root.iterdir()):
        if entry.name.startswith(".") or not entry.is_dir():
            continue
        has_skill = (
            (entry / "SKILL.md").is_file()
            or any((entry / "skills").glob("*/SKILL.md"))
            or any((entry / ".agents" / "skills").glob("*/SKILL.md"))
        )
        assert has_skill, f"skills/{entry.name} is empty or missing SKILL.md — run: git submodule update --init --recursive"
PYEOF

IMAGE_TAG="${IMAGE_TAG:-ghcr.io/mrusso99/dsh-sandbox:${DSH_VERSION}}"
MATERIALIZE="${MSB_MATERIALIZE:-all}"

# Multi-platform manifests cannot be `--load`ed into the local engine, so they must be pushed.
MULTI_ARCH=0
case "$PLATFORMS" in *,*) MULTI_ARCH=1 ;; esac
if [ "$MULTI_ARCH" -eq 1 ] && [ "$PUSH" -eq 0 ]; then
  echo "build.sh: multi-platform build (${PLATFORMS}) requires --push (a manifest list cannot be loaded into msb)" >&2
  exit 2
fi

resolve_engine

# Default to this host's own architecture, spelled as a linux/<arch> platform. Needed because
# `podman build` on macOS defaults to darwin/arm64 (unbuildable for this image) and because the
# foreign-arch guard below must be able to tell a native build from a cross build.
if [ -z "$PLATFORMS" ]; then
  HOST_PLATFORM="$(host_platform)"
  if [ "$HOST_PLATFORM" != "unknown" ]; then PLATFORMS="$HOST_PLATFORM"; fi
fi

# `${arr[@]+...}` keeps an empty array safe under `set -u` (bash 3.2 has no ${arr[@]:-} fallback).
PLATFORM_ARG=()
[ -n "$PLATFORMS" ] && PLATFORM_ARG=(--platform "$PLATFORMS")

echo "[build] Building hash-pinned multi-stage Alpine image ${IMAGE_TAG} with ${ENGINE} (DSH=${DSH_VERSION}, TUI=${DSH_TUI_VERSION}, platform=${PLATFORMS:-native})..."
if [ "$MULTI_ARCH" -eq 1 ]; then
  if [ "$ENGINE" = "podman" ]; then
    # podman has no `buildx`; `--manifest` records each platform into a local manifest list.
    "$ENGINE" manifest rm "${IMAGE_TAG}" >/dev/null 2>&1 || true
    "$ENGINE" build ${PLATFORM_ARG[@]+"${PLATFORM_ARG[@]}"} --manifest "${IMAGE_TAG}" ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} "${ROOT_DIR}"
    "$ENGINE" manifest push "${IMAGE_TAG}" "docker://${IMAGE_TAG}"
  else
    docker buildx build ${PLATFORM_ARG[@]+"${PLATFORM_ARG[@]}"} --push ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} -t "${IMAGE_TAG}" "${ROOT_DIR}"
  fi
  echo "[build] Done: pushed ${IMAGE_TAG} for ${PLATFORMS}."
  echo "        microsandbox resolves the matching platform when pulling that tag."
  exit 0
fi

"$ENGINE" build ${PLATFORM_ARG[@]+"${PLATFORM_ARG[@]}"} ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} -t "${IMAGE_TAG}" "${ROOT_DIR}"
if [ "$PUSH" -eq 1 ]; then
  "$ENGINE" push "${IMAGE_TAG}"
  echo "[build] Done: pushed ${IMAGE_TAG}."
  exit 0
fi
if [ -n "$PLATFORMS" ] && [ "$PLATFORMS" != "$(host_platform)" ]; then
  echo "[build] Built ${PLATFORMS} on a $(host_platform) host; skipping 'msb load' (cannot run a foreign-arch image)."
  exit 0
fi

export PATH="$HOME/.microsandbox/bin:$HOME/.local/bin:$PATH"

# `docker save` is always a docker-archive; podman needs the format spelled out.
SAVE_ARGS=()
[ "$ENGINE" = "podman" ] && SAVE_ARGS=(--format docker-archive)

if command -v msb >/dev/null 2>&1; then
  if msb load --help 2>&1 | grep -q -- '--materialize'; then
    echo "[build] Loading ${IMAGE_TAG} into microsandbox (--materialize ${MATERIALIZE})..."
    "$ENGINE" save ${SAVE_ARGS[@]+"${SAVE_ARGS[@]}"} "${IMAGE_TAG}" | msb load --materialize "${MATERIALIZE}" --tag "${IMAGE_TAG}"
  else
    echo "[build] Loading ${IMAGE_TAG} into microsandbox..."
    "$ENGINE" save ${SAVE_ARGS[@]+"${SAVE_ARGS[@]}"} "${IMAGE_TAG}" | msb load --tag "${IMAGE_TAG}"
  fi
  if msb --help 2>&1 | grep -qE '^\s+check\b'; then
    echo "[build] Validating Sandboxfile..."
    msb check sandboxfile "${ROOT_DIR}/Sandboxfile"
  fi
  echo "[build] Done."
else
  echo "[build] Note: 'msb' not found in PATH; skipped 'msb load'. Install microsandbox and run:"
  echo "        ${ENGINE} save ${SAVE_ARGS[*]:+${SAVE_ARGS[*]} }${IMAGE_TAG} | msb load --tag ${IMAGE_TAG}"
fi
