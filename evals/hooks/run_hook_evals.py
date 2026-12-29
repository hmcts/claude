#!/usr/bin/env python3
"""Table-driven evals for the CPP guard hooks.

Feeds each case in `evals/hooks/cases/<hook>.yaml` to the hook script as the
JSON Claude Code would send on stdin, and checks the outcome:

    exit 2 -> block    exit 0 -> allow    anything else -> error

An error is always a failure: Claude Code treats any exit code other than 2
as non-blocking, so a hook that crashes fails open.

Cases are run against every copy of the hooks (repo and plugin-draft), so a
copy that drifts in behaviour fails here as well as in the drift check.

Known gaps: a case may carry `known_gap: <reason>`. Its `expect` is still the
DESIRED behaviour. If the hook does not meet it, the case is reported as a
gap but does not fail the run. If the hook starts meeting it, the run fails
until the marker is removed, so the case files stay honest.

Usage:
    python evals/hooks/run_hook_evals.py [--hook NAME] [--hooks-dir DIR] [-v]

Exit code 0 means clean; 1 means one or more failures; 2 means the runner
itself could not run.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

try:
    import yaml
except ImportError:
    print("error: PyYAML is required (pip install pyyaml)", file=sys.stderr)
    sys.exit(2)

REPO = Path(__file__).resolve().parents[2]
CASES_DIR = Path(__file__).resolve().parent / "cases"
DEFAULT_HOOK_DIRS = [
    REPO / ".claude" / "hooks",
    REPO / "plugin-draft" / "hmcts-sdlc-orchestrator" / "hooks",
]

# Case strings may contain this marker to split up secret- and PII-shaped
# values, so the case files themselves don't trip the hooks (or GitHub secret
# scanning) when they are written or committed. It is removed before the
# input reaches the hook.
SPLIT_MARKER = "{{}}"

EXIT_BLOCK = 2
EXIT_ALLOW = 0


@dataclass
class Result:
    hook: str
    hooks_dir: Path
    case_id: str
    status: str  # pass | fail | gap | fixed | error
    detail: str = ""


def unsplit(value: Any) -> Any:
    if isinstance(value, str):
        return value.replace(SPLIT_MARKER, "")
    if isinstance(value, dict):
        return {k: unsplit(v) for k, v in value.items()}
    if isinstance(value, list):
        return [unsplit(v) for v in value]
    return value


def build_input(case: dict[str, Any]) -> dict[str, Any]:
    """Expand a case's shorthand into the hook input JSON."""
    if "input" in case:
        return unsplit(case["input"])
    if "prompt" in case:
        return {"hook_event_name": "UserPromptSubmit", "prompt": unsplit(case["prompt"])}
    if "bash" in case:
        return pre_tool_use("Bash", {"command": unsplit(case["bash"])})
    if "read" in case:
        return pre_tool_use("Read", {"file_path": unsplit(case["read"])})
    if "write" in case:
        return pre_tool_use("Write", unsplit(case["write"]))
    if "edit" in case:
        return pre_tool_use("Edit", unsplit(case["edit"]))
    if "multiedit" in case:
        return pre_tool_use("MultiEdit", unsplit(case["multiedit"]))
    raise ValueError("case needs one of: input, prompt, bash, read, write, edit, multiedit")


def pre_tool_use(tool: str, tool_input: dict[str, Any]) -> dict[str, Any]:
    return {"hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": tool_input}


def run_case(script: Path, case: dict[str, Any]) -> tuple[str, int, str]:
    env = {k: v for k, v in os.environ.items() if k != "CPP_HOOKS_DISABLE"}
    env.update({k: str(v) for k, v in (case.get("env") or {}).items()})
    proc = subprocess.run(
        ["bash", str(script)],
        input=json.dumps(build_input(case)),
        capture_output=True,
        text=True,
        env=env,
        timeout=10,
    )
    outcome = {EXIT_BLOCK: "block", EXIT_ALLOW: "allow"}.get(proc.returncode, "error")
    return outcome, proc.returncode, proc.stderr


def evaluate(hook: str, hooks_dir: Path, case: dict[str, Any]) -> Result:
    case_id = case.get("id", "<missing id>")
    expect = case.get("expect")
    if expect not in ("block", "allow"):
        return Result(hook, hooks_dir, case_id, "error", f"expect must be block|allow, got {expect!r}")

    try:
        outcome, code, stderr = run_case(hooks_dir / hook, case)
    except (ValueError, subprocess.TimeoutExpired) as exc:
        return Result(hook, hooks_dir, case_id, "error", str(exc))

    if outcome == "error":
        last = stderr.strip().splitlines()[-1:] or [""]
        return Result(hook, hooks_dir, case_id, "error", f"exit {code} (fails open): {last[0]}")

    met = outcome == expect
    label = case.get("label")
    if met and expect == "block" and label and label not in stderr:
        met = False
        outcome = f"block with wrong reason (wanted {label!r})"

    gap = case.get("known_gap")
    if gap:
        if met:
            return Result(hook, hooks_dir, case_id, "fixed",
                          "now behaves as desired - remove `known_gap` from the case")
        return Result(hook, hooks_dir, case_id, "gap", f"wanted {expect}, got {outcome}: {gap}")
    if met:
        return Result(hook, hooks_dir, case_id, "pass")
    return Result(hook, hooks_dir, case_id, "fail", f"wanted {expect}, got {outcome}")


def load_suites(only: str | None) -> list[tuple[str, list[dict[str, Any]]]]:
    suites = []
    for path in sorted(CASES_DIR.glob("*.yaml")):
        doc = yaml.safe_load(path.read_text()) or {}
        hook = doc.get("hook") or f"{path.stem}.sh"
        if only and only not in (hook, path.stem):
            continue
        cases = doc.get("cases") or []
        ids = [c.get("id") for c in cases]
        dupes = {i for i in ids if ids.count(i) > 1}
        if dupes:
            raise ValueError(f"{path.name}: duplicate case ids {sorted(dupes)}")
        suites.append((hook, cases))
    return suites


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--hook", help="run one suite only, e.g. guard-bash")
    parser.add_argument("--hooks-dir", type=Path, action="append",
                        help="hooks directory to test (repeatable; default: repo and plugin-draft)")
    parser.add_argument("-v", "--verbose", action="store_true", help="list passing cases too")
    args = parser.parse_args()

    if not shutil.which("jq"):
        print("error: jq is required by the hooks (brew install jq)", file=sys.stderr)
        return 2

    try:
        suites = load_suites(args.hook)
    except (ValueError, yaml.YAMLError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    if not suites:
        print(f"error: no case files matched in {CASES_DIR}", file=sys.stderr)
        return 2

    results: list[Result] = []
    for hooks_dir in args.hooks_dir or DEFAULT_HOOK_DIRS:
        for hook, cases in suites:
            if not (hooks_dir / hook).is_file():
                results.append(Result(hook, hooks_dir, "-", "error", "hook script not found"))
                continue
            results.extend(evaluate(hook, hooks_dir, c) for c in cases)

    marks = {"pass": "ok  ", "fail": "FAIL", "error": "ERR ", "gap": "gap ", "fixed": "FIXD"}
    for r in results:
        if r.status != "pass" or args.verbose:
            where = r.hooks_dir.relative_to(REPO) if r.hooks_dir.is_relative_to(REPO) else r.hooks_dir
            print(f"{marks[r.status]} {where}/{r.hook} :: {r.case_id}" + (f" - {r.detail}" if r.detail else ""))

    counts = {s: sum(r.status == s for r in results) for s in marks}
    print(
        f"\n{len(results)} checks: {counts['pass']} passed, {counts['fail']} failed, "
        f"{counts['error']} errors, {counts['gap']} known gaps, {counts['fixed']} gaps now fixed"
    )
    return 1 if counts["fail"] or counts["error"] or counts["fixed"] else 0


if __name__ == "__main__":
    sys.exit(main())
