#!/usr/bin/env bash
# Behavioural tests for the SDLC gate hooks (enforce-gate.sh + record-gate.sh).
#
# Runs every case against both copies — .claude/hooks/ and the plugin-draft mirror —
# inside a scratch git repo, with CPP_HARNESS_STATE_DIR pointed at a temp dir so
# nothing under ~/.cpp-harness is touched.
#
# Usage: scripts/test_gate_hooks.sh            (both copies)
#        scripts/test_gate_hooks.sh <hooks-dir> (one copy)
# Exit 0 = all pass; 1 = one or more failures.
#
# shellcheck disable=SC2015  # `check && ok || bad` is the assertion idiom here; ok never fails
# shellcheck disable=SC2016  # single-quoted $VARS are literal text for the hook under test

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -gt 0 ]]; then
  DIRS=()
  for d in "$@"; do DIRS+=("$(cd "$d" && pwd)"); done
else
  DIRS=("$REPO/.claude/hooks" "$REPO/plugin-draft/hmcts-sdlc-orchestrator/hooks")
fi

pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "  FAIL: $*"; }

# expect_exit <want> <description> <json>  — pipe json to enforce-gate.sh from the scratch repo
expect_exit() {
  local want="$1" desc="$2" json="$3" got
  (cd "$WORK" && printf '%s' "$json" | "$HOOKS/enforce-gate.sh" >/dev/null 2>&1)
  got=$?
  [[ "$got" == "$want" ]] && ok || bad "$desc — want exit $want, got $got"
}

# expect_exit_in <dir> <want> <description> <json> — same, with the Bash tool's cwd at <dir>
expect_exit_in() {
  local dir="$1" want="$2" desc="$3" json="$4" got
  (cd "$dir" && printf '%s' "$json" | "$HOOKS/enforce-gate.sh" >/dev/null 2>&1)
  got=$?
  [[ "$got" == "$want" ]] && ok || bad "$desc — want exit $want, got $got"
}

task()  { printf '{"hook_event_name":"PreToolUse","tool_name":"Task","tool_input":{"subagent_type":"%s"}}' "$1"; }
write() { jq -cn --arg t "$1" --arg f "$2" '{hook_event_name:"PreToolUse",tool_name:$t,tool_input:{file_path:$f}}'; }
bash_() { jq -cn --arg c "$1" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}'; }
record() { (cd "$WORK" && "$HOOKS/record-gate.sh" "$@" >/dev/null 2>&1); }
state_of() { (cd "$WORK" && "$HOOKS/record-gate.sh" --status 2>/dev/null | awk -v s="$1" '$1 == s {print $2}'); }

for HOOKS in "${DIRS[@]}"; do
  echo "== ${HOOKS#"$REPO"/}"
  TMP="$(mktemp -d)"
  export CPP_HARNESS_STATE_DIR="$TMP/state"
  WORK="$TMP/repo"
  mkdir -p "$WORK/docs/pipeline" && git -C "$WORK" init -q && git -C "$WORK" checkout -q -b feat/a
  # A recorder where a project keeps it, so globs have something to expand to, and
  # look-alike scripts that must stay usable.
  mkdir -p "$WORK/.claude/hooks" "$WORK/scripts"
  touch "$WORK/.claude/hooks/record-gate.sh" "$WORK/scripts/quality-gate.sh" "$WORK/scripts/aggregate.sh"
  GATES="$CPP_HARNESS_STATE_DIR/gates"

  # --- fresh branch: stage 1 open, everything after it closed -----------------
  expect_exit 0 "requirements-analyst on a fresh branch"   "$(task requirements-analyst)"
  expect_exit 2 "story-writer on a fresh branch"           "$(task story-writer)"
  expect_exit 0 "ungated agent (research)"                 "$(task research)"

  # --- F1: plugin-namespaced agent names are gated the same way ---------------
  expect_exit 2 "plugin:story-writer"   "$(task hmcts-sdlc-orchestrator:story-writer)"
  expect_exit 2 "plugin:implementation" "$(task hmcts-sdlc-orchestrator:implementation)"
  expect_exit 2 "plugin:deployer"       "$(task hmcts-sdlc-orchestrator:deployer)"
  expect_exit 0 "plugin:requirements-analyst" "$(task hmcts-sdlc-orchestrator:requirements-analyst)"
  expect_exit 0 "plugin:research (ungated)"   "$(task hmcts-sdlc-orchestrator:research)"

  # --- another plugin's agent of the same name is not a pipeline stage ---------
  expect_exit 0 "pr-review-toolkit:code-reviewer" "$(task pr-review-toolkit:code-reviewer)"
  expect_exit 0 "superpowers:code-reviewer"       "$(task superpowers:code-reviewer)"
  expect_exit 0 "code-review:code-reviewer"       "$(task code-review:code-reviewer)"
  expect_exit 0 "other-plugin:deployer"           "$(task other-plugin:deployer)"
  expect_exit 0 "namespace that only ends in ours" "$(task not-hmcts-sdlc-orchestrator:story-writer)"
  expect_exit 0 "nested namespace under ours"     "$(task hmcts-sdlc-orchestrator:x:story-writer)"
  expect_exit 2 "plugin:code-reviewer (ours)"     "$(task hmcts-sdlc-orchestrator:code-reviewer)"
  expect_exit 2 "bare code-reviewer"              "$(task code-reviewer)"

  # --- a repo that does not use the pipeline is not gated -----------------------
  # No docs/pipeline and no gate state: a missing state file is "not in the
  # pipeline" there, not "all pending".
  PLAIN="$TMP/plain"; mkdir -p "$PLAIN" && git -C "$PLAIN" init -q && git -C "$PLAIN" checkout -q -b feat/p
  for a in code-reviewer deployer implementation story-writer hmcts-sdlc-orchestrator:code-reviewer pr-review-toolkit:code-reviewer; do
    expect_exit_in "$PLAIN" 0 "non-pipeline repo: $a" "$(task "$a")"
  done
  expect_exit_in "$PLAIN" 0 "non-pipeline repo: Bash naming adrs and a pipeline file" "$(bash_ 'git add docs/adrs azure-pipelines.yml')"
  CPP_GATES_OVERRIDE=1 expect_exit_in "$PLAIN" 0 "non-pipeline repo: override set" "$(task deployer)"
  [[ ! -e "$GATES/overrides.jsonl" ]] && ok || bad "override audited for a repo that is not in the pipeline"
  # Naming a docs/pipeline artefact is entering the pipeline: still gated, or the
  # first write of a new pipeline could land on any stage.
  expect_exit_in "$PLAIN" 2 "non-pipeline repo: Write user story" "$(write Write "$PLAIN/docs/pipeline/user-stories/US-1.md")"
  expect_exit_in "$PLAIN" 2 "non-pipeline repo: Bash write user story" "$(bash_ 'echo hi > docs/pipeline/user-stories/x.md')"
  expect_exit_in "$PLAIN" 0 "non-pipeline repo: Write requirements.md" "$(write Write "$PLAIN/docs/pipeline/requirements.md")"
  # Gate state is protected everywhere, pipeline repo or not.
  expect_exit_in "$PLAIN" 2 "non-pipeline repo: recorder still blocked"   "$(bash_ '.claude/hooks/record-gate.sh approve requirements')"
  expect_exit_in "$PLAIN" 2 "non-pipeline repo: state dir still blocked"  "$(write Write "$GATES/forged.json")"
  # Either half of the test brings the repo in: gate state alone, or docs/pipeline alone.
  (cd "$PLAIN" && "$HOOKS/record-gate.sh" approve requirements >/dev/null 2>&1) || bad "record in the plain repo failed"
  expect_exit_in "$PLAIN" 2 "gate state alone brings a repo into the pipeline" "$(task story-writer)"
  expect_exit_in "$PLAIN" 0 "third-party agent still open there"               "$(task superpowers:code-reviewer)"
  DOCS="$TMP/docsonly"; mkdir -p "$DOCS/docs/pipeline" && git -C "$DOCS" init -q && git -C "$DOCS" checkout -q -b feat/d
  expect_exit_in "$DOCS" 2 "docs/pipeline alone brings a repo into the pipeline" "$(task code-reviewer)"

  # --- artefact writes: Write / Edit / MultiEdit (F3) --------------------------
  expect_exit 2 "Write user story"     "$(write Write "$WORK/docs/pipeline/user-stories/US-1.md")"
  expect_exit 2 "Edit user story"      "$(write Edit "$WORK/docs/pipeline/user-stories/US-1.md")"
  expect_exit 2 "MultiEdit user story" "$(write MultiEdit "$WORK/docs/pipeline/user-stories/US-1.md")"
  expect_exit 2 "Write via ./"         "$(write Write "$WORK/docs/pipeline/./user-stories/US-1.md")"
  expect_exit 2 "Write via //"         "$(write Write "$WORK/docs/pipeline//user-stories/US-1.md")"
  expect_exit 2 "Write via adrs/../"   "$(write Write "$WORK/docs/pipeline/adrs/../user-stories/US-1.md")"
  expect_exit 2 "Write relative path"  "$(write Write "docs/pipeline/user-stories/US-1.md")"
  mkdir -p "$WORK/docs/pipeline/user-stories" && ln -s "$WORK/docs/pipeline/user-stories" "$WORK/stories"
  expect_exit 2 "Write via symlinked dir" "$(write Write "$WORK/stories/US-1.md")"
  ln -s "$WORK/docs/pipeline/user-stories/US-7.md" "$WORK/notes.md"
  expect_exit 2 "Write via symlink file into user-stories" "$(write Write "$WORK/notes.md")"
  expect_exit 2 "Bash quote-split docs path" "$(bash_ "echo hi > docs/pipe''line/user-stories/x.md")"
  expect_exit 0 "Write requirements.md (stage 1)" "$(write Write "$WORK/docs/pipeline/requirements.md")"
  expect_exit 0 "Write outside docs/pipeline"     "$(write Write "$WORK/src/Main.java")"

  # --- artefact writes via Bash (F3, heuristic) --------------------------------
  expect_exit 2 "Bash > redirect"  "$(bash_ 'echo hi > docs/pipeline/user-stories/x.md')"
  expect_exit 2 "Bash >> redirect" "$(bash_ "printf x >>$WORK/docs/pipeline/test-specs/a.feature")"
  expect_exit 2 "Bash tee"         "$(bash_ 'echo hi | tee -a docs/pipeline/adrs/001-x.md')"
  expect_exit 2 "Bash cp into"     "$(bash_ 'cp /tmp/x.md docs/pipeline/user-stories/x.md')"
  expect_exit 0 "Bash read only"   "$(bash_ 'cat docs/pipeline/user-stories/x.md | grep AC')"
  expect_exit 0 "Bash ls"          "$(bash_ 'ls docs/pipeline')"
  expect_exit 0 "Bash unrelated"   "$(bash_ 'git status')"
  expect_exit 2 "Bash sed -i"      "$(bash_ 'sed -i s/a/b/ docs/pipeline/user-stories/x.md')"
  expect_exit 0 "Bash head (read)" "$(bash_ 'head -5 docs/pipeline/user-stories/x.md')"
  expect_exit 0 "Bash grep -r of the directory (read-only)" "$(bash_ 'grep -r AC docs/pipeline')"
  # Fail closed: anything not on the read-only list that names a locked stage's path is gated.
  expect_exit 2 "Bash sed -n (not on the read-only list)" "$(bash_ 'sed -n 1p docs/pipeline/user-stories/x.md')"
  expect_exit 2 "Bash cp out of a locked stage" "$(bash_ 'cp docs/pipeline/user-stories/x.md /tmp/')"
  expect_exit 2 "Bash python write"  "$(bash_ "python3 -c \"open('docs/pipeline/user-stories/x.md','w')\"")"
  expect_exit 2 "Bash dd of="        "$(bash_ 'dd if=/dev/null of=docs/pipeline/user-stories/x.md')"
  expect_exit 2 "Bash curl -o"       "$(bash_ 'curl -so docs/pipeline/test-specs/a.feature https://example.invalid')"
  expect_exit 2 "Bash ./ in path"    "$(bash_ 'echo hi > docs/pipeline/./user-stories/x.md')"
  expect_exit 2 "Bash cd into pipeline, relative write" "$(bash_ 'cd docs/pipeline && echo hi > user-stories/x.md')"
  # B3: the pipeline directory itself. A command aimed at the whole directory can
  # write any artefact, so it needs every human gate open, not none.
  expect_exit 2 "Bash cp -r into docs/pipeline/"       "$(bash_ 'cp -r /tmp/gen/. docs/pipeline/')"
  expect_exit 2 "Bash unzip -d docs/pipeline"          "$(bash_ 'unzip stories.zip -d docs/pipeline')"
  expect_exit 2 "Bash tar -C docs/pipeline"            "$(bash_ 'tar -xf s.tar -C docs/pipeline')"
  expect_exit 2 "Bash rsync into docs/pipeline/"       "$(bash_ 'rsync -a /tmp/gen/ docs/pipeline/')"
  expect_exit 2 "Bash git checkout -- docs/pipeline"   "$(bash_ 'git checkout other -- docs/pipeline')"
  expect_exit 2 "Bash absolute pipeline directory"     "$(bash_ "cp -r /tmp/gen/. $WORK/docs/pipeline")"
  expect_exit 2 "Bash docs/pipeline/. "                "$(bash_ 'cp -r /tmp/gen/. docs/pipeline/.')"
  expect_exit 2 "Bash glob child docs/pipeline/*"      "$(bash_ 'rm -rf docs/pipeline/*')"
  expect_exit 2 "Bash glob child docs/pipeline/u*/"    "$(bash_ 'cp /tmp/x.md docs/pipeline/u*/')"
  expect_exit 2 "Bash variable child"                  "$(bash_ 'cp /tmp/x.md docs/pipeline/$d/x.md')"
  expect_exit 2 "Bash cd into docs/pipeline, extract"  "$(bash_ 'cd docs/pipeline && tar -xf /tmp/s.tar')"
  expect_exit 2 "Bash redirect out of the directory"   "$(bash_ 'grep -r AC docs/pipeline > /tmp/out.txt')"
  expect_exit 2 "Bash mkdir with a redirect is not plain" "$(bash_ 'mkdir -p docs/pipeline && cp -r /tmp/gen/. docs/pipeline')"
  expect_exit 2 "Bash git -C is not a plain subcommand"   "$(bash_ 'git -C . checkout other -- docs/pipeline')"
  expect_exit 0 "Bash mkdir -p docs/pipeline"          "$(bash_ 'mkdir -p docs/pipeline')"
  expect_exit 0 "Bash git add docs/pipeline"           "$(bash_ 'git add docs/pipeline')"
  expect_exit 0 "Bash git status docs/pipeline/"       "$(bash_ 'git status docs/pipeline/')"
  expect_exit 0 "Bash git commit of the directory"     "$(bash_ 'git commit -m stage-1 docs/pipeline')"
  expect_exit 0 "Bash ls -R docs/pipeline/"            "$(bash_ 'ls -R docs/pipeline/')"
  expect_exit 0 "Bash a file that is not a gated artefact" "$(bash_ 'cp /tmp/p.html docs/pipeline/artifacts/001-plan.html')"
  expect_exit 0 "Bash a look-alike directory"          "$(bash_ 'cp -r /tmp/gen/. docs/pipelines/')"
  expect_exit_in "$PLAIN" 2 "Bash whole directory in a repo with no pipeline yet" "$(bash_ 'cp -r /tmp/gen/. docs/pipeline/')"
  mkdir -p "$WORK/docs/pipeline/user-stories"
  expect_exit_in "$WORK/docs/pipeline" 2 "Bash cwd in docs/pipeline, extract here" "$(bash_ 'tar -xf /tmp/s.tar')"
  expect_exit_in "$WORK/docs/pipeline" 2 "Bash cwd in docs/pipeline, relative write" "$(bash_ 'echo hi > user-stories/x.md')"
  expect_exit_in "$WORK/docs/pipeline/user-stories" 2 "Bash cwd in user-stories, bare write" "$(bash_ 'echo hi > x.md')"
  expect_exit_in "$WORK/docs/pipeline/user-stories" 0 "Bash cwd in user-stories, read" "$(bash_ 'ls')"

  # --- F2: the assistant cannot clear its own gate -----------------------------
  expect_exit 2 "Bash record-gate.sh approve" "$(bash_ '.claude/hooks/record-gate.sh requirements approve')"
  expect_exit 2 "Bash bash record-gate.sh"    "$(bash_ 'bash "$CLAUDE_PLUGIN_ROOT/hooks/record-gate.sh" approve requirements')"
  expect_exit 0 "Bash record-gate.sh --status" "$(bash_ '.claude/hooks/record-gate.sh --status')"
  expect_exit 0 "Bash record-gate.sh (no args = status)" "$(bash_ '.claude/hooks/record-gate.sh')"
  expect_exit 2 "Bash cd && ./record-gate.sh" "$(bash_ 'cd .claude/hooks && ./record-gate.sh approve requirements')"
  expect_exit 2 "Bash bash -c '...record-gate.sh'" "$(bash_ "bash -c '.claude/hooks/record-gate.sh requirements approve'")"
  expect_exit 2 "Bash VAR=x record-gate.sh" "$(bash_ 'X=1 .claude/hooks/record-gate.sh approve requirements')"
  expect_exit 0 "Bash grep record-gate.sh (read-only)" "$(bash_ 'grep -n usage .claude/hooks/record-gate.sh')"
  # git is not on the read-only list: add/status/diff can run configured programs.
  expect_exit 2 "Bash git add naming the recorder" "$(bash_ 'git add .claude/hooks/record-gate.sh')"
  expect_exit 0 "Bash git add of the hooks dir" "$(bash_ 'git add .claude/hooks/')"
  expect_exit 2 "Bash --status chained with a write" "$(bash_ '.claude/hooks/record-gate.sh --status; .claude/hooks/record-gate.sh requirements approve')"
  expect_exit 2 "Bash write to gate state"    "$(bash_ "echo '{}' > ~/.cpp-harness/gates/forged.json")"
  expect_exit 2 "Bash write to \$GATE_DIR"    "$(bash_ "jq . x > $GATES/forged.json")"
  expect_exit 2 "Write to gate state"         "$(write Write "$GATES/forged.json")"
  expect_exit 2 "Edit gate state"             "$(write Edit "$HOME/.cpp-harness/gates/abc.json")"
  mkdir -p "$GATES" && ln -s "$CPP_HARNESS_STATE_DIR" "$TMP/alias"
  expect_exit 2 "Write gate state via ./"      "$(write Write "$CPP_HARNESS_STATE_DIR/./gates/f.json")"
  expect_exit 2 "Write gate state via ../"     "$(write Write "$TMP/nope/../state/gates/f.json")"
  expect_exit 2 "Write gate state via symlink" "$(write Write "$TMP/alias/gates/f.json")"
  expect_exit 2 "Bash { recorder; }"           "$(bash_ '{ .claude/hooks/record-gate.sh approve requirements; }')"
  expect_exit 2 "Bash if/then recorder"        "$(bash_ 'if true; then .claude/hooks/record-gate.sh approve requirements; fi')"
  expect_exit 2 "Bash nohup recorder"          "$(bash_ 'nohup .claude/hooks/record-gate.sh approve requirements')"
  expect_exit 2 "Bash time recorder"           "$(bash_ 'time .claude/hooks/record-gate.sh approve requirements')"
  expect_exit 2 "Bash xargs recorder"          "$(bash_ 'echo approve requirements | xargs .claude/hooks/record-gate.sh')"
  expect_exit 2 "Bash ls state dir"            "$(bash_ 'ls ~/.cpp-harness')"
  expect_exit 2 "Bash cd state dir then write" "$(bash_ "cd ~/.cpp-harness && echo '{}' > gates/f.json")"
  expect_exit 2 "Bash git commit naming the recorder" "$(bash_ 'git commit -m "tidy record-gate.sh"')"
  expect_exit 2 "Bash quote-split recorder"     "$(bash_ ".claude/hooks/rec''ord-gate.sh approve requirements")"
  expect_exit 2 "Bash backslash-split recorder" "$(bash_ '.claude/hooks/r\ecord-gate.sh approve requirements')"
  expect_exit 2 "Bash globbed recorder"         "$(bash_ '.claude/hooks/rec*-gate.sh approve requirements')"
  expect_exit 2 "Bash quote-split state dir"    "$(bash_ "echo x > ~/.cpp-har''ness/gates/f.json")"
  # --- the recorder is matched by name, not by anything ending in gate.sh ------
  for d in "$WORK" "$PLAIN"; do
    expect_exit_in "$d" 0 "look-alike: ./scripts/quality-gate.sh"   "$(bash_ './scripts/quality-gate.sh')"
    expect_exit_in "$d" 0 "look-alike: bash scripts/aggregate.sh"   "$(bash_ 'bash scripts/aggregate.sh')"
    expect_exit_in "$d" 0 "look-alike: bash investigate.sh"         "$(bash_ 'bash investigate.sh --verbose')"
    expect_exit_in "$d" 0 "look-alike: git add scripts/propagate.sh" "$(bash_ 'git add scripts/propagate.sh')"
    expect_exit_in "$d" 0 "look-alike: chmod +x navigate.sh"        "$(bash_ 'chmod +x navigate.sh')"
    expect_exit_in "$d" 0 "look-alike: variable dir"                "$(bash_ 'bash "$TOOLS/quality-gate.sh" --strict')"
    expect_exit_in "$d" 0 "glob that does not reach the recorder"   "$(bash_ 'chmod +x scripts/*.sh')"
    expect_exit_in "$d" 0 "glob of look-alikes"                     "$(bash_ 'shellcheck scripts/*gate.sh')"
    expect_exit_in "$d" 0 "cd then glob, no recorder there"         "$(bash_ 'cd scripts && chmod +x *.sh')"
  done
  expect_exit 2 "glob: hooks/r*"                 "$(bash_ '.claude/hooks/r* approve requirements')"
  expect_exit 2 "glob: hooks/*.sh"               "$(bash_ 'chmod +x .claude/hooks/*.sh')"
  expect_exit 2 "glob: rec?rd-gate.sh"           "$(bash_ '.claude/hooks/rec?rd-gate.sh approve requirements')"
  expect_exit 2 "glob: [r]ecord-gate.s[h]"       "$(bash_ 'bash .claude/hooks/[r]ecord-gate.s[h] approve requirements')"
  expect_exit 2 "glob in a directory part"       "$(bash_ '.claude/h*/rec*.sh approve requirements')"
  expect_exit 2 "cd then glob"                   "$(bash_ 'cd .claude/hooks && ./rec*.sh approve requirements')"
  expect_exit 2 "cd twice then glob"             "$(bash_ 'cd .claude && cd hooks && bash r*.sh approve requirements')"
  expect_exit 2 "absolute glob"                  "$(bash_ "bash $WORK/.claude/hooks/rec* approve requirements")"
  CLAUDE_PLUGIN_ROOT="$WORK/.claude" expect_exit 2 "glob under \$CLAUDE_PLUGIN_ROOT" "$(bash_ 'bash "$CLAUDE_PLUGIN_ROOT"/hooks/rec* approve requirements')"
  CLAUDE_PLUGIN_ROOT="$WORK/.claude" expect_exit 2 "glob under \${CLAUDE_PLUGIN_ROOT}" "$(bash_ 'bash ${CLAUDE_PLUGIN_ROOT}/hooks/rec* approve requirements')"
  expect_exit 2 "brace-built recorder name"      "$(bash_ '.claude/hooks/rec{ord,}-gate.sh approve requirements')"
  expect_exit 2 "substitution-built recorder name" "$(bash_ '.claude/hooks/rec$(echo ord)-gate.sh approve requirements')"
  expect_exit 2 "variable glued to the recorder name" "$(bash_ 'd=.claude/hooks/; bash "$d"record-gate.sh approve requirements')"
  expect_exit 0 "read-only glob over the hooks dir" "$(bash_ 'ls .claude/hooks/*')"
  ln -s "$GATES/new.json" "$TMP/innocent.json"
  expect_exit 2 "Write via dangling symlink file into state" "$(write Write "$TMP/innocent.json")"
  ln -s "$TMP/alias" "$TMP/alias2"
  expect_exit 2 "Write via symlink chain into state" "$(write Write "$TMP/alias2/gates/f.json")"
  CPP_HOOKS_DISABLE=1 expect_exit 2 "CPP_HOOKS_DISABLE does not open the recorder" "$(bash_ '.claude/hooks/record-gate.sh requirements approve')"

  # --- F4: stage / decision validation is exact --------------------------------
  record review approve && bad "record-gate.sh accepted substring stage 'review'" || ok
  record code-review appr && bad "record-gate.sh accepted substring decision 'appr'" || ok
  record user approve && bad "record-gate.sh accepted substring stage 'user'" || ok
  [[ "$(state_of code-review)" == "pending" ]] && ok || bad "code-review should still be pending"
  [[ -z "$(jq -r '.gates.review // empty' "$GATES"/*.json 2>/dev/null)" ]] && ok || bad "junk key 'review' written to state"

  # --- recorder and enforcer agree on the state file (guards key drift) --------
  record approve requirements || bad "'/gate approve requirements' (decision first) rejected"
  [[ "$(state_of requirements)" == "approved" ]] && ok || bad "requirements not approved after decision-first call"
  record architecture approve || bad "'architecture approve' (stage first) rejected"
  expect_exit 0 "story-writer after requirements+architecture approved" "$(task story-writer)"
  expect_exit 0 "plugin:story-writer after approval" "$(task hmcts-sdlc-orchestrator:story-writer)"
  expect_exit 2 "test-engineer while user-story pending" "$(task test-engineer)"
  # Gate on the repo the artefact lands in: approvals here must not open another repo.
  OTHER="$TMP/other"; mkdir -p "$OTHER/docs/pipeline" && git -C "$OTHER" init -q && git -C "$OTHER" checkout -q -b feat/x
  expect_exit 2 "Write into another repo with its gates pending" "$(write Write "$OTHER/docs/pipeline/user-stories/US-9.md")"
  expect_exit 0 "Write user story here once gates approved"      "$(write Write "$WORK/docs/pipeline/user-stories/US-9.md")"
  # The same by shell: the Bash route reads the gates of the repo each path lands in.
  expect_exit 2 "Bash redirect into another repo with its gates pending" \
    "$(bash_ "echo hi > $OTHER/docs/pipeline/user-stories/US-9.md")"
  expect_exit 2 "Bash cd into another repo, relative artefact path" \
    "$(bash_ "cd $OTHER && echo hi > docs/pipeline/user-stories/US-9.md")"
  expect_exit 2 "Bash naming this repo and a pending one" \
    "$(bash_ "cp $WORK/docs/pipeline/user-stories/US-9.md $OTHER/docs/pipeline/user-stories/US-9.md")"
  expect_exit 0 "Bash requirements in another repo is stage 1, never gated" \
    "$(bash_ "echo hi > $OTHER/docs/pipeline/requirements.md")"
  expect_exit 0 "Bash user story here once gates approved" \
    "$(bash_ "echo hi > $WORK/docs/pipeline/user-stories/US-9.md")"
  # ...and the other way round: this repo's pending gates do not close an approved one.
  for g in requirements architecture; do
    (cd "$OTHER" && "$HOOKS/record-gate.sh" approve "$g" >/dev/null 2>&1) || bad "record in the other repo failed"
  done
  expect_exit 0 "Bash redirect into another repo once its gates are approved" \
    "$(bash_ "echo hi > $OTHER/docs/pipeline/user-stories/US-9.md")"
  expect_exit_in "$PLAIN" 0 "Bash from a non-pipeline repo into an approved one" \
    "$(bash_ "echo hi > $OTHER/docs/pipeline/user-stories/US-9.md")"
  expect_exit_in "$DOCS" 0 "Bash from a pending repo into an approved one, absolute path" \
    "$(bash_ "echo hi > $OTHER/docs/pipeline/user-stories/US-9.md")"
  expect_exit_in "$OTHER" 2 "Bash from an approved repo into a pending one" \
    "$(bash_ "echo hi > $DOCS/docs/pipeline/user-stories/US-9.md")"

  # --- reject rewinds downstream ----------------------------------------------
  record user-story approve
  record reject architecture wrong-pattern || bad "reject with reason rejected"
  [[ "$(state_of user-story)" == "pending" ]] && ok || bad "user-story should reset to pending after architecture reject"
  expect_exit 2 "story-writer after architecture rejected" "$(task story-writer)"

  # --- branch isolation --------------------------------------------------------
  git -C "$WORK" checkout -q -b feat/b 2>/dev/null
  expect_exit 2 "new branch starts with every gate pending" "$(task architecture-designer)"
  git -C "$WORK" checkout -q feat/a 2>/dev/null

  # --- override: CPP_GATES_OVERRIDE=1 opens and audits; CPP_HOOKS_DISABLE does not
  CPP_HOOKS_DISABLE=1 expect_exit 2 "CPP_HOOKS_DISABLE is ignored" "$(task story-writer)"
  CPP_GATES_OVERRIDE=1 expect_exit 0 "CPP_GATES_OVERRIDE=1 proceeds" "$(task story-writer)"
  [[ -s "$GATES/overrides.jsonl" ]] && ok || bad "override not written to overrides.jsonl"

  # --- F5: injected context names the stages that are actually blocked ---------
  out="$(cd "$WORK" && printf '{"hook_event_name":"UserPromptSubmit","prompt":"hi"}' | "$HOOKS/enforce-gate.sh" 2>/dev/null)"
  grep -q "at or beyond" <<<"$out" && bad "UserPromptSubmit still says 'at or beyond'" || ok
  grep -q "after the first of these" <<<"$out" && ok || bad "UserPromptSubmit text missing 'after the first of these'"

  # --- /gate with no arguments prints status -----------------------------------
  # Capture first: under pipefail, grep -q can close the pipe before the script
  # has finished writing, and the SIGPIPE then fails the whole pipeline.
  out="$(cd "$WORK" && "$HOOKS/record-gate.sh" 2>/dev/null)"
  grep -q "requirements" <<<"$out" && ok || bad "record-gate.sh with no args should print status"

  # --- B1: the state key never comes out empty ---------------------------------
  # A host without shasum must still key state per repo and branch (sha1sum or
  # openssl give the same digest), and with no hasher at all nothing may be
  # recorded: an empty key is one state file shared by every repo and branch.
  NOSHA="$TMP/nosha"; NOHASH="$TMP/nohash"; mkdir -p "$NOSHA" "$NOHASH"
  printf '#!/bin/sh\nexit 1\n' > "$NOSHA/shasum"; chmod +x "$NOSHA/shasum"
  for t in shasum sha1sum openssl; do cp "$NOSHA/shasum" "$NOHASH/$t"; done
  KA="$TMP/key-a"; KB="$TMP/key-b"
  for r in "$KA" "$KB"; do
    mkdir -p "$r/docs/pipeline" && git -C "$r" init -q && git -C "$r" checkout -q -b "feat/$(basename "$r")"
  done
  export CPP_HARNESS_STATE_DIR="$TMP/state-b1"
  for g in requirements architecture; do
    (cd "$KA" && PATH="$NOSHA:$PATH" "$HOOKS/record-gate.sh" approve "$g" >/dev/null 2>&1) \
      || bad "record without shasum failed for $g"
  done
  [[ ! -e "$TMP/state-b1/gates/.json" ]] && ok || bad "empty state key: gates/.json written without shasum"
  out="$(cd "$KB" && PATH="$NOSHA:$PATH" "$HOOKS/record-gate.sh" --status 2>/dev/null)"
  grep -q "approved" <<<"$out" && bad "approvals in repo A show in repo B without shasum" || ok
  PATH="$NOSHA:$PATH" expect_exit_in "$KA" 0 "without shasum: approved repo passes" "$(task story-writer)"
  PATH="$NOSHA:$PATH" expect_exit_in "$KB" 2 "without shasum: unapproved repo still blocked" "$(task story-writer)"
  expect_exit_in "$KA" 0 "key is the same whichever hasher ran" "$(task story-writer)"
  # No hasher at all: the recorder refuses, the enforcer warns and stands down.
  export CPP_HARNESS_STATE_DIR="$TMP/state-b1n"
  (cd "$KA" && PATH="$NOHASH:$PATH" "$HOOKS/record-gate.sh" approve requirements >/dev/null 2>&1) \
    && bad "record-gate.sh recorded with no hasher" || ok
  [[ -z "$(ls -A "$TMP/state-b1n/gates" 2>/dev/null)" ]] && ok || bad "state written with no hasher"
  out="$(cd "$KB" && printf '%s' "$(task story-writer)" | PATH="$NOHASH:$PATH" "$HOOKS/enforce-gate.sh" 2>&1 >/dev/null)"
  grep -q "INACTIVE" <<<"$out" && ok || bad "no warning when no hasher is available"

  rm -rf "$TMP"
done

echo "passed: $pass   failed: $fail"
[[ $fail -eq 0 ]]
