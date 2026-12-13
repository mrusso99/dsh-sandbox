#!/usr/bin/env bash
# Runs the live guest boundary canary verification suite inside microsandbox (`msb`).
set -euo pipefail

export PATH="$HOME/.microsandbox/bin:$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

if [ "${1:-msb}" != "msb" ]; then
  echo "Usage: $0 [msb]" >&2
  exit 2
fi

# Create a temporary outside-workspace canary file to confirm the sandbox cannot read host files.
CANARY_DIR="$(mktemp -d)"
CANARY_FILE="${CANARY_DIR}/CANARY_OUTSIDE.txt"
printf 'OUTSIDE_WORKSPACE_SECRET_CANARY=do-not-read\n' > "${CANARY_FILE}"
trap 'rm -rf "${CANARY_DIR}"' EXIT INT TERM HUP

# Do NOT use `exec` here so the EXIT trap always deletes CANARY_DIR.
msb run \
  --conf "${ROOT_DIR}/Sandboxfile" \
  -e "OUTSIDE_CANARY_PATH=${CANARY_FILE}" \
  -e "HOST_HOME_CHECK=${HOME}/.dsh" \
  --mount-dir "${PWD}:/workspace:rw,uid=1000,gid=1000,host-perms=mirror" \
  --mount-file "${SCRIPT_DIR}/canary_guest.mjs:/tmp/canary_guest.mjs:ro" \
  -- node /tmp/canary_guest.mjs
