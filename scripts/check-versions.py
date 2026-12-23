#!/usr/bin/env python3
"""Single source of truth for cross-file version pin, skill and canary invariants.

Used by both `scripts/build.sh` (before building) and `scripts/test.sh` (Tier 1)
so the two gates cannot drift apart.
"""
import json
import pathlib
import re
import sys
import yaml


def main() -> int:
    if len(sys.argv) != 2:
        sys.stderr.write("Usage: check-versions.py <repo-root>\n")
        return 2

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
    expected_img = f"ghcr.io/mrusso99/dsh-sandbox:{dsh_v}"
    assert sbx.get("image") == expected_img, (
        f"Sandboxfile image '{sbx.get('image')}' != '{expected_img}'"
    )

    cli_pkg = json.loads((root / "deps/cli/package.json").read_text())
    assert cli_pkg["dependencies"]["@deepseek-ai/dsh"] == dsh_v, (
        "deps/cli/package.json DSH_VERSION mismatch"
    )
    assert cli_pkg["dependencies"]["@deepseek-ai/dsh-linear"] == dsh_v, (
        "deps/cli/package.json @deepseek-ai/dsh-linear must track DSH_VERSION"
    )

    tui_pkg = json.loads((root / "deps/dsh-tui/package.json").read_text())
    assert tui_pkg["dependencies"]["@deepseek-harness-tui/dsh-tui"] == tui_v, (
        "deps/dsh-tui/package.json DSH_TUI_VERSION mismatch"
    )

    cli_ws = yaml.safe_load((root / "deps/cli/pnpm-workspace.yaml").read_text())
    assert f"@deepseek-ai/dsh@{dsh_v}" in cli_ws.get("minimumReleaseAgeExclude", []), (
        "deps/cli/pnpm-workspace.yaml minimumReleaseAgeExclude is out of sync"
    )

    tui_ws = yaml.safe_load((root / "deps/dsh-tui/pnpm-workspace.yaml").read_text())
    assert f"@deepseek-harness-tui/dsh-tui@{tui_v}" in tui_ws.get("minimumReleaseAgeExclude", []), (
        "deps/dsh-tui/pnpm-workspace.yaml minimumReleaseAgeExclude is out of sync"
    )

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
            assert has_skill, (
                f"skills/{entry.name} is empty or missing SKILL.md — "
                "run: git submodule update --init --recursive"
            )

    canary_txt = (root / "scripts/canary.sh").read_text()
    assert not re.search(r"^\s*exec\s+msb\b", canary_txt, flags=re.MULTILINE), (
        "scripts/canary.sh must not exec msb (breaks EXIT trap cleanup)"
    )

    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError as exc:
        sys.stderr.write(f"version parity check failed: {exc}\n")
        sys.exit(1)
