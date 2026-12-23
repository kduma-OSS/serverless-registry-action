#!/usr/bin/env bash
# Runs `sreg dev-version --json` in the directory `path` with the action's inputs (INPUT_*
# variables) and writes the `version`, `channel`, `base`, `number` and `sha` outputs to
# $GITHUB_OUTPUT. No registry is contacted.
set -euo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cmd=(sreg dev-version --json)
channel="$(trim "${INPUT_CHANNEL:-}")"
dev_base="$(trim "${INPUT_DEV_BASE:-}")"
build_number="$(trim "${INPUT_BUILD_NUMBER:-}")"
[ -z "$channel" ] || cmd+=(--channel "$channel")
[ -z "$dev_base" ] || cmd+=(--dev-base "$dev_base")
[ -z "$build_number" ] || cmd+=(--build-number "$build_number")
[ -z "${INPUT_TAG_PREFIX:-}" ] || cmd+=(--tag-prefix "$INPUT_TAG_PREFIX")

require_dev_sreg
dir="${INPUT_PATH:-.}"
cd "$dir" || fail "the input 'path' is not a directory: $dir"

print_command "${cmd[@]}"
result="$("${cmd[@]}")"
printf '%s\n' "$result"

# `tr` drops the carriage returns jq prints on Windows.
field() { jq -r "$1" <<< "$result" | tr -d '\r'; }
version="$(field '.version // empty')"
[ -n "$version" ] || fail "sreg printed no version"
for name in version channel base number sha; do
  set_output "$name" "$(field ".$name // empty")"
done
