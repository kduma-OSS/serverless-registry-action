#!/usr/bin/env bash
# Runs `sreg <ecosystem> publish --json` with the action's inputs (INPUT_* variables)
# and writes the `name`, `version`, `url`, `skipped` and `channel` outputs to $GITHUB_OUTPUT.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Rejects an input that the selected ecosystem does not take.
only_for() {
  local input="$1" value="$2"
  shift 2
  [ -z "$value" ] && return 0
  local eco
  for eco in "$@"; do
    [ "$eco" = "$ecosystem" ] && return 0
  done
  fail "the input '$input' does not apply to $ecosystem (only to: $*)"
}

ecosystem="$(printf '%s' "${INPUT_ECOSYSTEM:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
case "$ecosystem" in
  composer | npm | cargo | nuget | generic | swift | maven) ;;
  "") fail "the input 'ecosystem' is required" ;;
  *) fail "unknown ecosystem '$ecosystem' (composer, npm, cargo, nuget, generic, swift or maven)" ;;
esac
[ -n "${REGISTRY_URL:-}" ] || fail "the input 'registry' is required"

only_for path "${INPUT_PATH:-}" composer swift
only_for workspace "${INPUT_WORKSPACE:-}" npm
only_for package "${INPUT_PACKAGE:-}" cargo generic
only_for project "${INPUT_PROJECT:-}" nuget
only_for archive "${INPUT_ARCHIVE:-}" composer npm cargo nuget
only_for source-registry-index "${INPUT_SOURCE_REGISTRY_INDEX:-}" cargo
only_for from-dir "${INPUT_FROM_DIR:-}" maven
only_for coords "${INPUT_COORDS:-}" maven
only_for scope "${INPUT_SCOPE:-}" swift
only_for generic-files "${INPUT_GENERIC_FILES:-}" generic
only_for generic-labels "${INPUT_GENERIC_LABELS:-}" generic

if [ -n "${INPUT_SOURCE_REGISTRY_INDEX:-}" ] && [ -z "${INPUT_ARCHIVE:-}" ]; then
  fail "the input 'source-registry-index' needs 'archive'"
fi
if [ -n "${INPUT_ARCHIVE:-}" ]; then
  # An archive is described by its own manifest; the selectors below do not apply.
  for input in TAG_PREFIX PATH WORKSPACE PACKAGE PROJECT ARGS; do
    value="INPUT_$input"
    [ -z "${!value:-}" ] || fail "the input '$(printf '%s' "$input" | tr 'A-Z_' 'a-z-')' cannot be combined with 'archive'"
  done
fi

# A dev build: `dev`, or `channel`, which implies it.
channel="$(trim "${INPUT_CHANNEL:-}")"
dev_base="$(trim "${INPUT_DEV_BASE:-}")"
build_number="$(trim "${INPUT_BUILD_NUMBER:-}")"
dev=false
if is_true "${INPUT_DEV:-false}" || [ -n "$channel" ]; then dev=true; fi
if [ -n "${INPUT_VERSION:-}" ] && { [ "$dev" = true ] || [ -n "$dev_base$build_number" ]; }; then
  fail "the input 'version' cannot be combined with 'dev', 'channel', 'dev-base' or 'build-number': a dev build computes its version"
fi
if [ "$dev" = false ] && [ -n "$dev_base$build_number" ]; then
  fail "the inputs 'dev-base' and 'build-number' need 'dev: true' or 'channel'"
fi
if [ "$dev" = true ]; then require_dev_sreg; fi

cmd=(sreg "$ecosystem" publish --json)

if [ "$ecosystem" = generic ]; then
  [ -n "${INPUT_PACKAGE:-}" ] || fail "generic: the input 'package' (the package name) is required"
  [ "$dev" = true ] || [ -n "${INPUT_VERSION:-}" ] || fail "generic: the input 'version' is required"
  [ -z "${INPUT_TAG_PREFIX:-}" ] || fail "generic: 'tag-prefix' is not supported, pass 'version'"
  cmd+=("$INPUT_PACKAGE")
  # A dev build takes no version argument: every argument after the name is a file.
  [ "$dev" = true ] || cmd+=("${INPUT_VERSION#v}")
  files=()
  while IFS= read -r pattern || [ -n "$pattern" ]; do
    pattern="$(trim "$pattern")"
    [ -z "$pattern" ] && continue
    matched=0
    # Unquoted on purpose: expand the glob pattern.
    # shellcheck disable=SC2206
    for file in $pattern; do
      [ -e "$file" ] || continue
      files+=("$file")
      matched=1
    done
    [ "$matched" = 1 ] || fail "generic: no file matches '$pattern'"
  done <<< "${INPUT_GENERIC_FILES:-}"
  [ "${#files[@]}" -gt 0 ] || fail "generic: the input 'generic-files' is required"
  cmd+=("${files[@]}")
  while IFS= read -r label || [ -n "$label" ]; do
    label="$(trim "$label")"
    [ -z "$label" ] && continue
    case "$label" in
      *=*) cmd+=(--label "$label") ;;
      *) fail "generic: the label '$label' is not key=value" ;;
    esac
  done < <(printf '%s\n' "${INPUT_GENERIC_LABELS:-}" | tr ',' '\n')
else
  [ -z "${INPUT_VERSION:-}" ] || cmd+=(--version "${INPUT_VERSION#v}")
  [ -z "${INPUT_TAG_PREFIX:-}" ] || cmd+=(--tag-prefix "$INPUT_TAG_PREFIX")
  [ -z "${INPUT_ARCHIVE:-}" ] || cmd+=(--archive "$INPUT_ARCHIVE")
  [ -z "${INPUT_SOURCE_REGISTRY_INDEX:-}" ] || cmd+=(--source-registry-index "$INPUT_SOURCE_REGISTRY_INDEX")
  [ -z "${INPUT_PATH:-}" ] || cmd+=(--path "$INPUT_PATH")
  [ -z "${INPUT_WORKSPACE:-}" ] || cmd+=(--workspace "$INPUT_WORKSPACE")
  [ -z "${INPUT_PACKAGE:-}" ] || cmd+=(--package "$INPUT_PACKAGE")
  [ -z "${INPUT_PROJECT:-}" ] || cmd+=(--project "$INPUT_PROJECT")
  [ -z "${INPUT_FROM_DIR:-}" ] || cmd+=(--from-dir "$INPUT_FROM_DIR")
  [ -z "${INPUT_COORDS:-}" ] || cmd+=(--coords "$INPUT_COORDS")
  [ -z "${INPUT_SCOPE:-}" ] || cmd+=(--scope "$INPUT_SCOPE")
fi

if [ "$dev" = true ]; then
  cmd+=(--dev)
  [ -z "$channel" ] || cmd+=(--channel "$channel")
  [ -z "$dev_base" ] || cmd+=(--dev-base "$dev_base")
  [ -z "$build_number" ] || cmd+=(--build-number "$build_number")
fi

auth_flags cmd --oidc-project

if is_true "${INPUT_DRY_RUN:-false}"; then cmd+=(--dry-run); fi
if is_true "${INPUT_SKIP_EXISTING:-true}"; then cmd+=(--skip-existing); fi
split_words cmd "${INPUT_EXTRA_FLAGS:-}"

trailing=()
split_words trailing "${INPUT_ARGS:-}"
if [ "${#trailing[@]}" -gt 0 ]; then
  cmd+=(-- "${trailing[@]}")
fi

print_command "${cmd[@]}"

status=0
result="$("${cmd[@]}")" || status=$?
printf '%s\n' "$result"
if [ "$status" -ne 0 ]; then
  case "$status" in
    2) echo "::error::the version is already published (set skip-existing: true to ignore this)" >&2 ;;
    3) echo "::error::this sreg release is too old for the registry; raise sreg-version" >&2 ;;
  esac
  exit "$status"
fi

# `tr` drops the carriage returns jq prints on Windows.
field() { jq -r "$1" <<< "$result" | tr -d '\r'; }
name="$(field '.name // empty')"
version="$(field '.version // empty')"
url="$(field '.url // empty')"
skipped="$(field 'if .skipped == true then "true" else "false" end')"

channel="$(field '.channel // empty')"

set_output name "$name"
set_output version "$version"
set_output url "$url"
set_output skipped "$skipped"
set_output channel "$channel"
