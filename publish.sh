#!/usr/bin/env bash
# Runs `sreg <ecosystem> publish --json` with the action's inputs (INPUT_* variables)
# and writes the `name`, `version`, `url` and `skipped` outputs to $GITHUB_OUTPUT.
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
  composer | npm | cargo | nuget | generic | swift | maven | oci) ;;
  "") fail "the input 'ecosystem' is required" ;;
  *) fail "unknown ecosystem '$ecosystem' (composer, npm, cargo, nuget, generic, swift, maven or oci)" ;;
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
only_for source "${INPUT_SOURCE:-}" oci
only_for from-registry "${INPUT_FROM_REGISTRY:-}" oci
only_for chart "${INPUT_CHART:-}" oci
only_for repository "${INPUT_REPOSITORY:-}" oci
only_for tags "${INPUT_TAGS:-}" oci
only_for image "${INPUT_IMAGE:-}" oci
only_for platform "${INPUT_PLATFORM:-}" oci
no_referrers=""
if is_true "${INPUT_NO_REFERRERS:-false}"; then no_referrers=true; fi
only_for no-referrers "$no_referrers" oci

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

# A path that sreg cannot mistake for a flag.
path_argument() {
  case "$1" in
    -*) printf './%s' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

# Appends the arguments of `sreg oci publish` to cmd: the image comes from exactly one of
# `source`, `from-registry` and `chart`, and goes to `repository`.
oci_arguments() {
  local repository version tag sources=0 named=false
  for value in "${INPUT_SOURCE:-}" "${INPUT_FROM_REGISTRY:-}" "${INPUT_CHART:-}"; do
    [ -z "$value" ] || sources=$((sources + 1))
  done
  [ "$sources" -gt 0 ] || fail "oci: one of the inputs 'source', 'from-registry' and 'chart' is required"
  [ "$sources" -eq 1 ] || fail "oci: the inputs 'source', 'from-registry' and 'chart' cannot be combined"
  repository="$(trim "${INPUT_REPOSITORY:-}")"
  case "$repository" in
    "") fail "oci: the input 'repository' is required" ;;
    -*) fail "oci: the input 'repository' must not start with '-'" ;;
    *:*) named=true ;;
  esac
  [ -z "${INPUT_TAG_PREFIX:-}" ] || fail "oci: 'tag-prefix' is not supported, pass 'version'"
  [ -z "${INPUT_ARGS:-}" ] || fail "oci: 'args' is not supported, there is no packaging tool; use 'extra-flags' for flags of sreg"
  if [ -n "${INPUT_IMAGE:-}" ] && [ -z "${INPUT_SOURCE:-}" ]; then
    fail "oci: the input 'image' needs 'source'"
  fi
  if [ -n "${INPUT_CHART:-}" ]; then
    [ -z "${INPUT_PLATFORM:-}" ] || fail "oci: the input 'platform' cannot be combined with 'chart'"
    [ -z "$no_referrers" ] || fail "oci: the input 'no-referrers' cannot be combined with 'chart'"
  fi

  if [ -n "${INPUT_SOURCE:-}" ]; then
    cmd+=("$(path_argument "$INPUT_SOURCE")" "$repository")
  elif [ -n "${INPUT_FROM_REGISTRY:-}" ]; then
    cmd+=(--from-registry "$INPUT_FROM_REGISTRY" "$repository")
  else
    cmd+=(--chart "$(path_argument "$INPUT_CHART")" "$repository")
  fi
  version="${INPUT_VERSION:-}"
  if [ -n "$version" ]; then
    # Any name can be a version here (`vendor-1`), so drop the `v` only of v<semver>.
    if [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-_+].*)?$ ]]; then version="${version#v}"; fi
    cmd+=(--version "$version")
    named=true
  fi
  while IFS= read -r tag || [ -n "$tag" ]; do
    tag="$(trim "$tag")"
    [ -z "$tag" ] && continue
    cmd+=(--tag "$tag")
    named=true
  done < <(printf '%s\n' "${INPUT_TAGS:-}" | tr ',' '\n')
  # A chart and an image reference carry a version of their own; a layout does not.
  if [ "$named" = false ] && [ -n "${INPUT_SOURCE:-}" ] && [ -z "${INPUT_EXTRA_FLAGS:-}" ]; then
    fail "oci: nothing names the image: pass 'version', 'tags' or a tag in 'repository'"
  fi
  [ -z "${INPUT_IMAGE:-}" ] || cmd+=(--image "$INPUT_IMAGE")
  [ -z "${INPUT_PLATFORM:-}" ] || cmd+=(--platform "$INPUT_PLATFORM")
  [ -z "$no_referrers" ] || cmd+=(--no-referrers)
}

cmd=(sreg "$ecosystem" publish --json)

if [ "$ecosystem" = generic ]; then
  [ -n "${INPUT_PACKAGE:-}" ] || fail "generic: the input 'package' (the package name) is required"
  [ -n "${INPUT_VERSION:-}" ] || fail "generic: the input 'version' is required"
  [ -z "${INPUT_TAG_PREFIX:-}" ] || fail "generic: 'tag-prefix' is not supported, pass 'version'"
  cmd+=("$INPUT_PACKAGE" "${INPUT_VERSION#v}")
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
elif [ "$ecosystem" = oci ]; then
  oci_arguments
  require_sreg 0.7.0 "the ecosystem 'oci'"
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

set_output name "$name"
set_output version "$version"
set_output url "$url"
set_output skipped "$skipped"
