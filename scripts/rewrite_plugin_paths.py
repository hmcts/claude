#!/usr/bin/env python3
"""Rewrite shorthand paths in a plugin copy so they resolve after install.

Agents and skills in this repo refer to shared files by shorthand, for
example `context/cp-meta-arch.md` or `skills/review-checklist.md`. In this
repo that resolves under `.claude/`. In an installed plugin nothing tells
the agent where the plugin lives, so the path cannot be opened.

Claude Code replaces `${CLAUDE_PLUGIN_ROOT}` in a plugin's agent and skill
files with the plugin's install directory. This script puts that prefix in
front of each shorthand path, in the marketplace copy only. `.claude/` and
`plugin-draft/` keep the shorthand, so the mirror drift check still holds.

Usage:
    rewrite_plugin_paths.py <plugin-dir>             # add the prefix
    rewrite_plugin_paths.py <plugin-dir> --reverse   # back to shorthand
    rewrite_plugin_paths.py <plugin-dir> --check     # report, change nothing

Run --reverse on the marketplace copy before merging changes from this repo
into it, and run the plain form afterwards. Both are safe to repeat.

Exit code 0 means clean, 1 means --check found shorthand paths, 2 means the
script could not run.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

PREFIX = "${CLAUDE_PLUGIN_ROOT}/"

# Only files Claude Code substitutes the variable in. CLAUDE.md and README.md
# are read by people, or copied into a project, and keep the shorthand.
SCANNED_DIRS = ("agents", "skills", "commands")

# context/<name>.md, skills/<name>.md or skills/<name>/ ...
# The lookbehind skips paths that are already anchored somewhere else, such
# as `.claude/skills/x.md`, `docs/context/x.md` or `${CLAUDE_PLUGIN_ROOT}/...`.
SHORTHAND = re.compile(
    r"(?<![\w./}-])(?P<path>context/[\w-]+\.md|skills/[\w-]+(?:\.md|/))"
)
PREFIXED = re.compile(re.escape(PREFIX) + r"(?P<path>context/|skills/)")


def scanned_files(plugin: Path) -> list[Path]:
    return sorted(
        f for d in SCANNED_DIRS if (plugin / d).is_dir()
        for f in (plugin / d).rglob("*.md")
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("plugin_dir", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--reverse", action="store_true", help="restore the shorthand paths")
    mode.add_argument("--check", action="store_true", help="fail if shorthand paths remain")
    args = parser.parse_args()

    plugin = args.plugin_dir
    if not (plugin / ".claude-plugin" / "plugin.json").is_file():
        print(f"error: {plugin} is not a plugin directory (no .claude-plugin/plugin.json)", file=sys.stderr)
        return 2

    changed = 0
    remaining: list[str] = []
    missing: set[str] = set()

    def add_prefix(match: re.Match[str]) -> str:
        path = match.group("path")
        if not (plugin / path).exists():
            # Not a file this plugin ships, so leave the text alone.
            missing.add(path)
            return match.group(0)
        return PREFIX + path

    for file in scanned_files(plugin):
        text = file.read_text(encoding="utf-8")
        rel = file.relative_to(plugin)
        if args.reverse:
            new = PREFIXED.sub(lambda m: m.group("path"), text)
        elif args.check:
            for n, line in enumerate(text.splitlines(), 1):
                for m in SHORTHAND.finditer(line):
                    if (plugin / m.group("path")).exists():
                        remaining.append(f"{rel}:{n}: {m.group('path')}")
            continue
        else:
            new = SHORTHAND.sub(add_prefix, text)
        if new != text:
            file.write_text(new, encoding="utf-8")
            changed += 1
            print(f"rewrote {rel}")

    for path in sorted(missing):
        print(f"warning: {path} is not in the plugin, left as written", file=sys.stderr)

    if args.check:
        for line in remaining:
            print(line)
        if remaining:
            print(f"{len(remaining)} shorthand path(s) will not resolve in an installed plugin", file=sys.stderr)
            return 1
        print("no shorthand paths - all resolve from the plugin root")
        return 0

    print(f"{changed} file(s) changed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
