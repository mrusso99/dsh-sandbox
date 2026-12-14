#!/usr/bin/env bash
# Build the hardened Alpine DSH image and load it into microsandbox (`msb`).
# Flags:
#   --no-cache    Pass `--no-cache` to `docker build` to force fresh Alpine OS security patches (`apk upgrade`).
#   -h, --help    Show this help.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

DOCKER_BUILD_FLAGS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-cache) DOCKER_BUILD_FLAGS+=(--no-cache); shift ;;
    -h|--help)
      sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "build.sh: unknown option '$1' (expected --no-cache or --help)" >&2
      exit 2 ;;
  esac
done

# Load pinned version tag from versions.env (exact SHA-512 deps live in deps/cli/pnpm-lock.yaml & deps/dsh-tui/pnpm-lock.yaml)
# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

# Pre-check cross-file version parity so we never build a tag that disagrees with Sandboxfile or deps/.
python3 - "$ROOT_DIR" "$DSH_VERSION" "$DSH_TUI_VERSION" "$DSH_HONCHO_VERSION" <<'PYEOF'
import json, pathlib, sys, yaml

root = pathlib.Path(sys.argv[1])
dsh_ver, tui_ver, honcho_ver = sys.argv[2], sys.argv[3], sys.argv[4]

sbx = yaml.safe_load((root / "Sandboxfile").read_text())
expected_img = f"ghcr.io/mrusso99/dsh-sandbox:{dsh_ver}"
assert sbx.get("image") == expected_img, f"Sandboxfile image '{sbx.get('image')}' != '{expected_img}'"

cli_pkg = json.loads((root / "deps/cli/package.json").read_text())
assert cli_pkg["dependencies"]["@deepseek-ai/dsh"] == dsh_ver, "deps/cli/package.json DSH_VERSION mismatch"
assert cli_pkg["dependencies"]["@honcho-ai/dsh-honcho"] == honcho_ver, "deps/cli/package.json DSH_HONCHO_VERSION mismatch"

tui_pkg = json.loads((root / "deps/dsh-tui/package.json").read_text())
assert tui_pkg["dependencies"]["@deepseek-harness-tui/dsh-tui"] == tui_ver, "deps/dsh-tui/package.json DSH_TUI_VERSION mismatch"
PYEOF

IMAGE_TAG="${IMAGE_TAG:-ghcr.io/mrusso99/dsh-sandbox:${DSH_VERSION}}"
MATERIALIZE="${MSB_MATERIALIZE:-all}"

echo "[build] Building hash-pinned multi-stage Alpine image ${IMAGE_TAG} (DSH=${DSH_VERSION}, TUI=${DSH_TUI_VERSION}, HONCHO=${DSH_HONCHO_VERSION})..."
docker build "${DOCKER_BUILD_FLAGS[@]}" -t "${IMAGE_TAG}" "${ROOT_DIR}"

export PATH="$HOME/.microsandbox/bin:$HOME/.local/bin:$PATH"

if command -v msb >/dev/null 2>&1; then
  if msb load --help 2>&1 | grep -q -- '--materialize'; then
    echo "[build] Loading ${IMAGE_TAG} into microsandbox (--materialize ${MATERIALIZE})..."
    docker save "${IMAGE_TAG}" | msb load --materialize "${MATERIALIZE}" --tag "${IMAGE_TAG}"
  else
    echo "[build] Loading ${IMAGE_TAG} into microsandbox..."
    docker save "${IMAGE_TAG}" | msb load --tag "${IMAGE_TAG}"
  fi
  if msb --help 2>&1 | grep -qE '^\s+check\b'; then
    echo "[build] Validating Sandboxfile..."
    msb check sandboxfile "${ROOT_DIR}/Sandboxfile"
  fi
  echo "[build] Done."
else
  echo "[build] Note: 'msb' not found in PATH; skipped 'msb load'. Install microsandbox and run:"
  echo "        docker save ${IMAGE_TAG} | msb load --tag ${IMAGE_TAG}"
fi
