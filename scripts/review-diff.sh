#!/usr/bin/env bash
# Persistence-vector diff review helper.
# Run on the host AFTER a sandboxed DSH session and BEFORE running git/make/npm/cargo/pytest on the host.
set -euo pipefail

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "review-diff: current directory is not inside a git work tree" >&2
  exit 2
fi

GIT_HOOKS_DIR="$(git rev-parse --git-path hooks)"
GIT_INFO_ATTRS="$(git rev-parse --git-path info/attributes)"

echo "=== 1. Working tree status (including untracked files & ignored files) ==="
git status --short -uall --ignored

echo ""
echo "=== 2. Diff summary ==="
git diff --stat

echo ""
echo "=== 3. High-risk host execution / persistence files touched (tracked, untracked, or ignored) ==="
HIGH_RISK_RE='(^|/)(Makefile|GNUmakefile|Justfile|Taskfile(\.ya?ml)?|package\.json|\.npmrc|\.yarnrc(\.ya?ml)?|pyproject\.toml|Cargo\.toml|build\.rs|conftest\.py|sitecustomize\.py|usercustomize\.py|\.direnv|\.envrc|\.bashrc|\.zshrc|AGENTS\.md|CLAUDE\.md|\.dsh|setup\.py|CMakeLists\.txt|Dockerfile|Containerfile|.*compose\.ya?ml|\.gitattributes|\.gitmodules|\.pre-commit-config\.ya?ml|mise\.toml|\.tool-versions)|(^|/)(\.vscode|\.github/workflows|\.cargo|\.husky|\.gemini|\.claude)/'
if git status --porcelain -uall --ignored | sed 's/^...//' | grep -iE "$HIGH_RISK_RE"; then
  echo "WARNING: Review the files above carefully before running host commands!"
else
  echo "OK: No high-risk persistence files modified in working tree."
fi

echo ""
echo "=== 4. Local .git/config inspection (check core.hooksPath / core.fsmonitor / core.sshCommand / filter.*) ==="
git config --local --list

echo ""
echo "=== 5. Non-sample hooks in ${GIT_HOOKS_DIR} (files & symlinks) ==="
if [ -d "$GIT_HOOKS_DIR" ]; then
  HOOKS_FOUND="$(find "$GIT_HOOKS_DIR" -maxdepth 1 \( -type f -o -type l \) ! -name '*.sample' -ls)"
  if [ -n "$HOOKS_FOUND" ]; then
    echo "WARNING: Non-sample git hooks detected:"
    printf '%s\n' "$HOOKS_FOUND"
  else
    echo "OK: No non-sample hooks present."
  fi
fi

if [ -f "$GIT_INFO_ATTRS" ] && grep -qvE '^[[:space:]]*(#|$)' "$GIT_INFO_ATTRS"; then
  echo ""
  echo "=== 6. Non-empty ${GIT_INFO_ATTRS} (check filter/diff/merge drivers) ==="
  grep -vE '^[[:space:]]*(#|$)' "$GIT_INFO_ATTRS"
fi
