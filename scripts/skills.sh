#!/usr/bin/env bash
# Manage image-baked DSH skills under `skills/` (git submodules & local skills).
#
# Usage:
#   ./scripts/skills.sh list                      List all skills, pinned SHAs, and discovered SKILL.md names
#   ./scripts/skills.sh check                     Validate all skills (initialized, valid frontmatter, no collisions)
#   ./scripts/skills.sh add <https-url> [name]    Add a skill repo as a git submodule & validate SKILL.md (auto-rollback on error)
#   ./scripts/skills.sh remove <name>             Cleanly remove a skill submodule or local skill under skills/
#   ./scripts/skills.sh update [name]             Update one or all skill submodules to latest upstream commit & validate
#   ./scripts/skills.sh -h | --help               Show this help
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
SKILLS_DIR="${ROOT_DIR}/skills"

usage() {
  sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit 0
}

validate_name() {
  local name="$1"
  if [ -z "$name" ] || ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [ "$name" = "." ] || [ "$name" = ".." ]; then
    echo "skills.sh: invalid skill name '${name}' (expected [A-Za-z0-9][A-Za-z0-9._-]*)" >&2
    exit 2
  fi
}

check_skills_py() {
  python3 - "$SKILLS_DIR" "${1:-check}" <<'PYEOF'
import pathlib, re, sys

skills_dir = pathlib.Path(sys.argv[1])
mode = sys.argv[2]

if not skills_dir.is_dir():
    sys.stderr.write(f"skills.sh: missing directory: {skills_dir}\n")
    sys.exit(1)

def parse_frontmatter(path: pathlib.Path):
    txt = path.read_text(encoding="utf-8")
    lines = txt.splitlines()
    if not lines or lines[0].strip() != "---":
        return None, "missing opening YAML frontmatter '---'"
    end = None
    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            end = i
            break
    if end is None:
        return None, "missing closing YAML frontmatter '---'"
    fm = {}
    for line in lines[1:end]:
        m = re.match(r"^([A-Za-z0-9_-]+):\s*(.*)$", line)
        if m:
            k, v = m.group(1), m.group(2).strip().strip("'\"")
            fm[k] = v
    if not fm.get("name"):
        return None, "frontmatter missing required 'name:' field"
    if not re.match(r"^[a-z0-9]+(?:-[a-z0-9]+)*$", fm["name"]):
        return None, f"frontmatter 'name: {fm['name']}' is not valid kebab-case (DSH skips it silently)"
    if not fm.get("description"):
        return None, "frontmatter missing required 'description:' field"
    return fm, None

errors = []
seen_staged = {}
seen_names = {}
discovered = []

for entry in sorted(skills_dir.iterdir()):
    if entry.name.startswith("."):
        continue
    if entry.is_file():
        if entry.name == "README.md" or re.match(r"^README\..*\.md$", entry.name):
            continue
        if entry.suffix == ".md":
            fm, err = parse_frontmatter(entry)
            if err:
                errors.append(f"skills/{entry.name}: {err}")
            else:
                discovered.append((entry.name, entry.name, fm["name"], "flat"))
        continue
    if not entry.is_dir():
        continue

    candidates = []
    if (entry / "SKILL.md").is_file():
        candidates.append((entry.name, entry / "SKILL.md"))
    else:
        for sub_root in (entry / "skills", entry / ".agents" / "skills"):
            if sub_root.is_dir():
                for sub in sorted(sub_root.iterdir()):
                    if sub.is_dir() and (sub / "SKILL.md").is_file():
                        candidates.append((sub.name, sub / "SKILL.md"))

    if not candidates:
        errors.append(
            f"skills/{entry.name}: no SKILL.md found (expected root SKILL.md or skills/*/SKILL.md; "
            f"if submodule, run 'git submodule update --init --recursive')"
        )
        continue

    kind = "submodule" if (entry / ".git").exists() else "local"
    for staged_dir, skill_md in candidates:
        fm, err = parse_frontmatter(skill_md)
        if err:
            errors.append(f"{skill_md.relative_to(skills_dir.parent)}: {err}")
            continue
        sname = fm["name"]
        if sname in seen_staged:
            errors.append(
                f"duplicate staged directory '/opt/dsh-skills/{sname}' from "
                f"'{seen_staged[sname]}' and 'skills/{entry.name}'"
            )
        seen_staged[sname] = f"skills/{entry.name}"
        if sname in seen_names:
            errors.append(
                f"duplicate skill name '{sname}' in '{seen_names[sname]}' and '{skill_md.relative_to(skills_dir.parent)}'"
            )
        seen_names[sname] = str(skill_md.relative_to(skills_dir.parent))
        discovered.append((entry.name, sname, sname, kind))

if errors:
    for e in errors:
        sys.stderr.write(f"ERROR: {e}\n")
    sys.exit(1)

if mode == "list":
    if not discovered:
        print("No skills configured in skills/.")
    else:
        for src, staged, sname, kind in discovered:
            print(f"  {sname:<22} ({kind:<9})  skills/{src} -> /opt/dsh-skills/{staged}")
else:
    print(f"OK: {len(discovered)} skill(s) validated in skills/.")
PYEOF
}

is_submodule() {
  local rel="skills/$1"
  git -C "$ROOT_DIR" config --file .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null \
    | awk '{print $2}' | grep -Fxq "$rel"
}

cmd_list() {
  echo "Configured DSH skills:"
  check_skills_py list
  if [ -f "${ROOT_DIR}/.gitmodules" ]; then
    echo ""
    echo "Pinned git submodule commits:"
    git -C "$ROOT_DIR" submodule status -- skills | sed 's/^/  /'
  fi
}

cmd_check() {
  check_skills_py check
}

cmd_add() {
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "Usage: $0 add <https-git-url> [name]" >&2; exit 2; }
  local url="$1"
  local name="${2:-}"

  case "$url" in
    https://*) ;;
    *)
      echo "skills.sh: URL must use https:// (public CI checkout cannot use SSH/file URLs): ${url}" >&2
      exit 2 ;;
  esac

  if [ -z "$name" ]; then
    name="${url%/}"
    name="${name##*/}"
    name="${name%.git}"
  fi
  validate_name "$name"

  local rel="skills/${name}"
  if [ -e "${ROOT_DIR}/${rel}" ]; then
    echo "skills.sh: '${rel}' already exists" >&2
    exit 1
  fi

  echo "[skills] Adding submodule ${url} -> ${rel}..."
  git -C "$ROOT_DIR" submodule add -- "$url" "$rel"

  if ! check_skills_py check; then
    echo "[skills] Validation failed — rolling back ${rel}..." >&2
    git -C "$ROOT_DIR" submodule deinit -f -- "$rel" >/dev/null 2>&1 || true
    git -C "$ROOT_DIR" rm -f -- "$rel" >/dev/null 2>&1 || true
    rm -rf "${ROOT_DIR}/.git/modules/${rel}" "${ROOT_DIR}/${rel}"
    exit 1
  fi

  echo "[skills] Added ${rel}. Next steps:"
  echo "         ./scripts/test.sh --static"
  echo "         ./scripts/build.sh    # rebuild image to bake into /opt/dsh-skills"
}

cmd_remove() {
  [ "$#" -eq 1 ] || { echo "Usage: $0 remove <name>" >&2; exit 2; }
  local name="$1"
  validate_name "$name"
  local rel="skills/${name}"

  if [ ! -e "${ROOT_DIR}/${rel}" ] && ! is_submodule "$name"; then
    echo "skills.sh: '${rel}' does not exist" >&2
    exit 1
  fi

  if is_submodule "$name"; then
    echo "[skills] Removing submodule ${rel}..."
    git -C "$ROOT_DIR" submodule deinit -f -- "$rel"
    git -C "$ROOT_DIR" rm -f -- "$rel"
    rm -rf "${ROOT_DIR}/.git/modules/${rel}"
  else
    echo "[skills] Removing local skill ${rel}..."
    if git -C "$ROOT_DIR" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
      git -C "$ROOT_DIR" rm -rf -- "$rel"
    else
      rm -rf "${ROOT_DIR:?}/${rel}"
    fi
  fi

  check_skills_py check
  echo "[skills] Removed ${rel}. Rebuild with ./scripts/build.sh to update the image."
}

cmd_update() {
  [ "$#" -le 1 ] || { echo "Usage: $0 update [name]" >&2; exit 2; }
  if [ "$#" -eq 1 ]; then
    local name="$1"
    validate_name "$name"
    is_submodule "$name" || { echo "skills.sh: 'skills/${name}' is not a git submodule" >&2; exit 1; }
    git -C "$ROOT_DIR" submodule update --init --remote -- "skills/${name}"
  else
    git -C "$ROOT_DIR" submodule update --init --remote -- skills
  fi
  check_skills_py check
  git -C "$ROOT_DIR" submodule status -- skills
}

case "${1:-}" in
  ""|-h|--help) usage ;;
  list) shift; cmd_list "$@" ;;
  check) shift; cmd_check "$@" ;;
  add) shift; cmd_add "$@" ;;
  remove|rm) shift; cmd_remove "$@" ;;
  update) shift; cmd_update "$@" ;;
  *)
    echo "skills.sh: unknown command '$1' (expected list|check|add|remove|update)" >&2
    exit 2 ;;
esac
