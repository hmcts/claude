# ADR-001: Pilot the agent-tools plugins as optional companions, from a pinned mirror

## Status
Proposed

## Date
2026-12-23

## Context

`hmcts-sdlc-orchestrator` enforces governance with hooks: human gates, PII and secret
blocking, dangerous shell commands and sensitive paths. Nothing checks the quality of the code
the Stage 5 (Code) agent writes until the Stage 6 review. Problems found there cost a second
round of work, after the agent has lost the context it wrote the code in.

[agent-tools](https://gitlab.com/simplificationofficers/agent-tools) is a third-party Claude
Code plugin marketplace (MIT licence, Lean Tech BV, one listed owner) with four plugins that
check the agent's work while it works. All four are deterministic Python hooks: no LLM and no
telemetry. Reviewed at commit `b6f2786` (15 Dec 2026).

| Plugin | Version | What it does | Effect |
|---|---|---|---|
| `secret-guard` | 0.2.1 | Scans new text with the gitleaks 8.30.1 default rules before Edit, MultiEdit, Write, NotebookEdit, Bash and Monitor | Blocks fixed-shape tokens, asks for the rest |
| `code-quality-hooks` | 0.4.0 | Cognitive complexity over 15, functions over 80 lines, oversized files, hotspots, duplicated code | Advises after each edit; duplication blocks the end of a turn once |
| `change-health` | 0.5.0 | A change spread over more than 5 folders, a missing co-changed file, production code grown without a test | Blocks the end of a turn once |
| `learning-loop` | 0.4.0 | Turns the event log of the other plugins into short per-repo lessons a person approves | Session-start notice and a skill |

Forces at play:

- **Supply chain.** The hooks run third-party Python on every edit, on machines that hold CPP
  source. Installing from the upstream URL follows upstream HEAD.
- **Maturity.** The plugins were built in November and December 2026, are all 0.x, and one
  check (flailing) is labelled experimental.
- **Calibration.** The upstream limits were measured on a Python scripts folder and one
  TypeScript library, not on multi-module Java CQRS services. A single command in a
  `cpp-context-*` repo touches several modules, so the 5-folder limit of `change-health` is
  likely to fire routinely until it is tuned.
- **Overlap.** `block-secrets.sh` already blocks secrets, with Azure-specific patterns,
  password assignments and prompt scanning that `secret-guard` does not have. `secret-guard`
  covers Bash, Monitor and NotebookEdit, which `block-secrets.sh` does not.
- **Gates.** `change-health` and the duplication check block the end of a turn and tell the
  agent to keep working. The pipeline tells the agent to stop and report at a human gate.
  `enforce-gate.sh` still blocks any gated write, so this is friction, not a bypass.
- **Dependencies.** The plugins need Python 3.9+. `code-quality-hooks` installs lizard 1.26.1
  from PyPI on first use.
- **Maintenance.** This repo keeps `.claude/` and `plugin-draft/` in step, checked in CI.
  Copying in about 8,700 lines of Python and their tests would double that burden and need
  the upstream GitLab CI ported to GitHub Actions.

The review was a read of the upstream README, manifests, hook wiring and contributor rules,
and a text search of the scripts for network calls (none found). It was not a line-by-line
security audit, and nothing was run.

## Decision

We will pilot `secret-guard` and `code-quality-hooks` as **optional companion plugins**,
installed from an **HMCTS-controlled mirror pinned to a reviewed commit**. We will not copy
their code into `hmcts-sdlc-orchestrator`, and we will not add them to `enabledPlugins` in this
repo during the pilot.

- `block-secrets.sh` stays. `secret-guard` runs alongside it, not instead of it.
- `change-health` is deferred until its folder limit and test patterns are set for CQRS module
  layouts, using what the pilot shows.
- `learning-loop` is deferred until the pilot has produced an event log worth learning from. It
  adds an import line and lessons files to each repo's `CLAUDE.md`, which is a per-repo
  decision.
- The mirror is updated only by a person, after reviewing the upstream diff.
- lizard is installed from an approved package index, through
  `CODE_QUALITY_HOOKS_PIP_OPTIONS` or pip's own settings.

The pilot is reviewed at its end, and this ADR is then accepted, amended or superseded.

## Options considered

| Option | Pros | Cons |
|--------|------|------|
| **A. Optional companions from a pinned HMCTS mirror (chosen)** | Reviewed code only; upgrade is a deliberate step; no change to this repo's mirror or CI; easy to remove (`/plugin uninstall`) | Someone must own the mirror and review upstream changes; opt-in means uneven use across the team |
| B. Copy the code into `hmcts-sdlc-orchestrator` | One install; HMCTS owns the code | Large maintenance cost in two trees; upstream fixes merged by hand; we own bugs in code we did not write |
| C. Install directly from the upstream GitLab marketplace | No setup | Unreviewed code runs on developer machines after every upstream push; no pinning |
| D. Enable for everyone through `enabledPlugins` | Even coverage | Forces an unproven 0.x tool and its Python dependency on every user before limits are tuned |
| E. Do nothing | No new risk or dependency | Code quality is still found late, at Stage 6; Bash commands stay unscanned for secrets |
| F. Build the same checks ourselves | Full control; limits fit CPP from the start | Weeks of work to repeat what exists under an MIT licence |

## Consequences

Positive:

- The Stage 5 agent hears about complex, long or duplicated code in the same turn and can fix
  it before review.
- Secret scanning reaches shell commands, with a much wider rule set.
- The complexity limit of 15 is the SonarQube default, so the check moves an existing standard
  earlier, not a new one in.
- The pilot gives real numbers on noise, latency and token cost before any wider decision.

Negative:

- A real secret in a Write or Edit is blocked twice, with two different messages.
- More hooks run per tool call. Upstream states about 0,1 to 0,2 s per plugin per edit on
  macOS; this is not measured on our machines.
- Each flag costs tokens (upstream states about 626 per complexity flag).
- `.claude/hooks-events/` in each pilot repo holds up to 30 lines of code per flag. It is
  local and git-excluded, and without `learning-loop` it is never trimmed.
- Terraform, Helm YAML, Liquibase XML and shell are not measured, so those repos gain only
  `secret-guard`.
- The mirror needs an owner.

Follow-up actions:

1. Create the mirror and pin it to a commit after a security review of the two plugins.
2. Agree the pilot repos, length and success measures (see open questions).
3. Document the opt-in install in the plugin README.
4. At the end of the pilot, record the findings and update this ADR.

## Open questions

These are not decided, and nothing in this ADR should be read as answering them.

- Who owns the mirror, and where does it live?
- Which approval does HMCTS need for third-party tooling that runs code on developer machines?
- Which repos take part, and for how long? Suggested: one Java context service and one Angular
  UI repo, for two sprints.
- What counts as success? Suggested: the share of flags the agent resolved in the same turn,
  the number of false positives reported by developers, and no complaint about hook latency.
- Which package index is approved for the lizard install?
- May the local event log, which holds code excerpts, stay on developer machines without a
  retention rule?

## Compliance notes

- **Licence.** MIT, including the bundled gitleaks rules (MIT, with their licence text). lizard
  is MIT.
- **Data.** The hooks make no network calls and send no telemetry, by upstream's statement and
  a text search of the scripts; the one exception is the lizard install from a package index.
  This needs confirming in the security review before the mirror is pinned.
- **Secrets.** `secret-guard` logs the rule and the file, never the value. It does not replace
  the rule that secrets, connection strings and SAS tokens are not permitted in code or config.
- **PII and case data.** The plugins do not check for PII. `block-pii.sh` stays the control.
  The event log can hold code excerpts, so it must not be committed or shared from a repo whose
  code or fixtures could hold case data.
- **Accessibility.** No user-facing output; not applicable.
