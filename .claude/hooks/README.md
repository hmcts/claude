# CPP Claude Hooks

Mechanical enforcement of the **Don'ts** in the [Claude Usage Guidelines](../../CLAUDE_USAGE_GUIDELINES.md) ([Confluence mirror](https://tools.hmcts.net/confluence/pages/viewpage.action?pageId=1969095323)).

Hooks block tool calls and prompts when input matches a known-bad pattern. They are a **first line of defence**, not a substitute for human review — see "Limits" below.

## Hooks shipped

| Script | Hook events | What it blocks |
|---|---|---|
| `block-secrets.sh` | `UserPromptSubmit`, `PreToolUse:Write\|Edit\|MultiEdit` | Azure Key Vault secret URLs (a bare vault endpoint is allowed, as the Key Vault starter needs it), storage keys, `SharedAccessKey` (Service Bus / Event Hubs), SAS tokens, connection strings, SP secrets, JWTs, private keys, kubeconfig markers, AWS keys, GitHub PATs (classic and fine-grained), Anthropic API keys, Atlassian API tokens, Entra client secrets, Slack tokens, password assignments (any case; quoted, or unquoted as a whole config line), DB URLs with creds. Not blocked: a value that is only a reference - a complete `${NAME}`, `{{ ... }}` or `${{ ... }}` placeholder, a `$VAR`, a `$(...)` substitution, a stand-in (`<your-password>`, `********`, `${NAME:}`, `@token@`), a quoted sentence of plain words (a UI label), or an unquoted identifier or attribute path (`self.password = password`, `password: form.password,`, `PGPASSWORD="$DB_PASSWORD"`) - and a directory in the shell's `PWD` / `OLDPWD` (other keys ending in `pwd` are checked). |
| `block-pii.sh` | `UserPromptSubmit`, `PreToolUse:Write\|Edit\|MultiEdit` | CJS URNs, NINOs (also spaced), labelled DOBs, passport hints, defendant/witness/victim name labels followed by a value in any case (form text such as `required`, `optional`, `tbc`, `n/a`, `free text`, `Not Applicable` is exempt; every label on a line is tested), court / case reference labels (any spelling: `case number`, `my_case_number`, `caseRef`, `prosecutionCaseReference`) followed by a value with three or more digits. Labels match in any case. A label with no value - a form template, `case_number = ?` - is not blocked, nor is "edge case number" / "use case reference" (but "lower court reference" is a court reference) or a version value (`v1.2.3`). |
| `guard-bash.sh` | `PreToolUse:Bash` | `--no-verify`, `git commit -n` (also after a `$(…)` message, or inside a `$(…)`), setting `core.hooksPath` (`git config` / `git -c`), `--no-gpg-sign`, `--dangerously-skip-permissions`, force-push (incl. `+refspec`) to `main`/`master`/`develop`/`release/*` (also as an expansion default `${BRANCH:-main}`, `$'main'`, a brace list `{main,x}`, or a variable assigned in the same command, `B=main; git push -f origin $B`), `kubectl --context …prod…` and `kubectl config use-context …prod…`, `az aks …prod…` (names containing `non-prod` / `non-live` are allowed), prod DB connections (a postgres / mysql client run anywhere in the command with a prod/live host (`prod-db`, `prod01`, `cpp-production-db`): `-h` (also attached, `-hprod-db`), `--host`, `host=`, `PGHOST`, or the host part of a connection URL; `prod` / `live` in a database name is not a host), recursive `rm` (also `/bin/rm`, `\rm`) on `/`, any top-level directory, the direct children of a system directory, anything at any depth under a system root (`/usr/local/bin`, `/etc/ssh/keys`; temp paths such as `/var/folders/…` are allowed), a home directory (also `${HOME:?}` and `${HOME:-…}`) or its direct children, a whole repo checkout under `cpp/` (`~/cpp/<repo>`), and a directory named `cpp-*` / `cp-*` at any depth below a home directory (`~/code/cpp-context-hearing`), unless the path runs through `node_modules`, `.m2`, another repo-named directory, or a project's `target` / `build` / `dist` (not one directly under home, such as `~/dist`); the last segment may be a glob (`~/cpp/cpp-*`); deeper paths such as `~/cpp/<repo>/target` or `/tmp/build` are allowed. `git` may be written with a path, a backslash or global options (`/usr/bin/git`, `\git`, `git --git-dir <dir>`). Rules match the command text itself, including text inside quotes (nested quotes too), `$(…)`, and scripts given to `sh -c` / `eval` / `python -c` or piped to a shell or interpreter (`sh`, `$SHELL`, `busybox`, `pwsh`, `osascript`, `python`, `perl`, `ruby`, `node`, `php`, the `.` builtin). Only plain messages are set aside: the quoted argument of `-m`, `--body`, `--title`, `--grep` and similar, of `echo` / `printf`, a `cat` / `tee` here-document body (unless its delimiter is unquoted and the body holds `$(…)` or backticks, which bash would run; a delimiter written with a backslash or part quotes, `E\OF`, is read as bash reads it), and `grep` / `rg` search terms - and none of these when the command names a shell or interpreter that could run them. Redirect targets (`> /dev/null`) are ignored. |
| `guard-paths.sh` | `PreToolUse:Read\|Write\|Edit\|MultiEdit` | `.env*` (allows `.env.example`/`.sample`/`.template`/`.dist`), `kubeconfig*`, anything under `~/.kube/` or `~/.azure/` in a home directory (a repo's own `.azure/` or `.kube/` folder is allowed), SSH private keys, `credentials*.json`, `*.pem`/`*.key`/`*.pfx`/`*.p12`, paths under `secrets/`. Edits/writes to prod Helm values and prod Flux configs. |

## SDLC human-gate enforcement

| Script | Hook events | What it does |
|---|---|---|
| `enforce-gate.sh` | `PreToolUse:Task\|Agent\|Bash\|Write\|Edit\|MultiEdit`, `UserPromptSubmit` | Blocks entry to a pipeline stage whose preceding **human gates** are not approved, blocks any assistant call that would change gate state, and injects current gate state into context each turn. |
| `record-gate.sh` | run by `/gate`, not a hook | Writes the gate state that `enforce-gate.sh` reads. |

The gates used to exist only as prose ("Halt at every human gate") in `CLAUDE.md` and in each
agent file. Prose loses — it competes with a live user request and with whatever other SDD
framework (superpowers, BMAD, Spec-Kit) is loaded in the same session. A `PreToolUse` hook
exiting 2 is not an instruction: the tool call does not happen.

Three surfaces are gated, because gating only the agent leaves the obvious hole open:

- the `Task`/`Agent` call for the next stage's sub-agent — bare (`story-writer`) or
  under this plugin's namespace (`hmcts-sdlc-orchestrator:story-writer`). Another plugin's
  agent of the same name (`superpowers:code-reviewer`) is not a pipeline stage and is not gated;
- any `Write`/`Edit`/`MultiEdit` under `docs/pipeline/` — the model skipping the sub-agent and
  writing `user-stories/*.md` itself is the bypass that actually gets used; and
- `Bash` commands that name a gated `docs/pipeline/` path — or an artefact directory, when
  the command mentions the pipeline or runs inside it — unless the command is plainly
  read-only (`cat`, `grep`, `head`, `ls`, …; not `git`, which can run configured programs).
  This fails closed; see Limits.

Only repos that use the pipeline are gated. The plugin is enabled per user, so the hook runs
in every repo they open; it gates a repo once that repo has gate state for the branch or a
`docs/pipeline/` directory, and a call that itself names a `docs/pipeline/` artefact is always
gated (otherwise the first write of a new pipeline could land on any stage). In any other
repo a `code-reviewer` or `deployer` agent is none of the pipeline's business and runs
unchecked. Gate state itself is protected in every repo.

Paths are resolved through symlinks, `..`, `./` and `//` before matching, and gate state is
read for the repo the artefact lands in, not the repo the session happens to sit in. That holds
for `Write`/`Edit`/`MultiEdit` and for shell commands alike: each `docs/pipeline/` path a command
names is checked against its own repo's gates, with relative paths tried from the starting
directory and from every `cd`/`pushd` target. A path reached some other way (a variable set
earlier, a script that writes it) is read against the session repo.

Gate state lives in `~/.cpp-harness/gates/<hash>.json`, keyed by **repo + branch**, and is
written only by `record-gate.sh`, which runs when the user types `/gate`:

- `/gate` has `disable-model-invocation: true`, so the assistant cannot call it through the
  Skill tool.
- `/gate` runs the recorder by command expansion (`` !`…` ``), before the prompt reaches the
  model. Command expansion does not go through `PreToolUse` hooks, so the user's own `/gate`
  is not blocked.
- `enforce-gate.sh` blocks assistant `Bash` calls that name `record-gate.sh` — by that name,
  by a glob that expands to it (`hooks/rec*`), or by a name the shell builds around `gate.sh`
  (`rec{ord,}-gate.sh`); other scripts whose names merely end in `gate.sh` (`aggregate.sh`,
  `quality-gate.sh`) are left alone — unless they are
  plainly read-only (`cat`, `grep`, …) or the bare `--status` call, any `Bash` call that
  names the state directory, and any `Write`/`Edit`/`MultiEdit` that resolves into it. This
  holds whatever the gate state and ignores `CPP_GATES_OVERRIDE`.

| `/gate` decision | Gate state | Effect |
|---|---|---|
| `approve` / `accept` / `edit` | `approved` | next stage unblocks |
| `skip` | `skipped` | treated as satisfied — for stages that genuinely do not apply |
| `reject` | `rejected` | stage stays locked and **all downstream stages reset to pending** |

`/gate` with no arguments (or `record-gate.sh --status`) prints the current state. Decision and
stage can come in either order: `/gate approve requirements` = `/gate requirements approve`.

### Override

`enforce-gate.sh` deliberately does **not** honour `CPP_HOOKS_DISABLE=1` — a gate the
assistant can be talked into disabling is not a gate. The only escape hatch is
`CPP_GATES_OVERRIDE=1`, and every use is appended to `~/.cpp-harness/gates/overrides.jsonl`,
so bypasses are auditable rather than silent.


## Mapping to Don'ts

| Don't (from guidelines) | Enforced by |
|---|---|
| Paste secrets (Azure SP, Key Vault, JWTs, kubeconfigs, `.env`) | `block-secrets.sh` + `guard-paths.sh` |
| Paste real case data, PII, court references | `block-pii.sh` |
| Connect to prod DBs / Service Bus / AKS | `guard-bash.sh` |
| Bypass pre-commit hooks / commit signing | `guard-bash.sh` |
| Force-push to `main`/`master` | `guard-bash.sh` |
| Auto-approve all tool calls | `guard-bash.sh` (catches the flag inside Bash invocations) |
| Edit prod Helm values without a human-driven flow | `guard-paths.sh` |
| Advance an SDLC stage without human sign-off | `enforce-gate.sh` |

The remaining Don'ts (review every line, architect sign-off on event flows, WCAG verification, legal review) are **not enforceable via hooks** — they belong in CODEOWNERS, branch protections, and `/ultrareview`.

## Install

1. Ensure `jq` is installed (`brew install jq` on macOS). The gate hooks also need one SHA-1 tool — `shasum`, `sha1sum` or `openssl`; macOS and stock Ubuntu ship one, a minimal container may not.
2. Merge the contents of [`settings.example.json`](./settings.example.json) into your `~/.claude/settings.json` (or your project's `.claude/settings.json`).
   - The example uses `$HOME/cpp/cpp-claude/.claude/hooks/...`. Adjust the path if your workspace lives elsewhere.
3. Restart Claude Code so hooks are loaded.
4. Verify with the smoke tests below.

## Smoke tests

Run from a shell to confirm hooks block as expected:

```bash
# Should exit 2 ("Blocked: matched pattern Azure Key Vault secret URI")
echo '{"hook_event_name":"UserPromptSubmit","prompt":"my secret lives at https://foo.vault.azure.net/secrets/db"}' \
  | ./block-secrets.sh; echo "exit=$?"

# Should exit 2 (NINO match)
echo '{"hook_event_name":"UserPromptSubmit","prompt":"the suspect NINO is AB123456C"}' \
  | ./block-pii.sh; echo "exit=$?"

# Should exit 2 (force-push to main)
echo '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git push --force origin main"}}' \
  | ./guard-bash.sh; echo "exit=$?"

# Should exit 2 (.env read)
echo '{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/.env"}}' \
  | ./guard-paths.sh; echo "exit=$?"

# Should exit 2 (story-writer entered with the requirements gate pending)
echo '{"hook_event_name":"PreToolUse","tool_name":"Task","tool_input":{"subagent_type":"story-writer"}}' \
  | ./enforce-gate.sh; echo "exit=$?"

# Should exit 2 (writing the story artefact by hand is gated the same way)
echo '{"hook_event_name":"PreToolUse","tool_name":"Write","tool_input":{"file_path":"'"$PWD"'/docs/pipeline/user-stories/US-001.md"}}' \
  | ./enforce-gate.sh; echo "exit=$?"

# Should exit 0 (stage 1 has no preceding gate)
echo '{"hook_event_name":"PreToolUse","tool_name":"Task","tool_input":{"subagent_type":"requirements-analyst"}}' \
  | ./enforce-gate.sh; echo "exit=$?"

# Should exit 2 (the assistant may not record its own gate decision)
echo '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":".claude/hooks/record-gate.sh requirements approve"}}' \
  | ./enforce-gate.sh; echo "exit=$?"

# Should exit 0 (.env.example is allow-listed)
echo '{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/.env.example"}}' \
  | ./guard-paths.sh; echo "exit=$?"
```

## Override

Set `CPP_HOOKS_DISABLE=1` in the environment to bypass for one session. Use sparingly and only when you're certain the trigger is a false positive — the next session re-enables hooks automatically.

## Limits

- **Pattern matching is heuristic.** A determined paste of base64'd secrets won't be caught. Hooks raise the floor; they don't replace judgment.
- **Gate enforcement fails open if `jq` is missing.** Blocking every tool call on a tooling
  gap would be worse than the gap, so `enforce-gate.sh` warns loudly and exits 0. Install `jq`.
  The same applies when no SHA-1 tool (`shasum`, `sha1sum`, `openssl`) is present: gate state
  is keyed by a hash of repo and branch, so without one `record-gate.sh` refuses to record and
  `enforce-gate.sh` warns and exits 0 rather than read another repo's state.
- **A shell command aimed at the whole `docs/pipeline` directory needs every human gate open.**
  `cp -r gen/. docs/pipeline/`, `unzip -d docs/pipeline`, `git checkout x -- docs/pipeline`, or a
  child named by a glob or variable (`docs/pipeline/*`) can write any artefact, so they are gated
  as the last stage. Name the artefact path instead (`docs/pipeline/requirements.md`) and the
  command is gated on that stage only. Left alone: read-only commands, and a single plain
  `mkdir` or `git add|status|diff|log|commit` of the directory, which cannot put an artefact in
  the working tree. The same applies to a command run from inside `docs/pipeline`.
- **The gate's `Bash` checks fail closed, but they read text, not intent.** Names are matched
  after quote and backslash removal and paths after symlink resolution, but indirection gets
  past any text check: a script written elsewhere and then run, a name built from a variable
  at run time. The gate stops the routes a model falls back to when blocked; it is not a
  sandbox against a model working to defeat it.
- **Claude Code's Bash sandbox is not a drop-in fix.** It would make `~/.cpp-harness`
  unwritable from the model's shell, but it confines `/gate`'s own recorder too, so `/gate`
  fails with it on (checked on Claude Code 2.1.300; `excludedCommands` did not exempt it).
- **Hooks run on the user's machine.** They aren't a server-side control — anyone editing `settings.json` can disable them, and so can an assistant with unrestricted `Edit` on the hook scripts or settings.
- **No replacement for branch protection.** Server-side rules in Azure DevOps / GitHub remain the authoritative gate.

## Contributing

- New patterns → add to the relevant script, then add block **and** allow cases to
  `evals/hooks/cases/<hook>.yaml` and run `python evals/hooks/run_hook_evals.py`.
  CI runs the same evals on every PR.
- Gate changes → add a case to `scripts/test_gate_hooks.sh` (it runs in CI against both this
  directory and the `plugin-draft/` mirror).
- Refining noisy patterns → prefer narrower regex over removing the rule.
- Anything cross-team → propose via OpenSpec (`openspec/`) so the change is reviewed.
