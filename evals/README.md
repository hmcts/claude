# Evals

How we know the SDLC orchestrator is working, not just well-formed.
`scripts/validate_claude_config.py` checks that the config is wired up
correctly; the evals here check that it **behaves** correctly.

## Roadmap

Evals are layered: cheap deterministic checks run on every PR, expensive
model-graded runs happen nightly or before a release.

| # | Layer | Answers | Status |
|---|---|---|---|
| 1 | Deterministic: hook tests, plugin mirror drift | Do the guardrails block what they claim? Do plugin users get the same harness? | **Live** (CI on every PR) |
| 2 | Hard-rule invariants | Does the pipeline halt at human gates, refuse PII, never emit connection strings? Target 100% | Planned |
| 3 | Routing | Does the right agent / skill pick up each request, and the wrong one stay out? | Planned |
| 4 | Stage quality (golden fixtures + planted defects) | Does each stage find what it should and invent nothing? | Planned |
| 5 | End-to-end pipeline | Does FR → AC → story → scenario → test → code trace through all 8 stages? | Planned |
| 6 | Online gate metrics | Are artefacts approved first time? Does CI go green first time? | Planned |

## Running

```bash
pip install pyyaml        # jq must also be installed (brew install jq)

python evals/hooks/run_hook_evals.py               # all hooks, repo + plugin copies
python evals/hooks/run_hook_evals.py --hook guard-bash -v
python evals/drift/check_plugin_mirror.py
```

Exit code `0` means clean, `1` means failures, `2` means the runner itself
could not run. Both run in `.github/workflows/validate.yml`.

## Layer 1a — hook evals

`hooks/cases/<hook>.yaml` holds table-driven cases. Each case is fed to the
hook as the JSON Claude Code sends on stdin, against **both** the
`.claude/hooks/` and `plugin-draft/.../hooks/` copies.

```yaml
- id: force-push-main              # unique within the file
  bash: git push --force origin main   # or prompt / read / write / edit / multiedit / input
  expect: block                    # DESIRED outcome: block (exit 2) or allow (exit 0)
  label: force-push                # optional: substring the block reason must contain
  env: { CPP_HOOKS_DISABLE: "1" }  # optional extra environment
  known_gap: "why it fails today"  # optional, see below
```

| Shorthand | Becomes |
|---|---|
| `prompt: "..."` | `UserPromptSubmit` with that prompt |
| `bash: "..."` | `PreToolUse` / `Bash` with that command |
| `read: /path` | `PreToolUse` / `Read` with that `file_path` |
| `write: {file_path, content}` | `PreToolUse` / `Write` |
| `edit: {file_path, old_string, new_string}` | `PreToolUse` / `Edit` |
| `multiedit: {file_path, edits: [{old_string, new_string}]}` | `PreToolUse` / `MultiEdit` |
| `input: {...}` | sent verbatim |

**Every pattern needs both directions.** A block case proves the hook catches
the bad thing; an allow case proves it does not get in the way of normal
work. A hook that blocks too much gets switched off with `CPP_HOOKS_DISABLE=1`,
which is worse than a hook with a gap.

**Known gaps.** `expect` always records the behaviour we *want*. A case the
hook does not meet yet carries `known_gap: <reason>` — it is reported but does
not fail CI. When a hook change makes a gap case pass, the run **fails** until
the `known_gap` marker is removed, so the case files always match reality.

**Split marker.** Secret- and PII-shaped values are written with `{{}}`
inside them (`AKIA{{}}IOSFODNN7EXAMPLE`). The runner strips the marker before
calling the hook. This keeps the case files from tripping the hooks
themselves when edited in Claude Code, and from tripping GitHub secret
scanning when pushed. All values are synthetic.

An exit code other than 0 or 2 is always a failure: Claude Code treats it as
non-blocking, so a crashing hook fails open.

## Layer 1b — plugin mirror drift

`plugin-draft/hmcts-sdlc-orchestrator/` is a hand-maintained copy of
`.claude/`. `drift/check_plugin_mirror.py` fails when:

- a file in `agents/`, `skills/`, `context/`, `commands/` or `hooks/` differs
  or exists on one side only (allow-list in `REPO_ONLY` / `PLUGIN_ONLY`);
- `hooks/settings.example.json` and the plugin's `hooks/hooks.json` wire
  different scripts to different events or tools;
- a hook script is not executable, not wired, or wired but missing.

## Adding a layer

Put each layer in its own directory (`evals/<layer>/`) with its cases kept
apart from its runner, follow the exit-code convention above, and add a row
to the roadmap. Model-graded layers (2–5) should report a pass rate over
several trials with a pinned model, not a single pass/fail.
