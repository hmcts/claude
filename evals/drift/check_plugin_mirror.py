#!/usr/bin/env python3
"""Check that plugin-draft/hmcts-sdlc-orchestrator still mirrors .claude/.

The plugin is a hand-maintained copy of the repo's agents, skills, context,
commands and hooks. A change made on one side only ships different behaviour
to plugin users than to repo users, silently. This check fails on:

  1. Mirror drift  - a file that differs, or exists on one side only. A hook
                     path may differ: `.claude/hooks/` in the repo is
                     `${CLAUDE_PLUGIN_ROOT}/hooks/` in the plugin.
  2. Hook wiring   - settings.example.json and the plugin's hooks.json wire
                     different scripts to different events or tools.
  3. Hook scripts  - a script that is not executable, or that nothing runs
                     (not wired to an event and not called by a command),
                     or a wired script that does not exist.

Exits 1 if any check fails; all violations are reported in one run.

Usage:
    python evals/drift/check_plugin_mirror.py
"""
from __future__ import annotations

import filecmp
import json
import os
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
REPO_SIDE = REPO / ".claude"
PLUGIN_SIDE = REPO / "plugin-draft" / "hmcts-sdlc-orchestrator"
MIRRORED_DIRS = ["agents", "skills", "context", "commands", "hooks"]

# Files that legitimately exist on one side only, relative to each side's root.
REPO_ONLY = {"hooks/README.md", "hooks/settings.example.json"}
PLUGIN_ONLY = {"hooks/hooks.json"}
IGNORED_NAMES = {".DS_Store"}

# The same hook script is addressed differently on each side.
REPO_HOOK_PATH = b".claude/hooks/"
PLUGIN_HOOK_PATH = b"${CLAUDE_PLUGIN_ROOT}/hooks/"

REPO_WIRING = REPO_SIDE / "hooks" / "settings.example.json"
PLUGIN_WIRING = PLUGIN_SIDE / "hooks" / "hooks.json"

errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


def rel_files(root: Path) -> set[str]:
    files = set()
    for d in MIRRORED_DIRS:
        base = root / d
        if not base.is_dir():
            fail(f"missing directory: {base.relative_to(REPO)}")
            continue
        for p in base.rglob("*"):
            if p.is_file() and p.name not in IGNORED_NAMES:
                files.add(p.relative_to(root).as_posix())
    return files


# ---------------------------------------------------------------------------
# Check 1 - mirror drift
# ---------------------------------------------------------------------------
def check_mirror() -> None:
    repo_files = rel_files(REPO_SIDE)
    plugin_files = rel_files(PLUGIN_SIDE)

    for f in sorted(repo_files - plugin_files - REPO_ONLY):
        fail(f"[mirror] only in .claude/: {f} (copy it to the plugin or add it to REPO_ONLY)")
    for f in sorted(plugin_files - repo_files - PLUGIN_ONLY):
        fail(f"[mirror] only in plugin-draft: {f} (copy it to .claude/ or add it to PLUGIN_ONLY)")
    for f in sorted(repo_files & plugin_files):
        if filecmp.cmp(REPO_SIDE / f, PLUGIN_SIDE / f, shallow=False):
            continue
        plugin_bytes = (PLUGIN_SIDE / f).read_bytes().replace(PLUGIN_HOOK_PATH, REPO_HOOK_PATH)
        if plugin_bytes != (REPO_SIDE / f).read_bytes():
            fail(f"[mirror] content differs: {f}")


# ---------------------------------------------------------------------------
# Check 2 - hook wiring parity
# ---------------------------------------------------------------------------
def wiring(path: Path) -> set[tuple[str, str, str]]:
    """Flatten a hooks config into (event, tool, script) triples."""
    try:
        hooks = json.loads(path.read_text())["hooks"]
    except (OSError, ValueError, KeyError) as exc:
        fail(f"[wiring] cannot read {path.relative_to(REPO)}: {exc}")
        return set()
    triples = set()
    for event, groups in hooks.items():
        for group in groups:
            tools = (group.get("matcher") or "*").split("|")
            for hook in group.get("hooks", []):
                script = Path(hook.get("command", "")).name
                triples.update((event, tool, script) for tool in tools)
    return triples


def fmt(triple: tuple[str, str, str]) -> str:
    event, tool, script = triple
    return f"{script} on {event}" + ("" if tool == "*" else f":{tool}")


def check_wiring() -> tuple[set[str], set[str]]:
    repo_wiring = wiring(REPO_WIRING)
    plugin_wiring = wiring(PLUGIN_WIRING)
    for t in sorted(repo_wiring - plugin_wiring):
        fail(f"[wiring] {fmt(t)} is wired in settings.example.json but not in plugin hooks.json")
    for t in sorted(plugin_wiring - repo_wiring):
        fail(f"[wiring] {fmt(t)} is wired in plugin hooks.json but not in settings.example.json")
    return {s for _, _, s in repo_wiring}, {s for _, _, s in plugin_wiring}


# ---------------------------------------------------------------------------
# Check 3 - hook scripts exist, are executable, and are wired
# ---------------------------------------------------------------------------
def called_by_commands(side: Path) -> set[str]:
    """Hook scripts that a slash command runs, such as record-gate.sh via /gate."""
    text = "".join(p.read_text(encoding="utf-8") for p in (side / "commands").rglob("*.md"))
    return {p.name for p in (side / "hooks").glob("*.sh") if f"hooks/{p.name}" in text}


def check_scripts(hooks_dir: Path, wired: set[str]) -> None:
    where = hooks_dir.relative_to(REPO)
    scripts = {p.name for p in hooks_dir.glob("*.sh")}
    called = called_by_commands(hooks_dir.parent)
    for name in sorted(wired - scripts):
        fail(f"[scripts] {where}: wired script {name} does not exist")
    for name in sorted(scripts - wired - called):
        fail(f"[scripts] {where}/{name} is not wired to any event or called by a command, so it never runs")
    for name in sorted(scripts):
        if not os.access(hooks_dir / name, os.X_OK):
            fail(f"[scripts] {where}/{name} is not executable (git update-index --chmod=+x)")


def main() -> int:
    check_mirror()
    repo_wired, plugin_wired = check_wiring()
    check_scripts(REPO_SIDE / "hooks", repo_wired)
    check_scripts(PLUGIN_SIDE / "hooks", plugin_wired)

    if errors:
        print(f"{len(errors)} drift violation(s):", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1
    print("plugin-draft mirrors .claude/ - no drift")
    return 0


if __name__ == "__main__":
    sys.exit(main())
