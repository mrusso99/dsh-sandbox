# Image-Baked DSH Skills (`skills/`)

Skills placed in this directory are automatically baked read-only into `/opt/dsh-skills` at image build time and registered with DeepSeek Harness via `skill-filesystem` (`customSkillDirs: [/opt/dsh-skills]` in `hardened-base.patch.yml.example`).

## Supported Layouts

1. **Git submodule (recommended for upstream skills — commit-SHA pinned & Renovate-managed):**
   ```bash
   ./scripts/skills.sh add https://github.com/<owner>/<repo>.git [optional-name]
   ./scripts/skills.sh list
   ./scripts/skills.sh update [name]
   ./scripts/skills.sh remove <name>
   ```
   Both root-level (`<repo>/SKILL.md`) and nested multi-harness (`<repo>/skills/<name>/SKILL.md` or `.agents/skills/<name>/SKILL.md`) repos are detected automatically; VCS metadata, tests, evals, and JS lockfiles are stripped during the build stage.
2. **Local custom skill directory:** `skills/<my-skill>/SKILL.md` (with optional `references/`, `scripts/`, etc.).
3. **Flat Markdown skill:** `skills/<my-skill>.md` (with valid `name:` and `description:` YAML frontmatter).

## Cloning & Rebuilding

```bash
# On a fresh clone, initialize skill submodules before building locally:
git submodule update --init --recursive

# Rebuild and load into microsandbox:
./scripts/build.sh
```
