#!/usr/bin/env bash
# Helpers shared by publish.sh, auth.sh and get.sh; sourced, not run.

fail() {
  echo "::error::$*" >&2
  exit 1
}

# Splits a string into words with shell-like quoting (no expansion, no command
# substitution) and appends them to the array named by $1.
split_words() {
  local __name="$1" __input="$2" __word
  case "$__input" in
    *[![:space:]]*) ;;
    *) return 0 ;;
  esac
  while IFS= read -r -d '' __word; do
    eval "$__name+=(\"\$__word\")"
  done < <(printf '%s\n' "$__input" | xargs printf '%s\0')
}

is_true() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    true | yes | 1 | on) return 0 ;;
    false | no | 0 | off | "") return 1 ;;
    *) fail "expected true or false, got '$1'" ;;
  esac
}

# Trims leading and trailing white space.
trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  printf '%s' "${value%"${value##*[![:space:]]}"}"
}

# A registry URL with userinfo (https://<login>:<password>@host/) carries the token.
url_has_credentials() {
  [[ "${REGISTRY_URL:-}" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*@ ]]
}

# Chooses how sreg authenticates and appends the flags to the array named by $1: the
# `token` input (REGISTRY_TOKEN), the credentials of the registry URL, or, without either,
# the job's OIDC token (`--oidc`, plus the project flag named by $2 with
# INPUT_OIDC_PROJECT). Unsets an empty REGISTRY_TOKEN so that sreg does not see it.
auth_flags() {
  local __name="$1" __project_flag="$2"
  if [ -z "${REGISTRY_TOKEN:-}" ] && url_has_credentials; then
    unset REGISTRY_TOKEN
    [ -z "${INPUT_OIDC_PROJECT:-}" ] || fail "'oidc-project' applies only to OIDC, not to credentials in 'registry'"
  elif [ -z "${REGISTRY_TOKEN:-}" ]; then
    unset REGISTRY_TOKEN
    [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] ||
      fail "no token given and no OIDC token available: grant the job 'permissions: id-token: write' or pass 'token'"
    eval "$__name+=(--oidc)"
    if [ -n "${INPUT_OIDC_PROJECT:-}" ]; then
      eval "$__name+=(\"\$__project_flag\" \"\$INPUT_OIDC_PROJECT\")"
    fi
  else
    [ -z "${INPUT_OIDC_PROJECT:-}" ] || fail "'oidc-project' applies only without 'token'"
  fi
}

# Prints a path in the form the sreg binary takes: a Windows path on Windows runners.
native_path() {
  if command -v cygpath > /dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s' "$1"
  fi
}

# Escapes a value for the message of a workflow command (`::warning::…`).
escape_data() {
  local value="$1"
  value="${value//\%/%25}"
  value="${value//$'\r'/%0D}"
  printf '%s' "${value//$'\n'/%0A}"
}

# Hides a value in the log from here on.
mask() {
  printf '::add-mask::%s\n' "$(escape_data "$1")"
}

# Writes `name=value` to $GITHUB_OUTPUT; a multi-line value as a heredoc.
set_output() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  local name="$1" value="$2" delimiter
  case "$value" in
    *$'\n'*)
      delimiter="EOF_$RANDOM$RANDOM$RANDOM"
      printf '%s<<%s\n%s\n%s\n' "$name" "$delimiter" "$value" "$delimiter" >> "$GITHUB_OUTPUT"
      ;;
    *) printf '%s=%s\n' "$name" "$value" >> "$GITHUB_OUTPUT" ;;
  esac
}

# Fails unless the installed sreg is at least version $1 (`X.Y.Z`), which $2 needs. A
# prerelease of that version is accepted.
require_sreg() {
  local minimum="$1" feature="$2" installed
  local pattern='^([0-9]+)\.([0-9]+)\.([0-9]+)([-+].*)?$'
  # `sreg --version` prints `sreg <version>`.
  installed="$(sreg --version | awk 'NR == 1 { print $2 }' | tr -d '\r')"
  [[ "$installed" =~ $pattern ]] ||
    fail "$feature needs sreg v$minimum or newer, but the version of the installed sreg is unknown"
  local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
  local min_major min_minor min_patch
  IFS=. read -r min_major min_minor min_patch <<< "$minimum"
  if ((major != min_major)); then
    ((major > min_major)) && return 0
  elif ((minor != min_minor)); then
    ((minor > min_minor)) && return 0
  elif ((patch >= min_patch)); then
    return 0
  fi
  fail "$feature needs sreg v$minimum or newer, but v$installed is installed: set the input 'sreg-version' to v$minimum or newer"
}

# Prints the command about to run, quoted.
print_command() {
  printf 'Running:'
  printf ' %q' "$@"
  printf '\n'
}
