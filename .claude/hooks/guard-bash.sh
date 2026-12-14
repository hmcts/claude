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

# Most checks run on a normalised view of the command, one command per line.
# normalise reads the command left to right, the way a shell does:
#  1. a backslash-newline continuation is joined;
#  2. a quoted single token ("main", '+main', "$HOME") loses its quotes;
#  3. any other quoted string (a commit message, a SQL statement) becomes the
#     placeholder _Q_, so words inside it are never mistaken for flags or
#     targets - unless it is the script given to `sh -c` / `bash -c` / `eval`,
#     which is normalised in turn and checked like any other command;
#  4. a here-document body is dropped, unless it is fed to a shell.
# Whichever quote opens first wins, so an apostrophe inside "it's" does not
# pair up with a later one and hide the commands in between.
SHELL_C='(^|[[:space:];&|()/])((ba|z|da|k)?sh[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*c|eval)[[:space:]]+$'
SHELL_IN='(^|[[:space:];&|()/])(ba|z|da|k)?sh([[:space:]][^;&|()]*)?$'
HEREDOC='^<(-?)[ 	]*(["'"'"']?)([A-Za-z_][A-Za-z0-9_.-]*)["'"'"']?'
META='[[:space:];&|()`<>]'
STOP=$'["\'\\\\<\n]*'

normalise() {
  local LC_ALL=C
  local rest="$1" out="" run c body part line delim strip keep hbody
  local pend_delim="" pend_strip="" pend_keep=""
  while [[ -n "$rest" ]]; do
    run="${rest%%$STOP}"
    out+="$run"; rest="${rest:${#run}}"
    [[ -z "$rest" ]] && break
    c="${rest:0:1}"; rest="${rest:1}"
    case "$c" in
      \\)
        if [[ "${rest:0:1}" == $'\n' ]]; then rest="${rest:1}"
        else out+="\\${rest:0:1}"; rest="${rest:1}"; fi
        continue ;;
      \')
        body="${rest%%\'*}"; rest="${rest:${#body}}"; rest="${rest:1}" ;;
      \")
        body=""
        while :; do
          part="${rest%%[\"\\]*}"
          body+="$part"; rest="${rest:${#part}}"
          [[ -z "$rest" ]] && break
          if [[ "${rest:0:1}" == '"' ]]; then rest="${rest:1}"; break; fi
          body+="${rest:1:1}"; rest="${rest:2}"      # backslash escape
        done ;;
      '<')
        if [[ "${rest:0:2}" == "<<" ]]; then out+=" "; rest="${rest:2}"       # here-string
        elif [[ "$rest" =~ $HEREDOC ]]; then
          pend_delim="${BASH_REMATCH[3]}"; pend_strip="${BASH_REMATCH[1]}"; pend_keep=""
          [[ "${out##*$'\n'}" =~ $SHELL_IN ]] && pend_keep=1
          rest="${rest:${#BASH_REMATCH[0]}}"; out+=" "
        else out+="<"; fi
        continue ;;
      $'\n')
        out+=$'\n'
        if [[ -n "$pend_delim" ]]; then
          hbody=""
          while [[ -n "$rest" ]]; do
            line="${rest%%$'\n'*}"; rest="${rest:${#line}}"; rest="${rest:1}"
            [[ -n "$pend_strip" ]] && while [[ "${line:0:1}" == $'\t' ]]; do line="${line:1}"; done
            [[ "$line" == "$pend_delim" ]] && break
            hbody+="$line"$'\n'
          done
          [[ -n "$pend_keep" ]] && out+="$(normalise "$hbody")"$'\n'
          pend_delim=""
        fi
        continue ;;
    esac
    # A quoted string has just been read into $body.
    if [[ ! "$body" =~ $META ]]; then out+="$body"
    elif [[ "$out" =~ $SHELL_C ]]; then out+=$'\n'"$(normalise "$body")"$'\n'
    else out+="_Q_"; fi
  done
  printf '%s\n' "$out"
}

# Redirections are then removed (a file after > or < is not an argument of the
# command), and the command is split at ; & | ( ) and backticks. Each rule has
# to match within one command, so a flag in one command and a branch name in
# the next do not combine into a false match.
view="$(normalise "$cmd" \
  | sed -E -e 's/(^|[[:space:]])[0-9]+([<>])/\1\2/g' \
           -e 's/[<>]+&?[[:space:]]*[^[:space:];|&()`]*/ /g' \
  | tr ';|&()`' '\n\n\n\n\n\n')"

# Lower-cased copy for the prod/live rules, with non-prod / non-live names
# (cpp-non-prod-aks) neutralised so they are not read as prod.
nonprod() { tr 'A-Z' 'a-z' | sed -E 's/non[-_]?(production|prod|live)/nonp/g'; }
lview="$(nonprod <<<"$view")"
lcmd="$(nonprod <<<"$cmd")"

has()  { grep -E -q  -- "$1" <<<"$view"; }
hasi() { grep -E -iq -- "$1" <<<"$view"; }
hasl() { grep -E -q  -- "$1" <<<"$lview"; }

# End of a flag or target: whitespace or end of command.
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

# Prod / live AKS or kubectl (non-prod / non-live names are not prod)
grep -E -q 'kubectl[[:space:]].*--context[= ][^[:space:]]*\b(prod|production|live)\b' <<<"$lcmd" && block "kubectl against prod context" "Claude must not run kubectl against prod/live clusters."
grep -E -q 'kubectl[[:space:]]+config[[:space:]]+(use-context|set-context)[[:space:]]+[^[:space:]]*\b(prod|production|live)\b' <<<"$lcmd" && block "kubectl against prod context" "Claude must not switch kubectl to prod/live clusters."
grep -E -q 'az[[:space:]]+aks[[:space:]].*\b(prod|live|production)\b' <<<"$lcmd" && block "az aks targeting prod" "Production AKS operations require human-driven workflows, not Claude."

# Prod DB connections (heuristic: the host contains prod/live). The client
# must be the command being run, and prod/live must be in the host: a -h /
# --host value, a connection URL, a host= setting, or PGHOST / MYSQL_HOST.
# A path, search term or message that merely mentions them is not a match.
DBC="${PRE}([^[:space:]]*/)?(psql|pg_dump|pg_restore|pgcli|mysql|mysqldump)[[:space:]]"
db_block() { block "DB connection to prod/live" "Do not connect Claude to production databases."; }
hasl "${DBC}(.*[[:space:]])?(-h[[:space:]]*|--host[=[:space:]]+)[^[:space:]]*\\b(prod|live)\\b" && db_block
hasl "${DBC}.*(://|host=)[^[:space:]]*\\b(prod|live)\\b"                                       && db_block
hasl "(^|[[:space:]])(pghost|mysql_host)=[^[:space:]]*\\b(prod|live)\\b"                        && db_block
hasl "(jdbc:(postgresql|mysql)|postgres(ql)?)://[^[:space:]]*\\b(prod|live)\\b"                 && db_block
# A quoted connection string ("host=... user=...") is not in the view, so look in the raw command.
if hasl "$DBC" && grep -E -q -- "host=[^[:space:]\"']*\\b(prod|live)\\b" <<<"$lcmd"; then db_block; fi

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
