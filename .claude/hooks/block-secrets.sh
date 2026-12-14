#!/usr/bin/env bash
# Block prompts / file edits that contain likely secrets.
# Wired to UserPromptSubmit and PreToolUse:Write|Edit.
# Exit 2 + stderr -> Claude Code blocks the action and shows the reason.

set -euo pipefail

[[ "${CPP_HOOKS_DISABLE:-0}" == "1" ]] && exit 0

input="$(cat)"
event="$(jq -r '.hook_event_name // empty' <<<"$input")"

case "$event" in
  UserPromptSubmit)
    text="$(jq -r '.prompt // empty' <<<"$input")"
    where="prompt"
    ;;
  PreToolUse)
    tool="$(jq -r '.tool_name // empty' <<<"$input")"
    case "$tool" in
      Write)  text="$(jq -r '.tool_input.content // empty'    <<<"$input")"; where="Write content" ;;
      Edit)   text="$(jq -r '.tool_input.new_string // empty' <<<"$input")"; where="Edit new_string" ;;
      *)      exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac

[[ -z "$text" ]] && exit 0

# Patterns: secret-shaped strings we never want pasted.
# Each entry: "label::regex". Regexes are POSIX ERE: inside [...] use
# [[:space:]], not \s (which there means a literal backslash or 's').
# A bare Key Vault endpoint is allowed: the Key Vault starter recommended in
# azure-sdk-guide.md needs it in config, and it grants nothing without RBAC.
patterns=(
  "Azure Key Vault secret URI::[a-z0-9-]+\\.vault\\.azure\\.net(:[0-9]+)?/+secrets/"
  "Azure Storage key::AccountKey=[A-Za-z0-9+/=]{40,}"
  "Azure SharedAccessKey::SharedAccessKey=[A-Za-z0-9+/=]{20,}"
  "Azure SAS token::[?&]sig=[A-Za-z0-9%]{20,}"
  "Azure connection string::DefaultEndpointsProtocol=https;AccountName="
  "Azure SP secret env::AZURE_CLIENT_SECRET\\s*=\\s*\\S+"
  "Service principal password::--password[= ][A-Za-z0-9~._-]{16,}"
  "JWT::eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}"
  "Private key block::-----BEGIN (RSA |EC |OPENSSH |PGP |DSA )?PRIVATE KEY-----"
  "PEM certificate body::-----BEGIN CERTIFICATE-----"
  "Kubeconfig marker::client-certificate-data:|client-key-data:"
  "AWS access key::AKIA[0-9A-Z]{16}"
  "GitHub PAT::gh[pousr]_[A-Za-z0-9]{30,}"
  "GitHub fine-grained PAT::github_pat_[A-Za-z0-9_]{30,}"
  "Anthropic API key::sk-ant-[A-Za-z0-9_-]{20,}"
  "Atlassian API token::ATATT[A-Za-z0-9_=-]{20,}"
  "Entra client secret::(^|[^A-Za-z0-9_~.-])[A-Za-z0-9_.-]{3}[A-Za-z0-9]Q~[A-Za-z0-9_~.-]{31,}"
  "Slack token::xox[baprs]-[A-Za-z0-9-]{10,}"
  "DB connection w/ creds::(postgres(ql)?|jdbc:postgresql|mysql|jdbc:mysql)://[^/[:space:]:]+:[^@[:space:]]+@"
)

# Matched case-insensitively, so PASSWORD / DB_PASSWORD env vars are caught.
# Complete placeholders - ${NAME} and {{ ... }} - are removed from the text
# before these patterns run (see below), so a value that is only a placeholder
# is allowed, while a secret that merely starts with $ or { is still blocked.
# The unquoted form must be the whole line, so code such as
# `this.password = password;` is not mistaken for config; a trailing
# `# comment` is allowed after the value.
patterns_nocase=(
  "Generic password assignment::(password|passwd|pwd)['\"]?[[:space:]]*[:=][[:space:]]*['\"][^'\"]{8,}['\"]"
  "Unquoted password in config::^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_.-]*(password|passwd|pwd)[[:space:]]*[:=][[:space:]]*[^'\"[:space:]][^[:space:];()]{7,}([[:space:]]+#.*)?[[:space:]]*\$"
)

scan() {
  local flags="$1"; shift
  local p label regex
  for p in "$@"; do
    label="${p%%::*}"
    regex="${p#*::}"
    if grep -E $flags -q -- "$regex" <<<"$text"; then
      cat >&2 <<EOF
[block-secrets] Blocked $where: matched pattern "$label".

CPP rule: never paste secrets into Claude. See:
  https://tools.hmcts.net/confluence/pages/viewpage.action?pageId=1969095323

If this is a false positive, redact the value or set CPP_HOOKS_DISABLE=1 for this session.
EOF
      exit 2
    fi
  done
}

scan "" "${patterns[@]}"

# Drop complete placeholders, then look for password assignments in what is
# left. ${NAME} takes a plain name only: ${NAME:default} keeps its default
# value in view, because that default can itself be a secret.
text="$(sed -E 's/\$\{[A-Za-z_][A-Za-z0-9_.-]*\}//g; s/\{\{[^{}]*\}\}//g' <<<"$text")"
scan -i "${patterns_nocase[@]}"

exit 0
