#!/usr/bin/env bash
# Block dangerous shell invocations: hook bypass, force-push to main, prod cluster/DB access.
# Wired to PreToolUse:Bash.

set -euo pipefail

[[ "${CPP_HOOKS_DISABLE:-0}" == "1" ]] && exit 0

input="$(cat)"
[[ "$(jq -r '.hook_event_name // empty' <<<"$input")" == "PreToolUse" ]] || exit 0
[[ "$(jq -r '.tool_name // empty'       <<<"$input")" == "Bash" ]]       || exit 0

cmd="$(jq -r '.tool_input.command // empty' <<<"$input")"
[[ -z "$cmd" ]] && exit 0

block() {
  local label="$1" reason="$2"
  cat >&2 <<EOF
[guard-bash] Blocked: $label

$reason

CPP rule: see https://tools.hmcts.net/confluence/pages/viewpage.action?pageId=1969095323
Override (single session) with CPP_HOOKS_DISABLE=1 only if you understand the consequences.
EOF
  exit 2
}

# Most checks run on a normalised view of the command, one command per line:
#  1. a quoted single token ("main", '+main', "$HOME") loses its quotes;
#  2. any other quoted string (a commit message, a SQL statement) is dropped,
#     so words inside it are never mistaken for flags or targets;
#  3. the command is split at ; & | ( ) and backticks.
# (The pipelines below end in a grep that reads all its input, not grep -q,
# so an early exit cannot fail the pipeline under `set -o pipefail`.)
# Each rule then has to match within one command, so a flag in one command
# and a branch name in the next do not combine into a false match.
view="$(printf '%s\n' "$cmd" \
  | sed -E -e 's/"([^"[:space:];&|()`<>]*)"/\1/g' \
           -e "s/'([^'[:space:];&|()\`<>]*)'/\\1/g" \
           -e 's/"[^"]*"/ /g' \
           -e "s/'[^']*'/ /g" \
  | tr ';|&()`' '\n\n\n\n\n\n')"

has()  { grep -E -q  -- "$1" <<<"$view"; }
hasi() { grep -E -iq -- "$1" <<<"$view"; }

# End of a flag or target: whitespace, end of command, or a redirect.
T='($|[[:space:]<>])'
# `git`, then any global options (-C <dir>, -c <k=v>, --no-pager ...), up to the subcommand.
GIT='(^|[[:space:]])git[[:space:]]+((-[cC][[:space:]]+[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?)[[:space:]]+)*'
# Start of a command, allowing VAR=value prefixes and wrappers such as sudo.
PRE='^[[:space:]]*(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|sudo|command|exec|time|nohup|env)[[:space:]]+)*'

# Hook / signing bypass
has "(^|[[:space:]])--no-verify$T"                   && block "git --no-verify"               "Pre-commit/pre-push hooks must run."
has "(^|[[:space:]])--no-gpg-sign$T"                 && block "git --no-gpg-sign"             "Commit signing must not be bypassed."
has "(^|[[:space:]])--dangerously-skip-permissions$T" && block "--dangerously-skip-permissions" "Per-action approval is required on machines with CPP access."

# `git commit -n` is the short form of --no-verify, also inside a cluster such
# as -nm or -an. Only flags that take no value may come before the n, so
# -uno (--untracked-files=no) and -S<keyid> are not matched.
has "${GIT}commit([[:space:]].*)?[[:space:]]-[aeiopqsvz]*n[a-zA-Z]*$T" && block "git commit -n" "-n is --no-verify; pre-commit hooks must run."

# Repointing core.hooksPath skips the hooks without any --no-verify flag.
# Only `git -c core.hooksPath=...` and `git config core.hooksPath <value>`
# count; reading, unsetting or grepping for the setting does not.
hasi "(^|[[:space:]])git[[:space:]](.*[[:space:]])?(-c[[:space:]]+core\\.hookspath=|config[[:space:]]+([^[:space:]]+[[:space:]]+)*core\\.hookspath[[:space:]]+[^-[:space:]<>])" && block "git core.hooksPath override" "Pre-commit/pre-push hooks must run."

# Force-push to protected branches: --force, --force-with-lease, -f (alone or
# in a cluster such as -fu), or a +refspec - all within the same `git push`.
# The branch must be a whole ref (main, HEAD:main, +main, refs/heads/main),
# so feature branches such as feature/main-menu are not caught.
if grep -E -- "${GIT}push$T" <<<"$view" \
   | grep -E -- "(--force(-with-lease[^[:space:]]*)?$T|[[:space:]]-[a-zA-Z]*f[a-zA-Z]*$T|[[:space:]]\\+[^[:space:]]+)" \
   | grep -E -- "(^|[[:space:]:+]|refs/heads/)(main|master|develop|release/[A-Za-z0-9._/-]+)$T" >/dev/null; then
  block "git force-push to protected branch" "Force-pushing main/master/develop/release branches is not allowed."
fi

# Prod / live AKS or kubectl
grep -E -iq 'kubectl[[:space:]].*--context[= ][^[:space:]]*\b(prod|production|live)\b' <<<"$cmd" && block "kubectl against prod context" "Claude must not run kubectl against prod/live clusters."
grep -E -iq 'kubectl[[:space:]]+config[[:space:]]+(use-context|set-context)[[:space:]]+[^[:space:]]*\b(prod|production|live)\b' <<<"$cmd" && block "kubectl against prod context" "Claude must not switch kubectl to prod/live clusters."
grep -E -iq 'az[[:space:]]+aks[[:space:]].*\b(prod|live|production)\b'                  <<<"$cmd" && block "az aks targeting prod" "Production AKS operations require human-driven workflows, not Claude."

# Prod DB connections (heuristic: the host contains prod/live). The client
# must be the command being run, and prod/live must be in the host: a -h /
# --host value, a connection URL, a host= setting, or PGHOST / MYSQL_HOST.
# A path, search term or message that merely mentions them is not a match.
DBC="${PRE}([^[:space:]]*/)?(psql|pg_dump|pg_restore|pgcli|mysql|mysqldump)[[:space:]]"
db_block() { block "DB connection to prod/live" "Do not connect Claude to production databases."; }
hasi "${DBC}(.*[[:space:]])?(-h[[:space:]]*|--host[=[:space:]]+)[^[:space:]]*\\b(prod|live)\\b" && db_block
hasi "${DBC}.*(://|host=)[^[:space:]]*\\b(prod|live)\\b"                                       && db_block
hasi "(^|[[:space:]])(PGHOST|MYSQL_HOST)=[^[:space:]]*\\b(prod|live)\\b"                        && db_block
hasi "(jdbc:(postgresql|mysql)|postgres(ql)?)://[^[:space:]]*\\b(prod|live)\\b"                 && db_block
# A quoted connection string ("host=... user=...") is dropped from the view, so look in the raw command.
if hasi "$DBC" && grep -E -iq -- "host=[^[:space:]\"']*\\b(prod|live)\\b" <<<"$cmd"; then db_block; fi

# Recursive rm on a protected directory, as a whole target or as its whole
# contents (<dir>/ , <dir>/* , <dir>/.):
#  - / and the system directories, and anything directly inside one (/usr/local)
#  - a home directory (~, $HOME, /Users/<name>, /home/<name>) and anything
#    directly inside it (~/Documents, ~/cpp)
#  - a repo checkout directly under cpp/ (~/cpp/<repo>)
# Deeper paths, such as ~/cpp/<repo>/target or /tmp/build, are allowed.
# rm may be written with a path or a leading backslash (/bin/rm, \rm).
RM='(^|[[:space:]])\\?([^[:space:]]*/)?rm[[:space:]]'
REC='[[:space:]](-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)($|[[:space:]])'
CHILD='[^/[:space:]*]+'
HOMEDIR='(~|\$HOME|\$\{HOME\}|/Users/[^/[:space:]*]+|/home/[^/[:space:]*]+)'
SYSDIR="/(etc|usr|var|bin|sbin|lib|lib64|opt|System|Library|Applications|private|root|boot|dev|proc|sys|Users|home)(/${CHILD})?"
TARGET="[[:space:]](/|/\\*|/\\.|(${SYSDIR}|${HOMEDIR}(/${CHILD})?|${HOMEDIR}/cpp/${CHILD})(/|/\\*|/\\.)?)$T"
if grep -E -- "$RM" <<<"$view" | grep -E -- "$REC" | grep -E -- "$TARGET" >/dev/null; then
  block "rm -rf on workspace root" "Refusing destructive recursive delete of a root, home, system or workspace directory."
fi

exit 0
