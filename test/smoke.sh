#!/usr/bin/env bash
# Smoke test of install.sh and publish.sh without the network or a registry:
#
# - serves a fake sreg release (test/make-fake-release.sh) from a local HTTP server and
#   installs it with install.sh: the checksum is verified, the binary unpacked and its
#   directory written to $GITHUB_PATH; a wrong checksum, a missing release and an empty
#   sreg-version fail;
#   a second run reuses the installed release without downloading it;
# - runs publish.sh with the fake sreg on PATH for a composer dry run and checks the
#   arguments sreg got and the step outputs; an input of another ecosystem fails; for oci,
#   checks the arguments of every input, hostile values and the minimum sreg version;
# - runs auth.sh for composer, npm (with a scope), cargo (with the registry declaration),
#   oci (with a fake docker) and OIDC, and get.sh with and without `sole`, and checks the files and outputs.
#
# - runs install.sh as on a Windows runner (RUNNER_OS=Windows), which unpacks the zip.
#
# Needs bash, curl, python3, tar with xz and jq. Runs on Linux, macOS and Windows (Git
# Bash). Usage: test/smoke.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
python="$(command -v python3 || command -v python)"
# Under Git Bash install.sh writes Windows paths to GITHUB_PATH and the binary is sreg.exe.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) windows=true exe=sreg.exe ;;
  *) windows=false exe=sreg ;;
esac
# A path as auth.sh hands it to sreg and writes it to the outputs: a Windows path under Git Bash.
native() {
  if $windows; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}
work="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2> /dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

failures=0
pass() { echo "ok - $*"; }
fail() {
  echo "not ok - $*" >&2
  failures=$((failures + 1))
}

# --- A fake release on a local HTTP server -------------------------------------------
"$root/test/make-fake-release.sh" "$work/releases" v9.9.9
"$root/test/make-fake-release.sh" "$work/releases" v9.9.8
for sum in "$work"/releases/v9.9.8/*.sha256; do
  # A digest that matches no archive.
  echo "$(printf '0%.0s' $(seq 64)) *$(basename "${sum%.sha256}")" > "$sum"
done

"$python" -u -m http.server 0 --bind 127.0.0.1 --directory "$work/releases" \
  > "$work/server.log" 2>&1 &
server_pid=$!
port=""
for _ in $(seq 50); do
  port="$(sed -n 's/^Serving HTTP on .* port \([0-9][0-9]*\).*/\1/p' "$work/server.log")"
  [ -n "$port" ] && break
  sleep 0.2
done
[ -n "$port" ] || {
  cat "$work/server.log" >&2
  echo "the HTTP server did not start" >&2
  exit 1
}
releases_url="http://127.0.0.1:$port"

# Runs install.sh into a fresh RUNNER_TEMP; prints its output.
install() {
  rm -rf "$work/runner"
  mkdir -p "$work/runner"
  : > "$work/github_path"
  env RUNNER_TEMP="$work/runner" GITHUB_PATH="$work/github_path" \
    SREG_RELEASES_URL="$releases_url" SREG_VERSION="$1" \
    bash "$root/install.sh" > "$work/install.log" 2>&1
}

# --- install.sh ------------------------------------------------------------------------
if install 9.9.9; then
  bin_dir="$(head -n 1 "$work/github_path" | tr -d '\r')"
  if $windows; then bin_dir="$(cygpath -u "$bin_dir")"; fi
  if [ -x "$bin_dir/$exe" ] && [ "$("$bin_dir/$exe" --version)" = "sreg 9.9.9 (fake)" ] &&
    grep -q '^Checksum verified: ' "$work/install.log"; then
    pass "install.sh installs the release and adds it to GITHUB_PATH"
  else
    cat "$work/install.log" "$work/github_path" >&2
    fail "install.sh did not install the binary"
  fi
else
  cat "$work/install.log" >&2
  fail "install.sh failed for a valid release"
fi

# Installing the same release again into the same RUNNER_TEMP downloads nothing: the
# releases URL points at a closed port.
: > "$work/github_output"
if env RUNNER_TEMP="$work/runner" GITHUB_PATH="$work/github_path" \
  GITHUB_OUTPUT="$work/github_output" SREG_RELEASES_URL=http://127.0.0.1:9 SREG_VERSION=v9.9.9 \
  bash "$root/install.sh" > "$work/install.log" 2>&1 &&
  grep -q 'already installed' "$work/install.log" &&
  grep -qx 'version=v9.9.9' "$work/github_output" &&
  grep -Eq '^path=.*[/\\]sreg(\.exe)?$' "$work/github_output"; then
  pass "install.sh reuses an installed release and writes the outputs"
else
  cat "$work/install.log" "$work/github_output" >&2
  fail "install.sh did not reuse the installed release"
fi

# The Windows build: a zip with sreg.exe; the runner variables select it on any host.
rm -rf "$work/runner"
mkdir -p "$work/runner"
if env RUNNER_OS=Windows RUNNER_ARCH=X64 RUNNER_TEMP="$work/runner" \
  SREG_RELEASES_URL="$releases_url" SREG_VERSION=9.9.9 \
  bash "$root/install.sh" > "$work/install.log" 2>&1 &&
  grep -q 'x86_64-pc-windows-msvc' "$work/install.log" &&
  [ -n "$(find "$work/runner/sreg" -type f -name sreg.exe)" ]; then
  pass "install.sh unpacks the Windows zip"
else
  cat "$work/install.log" >&2
  fail "install.sh did not install the Windows build"
fi

# Exercise a Windows runner without unzip even on hosts that ship it. Git Bash
# cannot reliably create symlinks, so build the restricted PATH on Unix only.
if ! $windows; then
  tools="$work/tools"
  mkdir -p "$tools"
  for tool in awk bash chmod curl dirname env find head mkdir rm tr; do
    ln -s "$(command -v "$tool")" "$tools/$tool"
  done
  ln -s "$(command -v sha256sum || command -v shasum)" "$tools/"
  ln -s "$python" "$tools/python"
  if RUNNER_OS=Windows RUNNER_ARCH=X64 PATH="$tools" install 9.9.9 &&
    grep -q 'sreg 9.9.9 (fake)' "$work/install.log"; then
    pass "install.sh installs and runs the Windows binary without unzip"
  else
    cat "$work/install.log" >&2
    fail "install.sh did not install the Windows build without unzip"
  fi
fi

if install v9.9.8; then
  fail "install.sh accepted a checksum mismatch"
elif grep -q 'checksum mismatch' "$work/install.log"; then
  pass "install.sh rejects a checksum mismatch"
else
  cat "$work/install.log" >&2
  fail "install.sh failed without reporting the checksum mismatch"
fi

if install v1.0.0; then
  fail "install.sh accepted a missing release"
else
  pass "install.sh fails for a missing release"
fi

if install ""; then
  fail "install.sh accepted an empty sreg-version"
elif grep -q "sreg-version" "$work/install.log"; then
  pass "install.sh rejects an empty sreg-version"
else
  cat "$work/install.log" >&2
  fail "install.sh failed without naming sreg-version"
fi

# --- publish.sh ------------------------------------------------------------------------
# A directory with the fake sreg, independent of the install cases above.
mkdir -p "$work/bin"
cp "$root/test/fake-sreg" "$work/bin/sreg"
chmod +x "$work/bin/sreg"

# Runs publish.sh with only the given variables (and PATH) set.
publish() {
  : > "$work/github_output"
  rm -f "$work/sreg.log" "$work/sreg.log.nul" "$work/sreg.log.env"
  env -i PATH="$work/bin:$PATH" HOME="${HOME:-/tmp}" GITHUB_OUTPUT="$work/github_output" \
    FAKE_SREG_LOG="$work/sreg.log" "$@" \
    bash "$root/publish.sh" > "$work/publish.log" 2>&1
}

if publish INPUT_ECOSYSTEM=composer REGISTRY_URL=https://packages.example.com \
  REGISTRY_TOKEN=ci-acme-sdk:secret INPUT_PATH=packages/sdk INPUT_DRY_RUN=true \
  INPUT_SKIP_EXISTING=true INPUT_EXTRA_FLAGS="--label 'a b=c'" INPUT_ARGS=--no-dev; then
  expected="composer publish --json --path packages/sdk --dry-run --skip-existing --label a b=c -- --no-dev"
  actual="$(paste -sd' ' "$work/sreg.log")"
  outputs="$(cat "$work/github_output")"
  expected_outputs="$(printf 'name=acme/sdk\nversion=1.2.0\nurl=\nskipped=false')"
  if [ "$actual" != "$expected" ]; then
    fail "publish.sh passed: $actual (expected: $expected)"
  elif [ "$(sed -n 5p "$work/sreg.log")" != packages/sdk ] || [ "$(sed -n 9p "$work/sreg.log")" != "a b=c" ]; then
    fail "publish.sh split the arguments wrongly: $(cat "$work/sreg.log")"
  elif ! grep -qx 'REGISTRY_TOKEN=ci-acme-sdk:secret' "$work/sreg.log.env"; then
    fail "publish.sh did not pass REGISTRY_TOKEN: $(cat "$work/sreg.log.env")"
  elif [ "$outputs" != "$expected_outputs" ]; then
    fail "publish.sh wrote the outputs: $outputs"
  else
    pass "publish.sh runs a composer dry run and writes the outputs"
  fi
else
  cat "$work/publish.log" >&2
  fail "publish.sh failed for a composer dry run"
fi

if publish INPUT_ECOSYSTEM=composer REGISTRY_URL=https://packages.example.com \
  REGISTRY_TOKEN=ci-acme-sdk:secret INPUT_WORKSPACE=sdk; then
  fail "publish.sh accepted an npm input for composer"
elif grep -q "does not apply to composer" "$work/publish.log" && [ ! -e "$work/sreg.log" ]; then
  pass "publish.sh rejects an input of another ecosystem before running sreg"
else
  cat "$work/publish.log" >&2
  fail "publish.sh failed without naming the input"
fi

# Archive mode: --archive (and --source-registry-index) are passed to sreg, the project
# selectors are refused before sreg runs.
if publish INPUT_ECOSYSTEM=cargo REGISTRY_URL=https://packages.example.com \
  REGISTRY_TOKEN=ci-acme-sdk:secret INPUT_ARCHIVE=dist/acme-1.0.0.crate INPUT_VERSION=v1.0.0 \
  INPUT_SOURCE_REGISTRY_INDEX=sparse+https://old.example.com/index/ INPUT_SKIP_EXISTING=false; then
  expected="cargo publish --json --version 1.0.0 --archive dist/acme-1.0.0.crate --source-registry-index sparse+https://old.example.com/index/"
  actual="$(paste -sd' ' "$work/sreg.log")"
  if [ "$actual" = "$expected" ]; then
    pass "publish.sh passes --archive and --source-registry-index"
  else
    fail "publish.sh passed: $actual (expected: $expected)"
  fi
else
  cat "$work/publish.log" >&2
  fail "publish.sh failed for an archive"
fi

for rejected in "INPUT_ECOSYSTEM=npm INPUT_ARCHIVE=a.tgz INPUT_WORKSPACE=w|cannot be combined" \
  "INPUT_ECOSYSTEM=npm INPUT_ARCHIVE=a.tgz INPUT_TAG_PREFIX=v|cannot be combined" \
  "INPUT_ECOSYSTEM=nuget INPUT_ARCHIVE=a.nupkg INPUT_ARGS=-c|cannot be combined" \
  "INPUT_ECOSYSTEM=cargo INPUT_SOURCE_REGISTRY_INDEX=sparse+https://x/|needs 'archive'" \
  "INPUT_ECOSYSTEM=maven INPUT_ARCHIVE=a.jar|does not apply to maven" \
  "INPUT_ECOSYSTEM=npm INPUT_SOURCE_REGISTRY_INDEX=sparse+https://x/ INPUT_ARCHIVE=a.tgz|does not apply to npm"; do
  vars="${rejected%%|*}"
  message="${rejected#*|}"
  # shellcheck disable=SC2086
  if publish REGISTRY_URL=https://packages.example.com REGISTRY_TOKEN=t $vars; then
    fail "publish.sh accepted: $vars"
  elif grep -q "$message" "$work/publish.log" && [ ! -e "$work/sreg.log" ]; then
    pass "publish.sh rejects: $vars"
  else
    cat "$work/publish.log" >&2
    fail "publish.sh failed with the wrong message for: $vars"
  fi
done

# oci: the arguments are compared NUL-terminated, so that every value is seen to arrive as
# one argument.
# Usage: check_oci <description> <expected argument>... -- <variable>...
check_oci() {
  local description="$1" arguments=()
  shift
  while [ "$1" != -- ]; do
    arguments+=("$1")
    shift
  done
  shift
  if ! publish INPUT_ECOSYSTEM=oci REGISTRY_URL=https://packages.example.com \
    REGISTRY_TOKEN=t INPUT_SKIP_EXISTING=false "$@"; then
    cat "$work/publish.log" >&2
    fail "publish.sh failed for oci: $description"
    return 0
  fi
  printf '%s\0' oci publish --json "${arguments[@]}" > "$work/expected.nul"
  if cmp -s "$work/expected.nul" "$work/sreg.log.nul"; then
    pass "publish.sh oci: $description"
  else
    fail "publish.sh oci: $description: passed: $(tr '\0' '|' < "$work/sreg.log.nul")"
  fi
}

# Usage: reject_oci <message> <variable>...
reject_oci() {
  local message="$1"
  shift
  if publish INPUT_ECOSYSTEM=oci REGISTRY_URL=https://packages.example.com REGISTRY_TOKEN=t "$@"; then
    fail "publish.sh accepted oci with: $*"
  elif grep -qF -e "$message" "$work/publish.log" && [ ! -e "$work/sreg.log" ]; then
    pass "publish.sh rejects oci with: $*"
  else
    cat "$work/publish.log" >&2
    fail "publish.sh failed with the wrong message for oci with: $*"
  fi
}

check_oci "a layout with the version in the repository" \
  image.tar acme/api:1.4.2 \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api:1.4.2
check_oci "every input of a layout" \
  image.tar acme/api --version 1.4.2 --tag stable --tag prod --tag edge --image api \
  --no-referrers --dry-run --skip-existing --parallel 8 \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api INPUT_VERSION=v1.4.2 \
  INPUT_TAGS=$'stable, prod\n\n  edge\r\n' INPUT_IMAGE=api \
  INPUT_NO_REFERRERS=true INPUT_DRY_RUN=true INPUT_SKIP_EXISTING=true \
  INPUT_EXTRA_FLAGS="--parallel 8"
check_oci "tags without a version" image.tar acme/api --tag edge \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api INPUT_TAGS=edge
check_oci "a tag from extra-flags" image.tar acme/api --tag edge \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api INPUT_EXTRA_FLAGS="--tag edge"
check_oci "a prerelease version loses its v" image.tar acme/api --version 1.4.2-rc.1 \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api INPUT_VERSION=v1.4.2-rc.1
check_oci "a version that is not semver stays as it is" image.tar acme/api --version vendor-1 \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api INPUT_VERSION=vendor-1
check_oci "a copy from another registry" \
  --from-registry ghcr.io/acme/api:1.4.2 acme/api:1.4.2 --tag stable --platform linux/arm64 --no-referrers \
  -- INPUT_FROM_REGISTRY=ghcr.io/acme/api:1.4.2 INPUT_REPOSITORY=acme/api:1.4.2 \
  INPUT_TAGS=stable INPUT_PLATFORM=linux/arm64 INPUT_NO_REFERRERS=true
check_oci "a Helm chart" --chart dist/api.tgz acme/charts --tag stable \
  -- INPUT_CHART=dist/api.tgz INPUT_REPOSITORY=acme/charts INPUT_TAGS=stable
check_oci "an artifact for a published image" sbom.tar acme/api \
  -- INPUT_SOURCE=sbom.tar INPUT_REPOSITORY=acme/api
check_oci "a replaced signature" image.tar acme/api:1.4.2 --replace-signatures \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api:1.4.2 INPUT_REPLACE_SIGNATURES=true

# The credentials of the other registry: the password is only in the environment of sreg.
check_oci "a copy with credentials" --from-registry ghcr.io/acme/api:1.4.2 acme/api:1.4.2 \
  --from-username robot \
  -- INPUT_FROM_REGISTRY=ghcr.io/acme/api:1.4.2 INPUT_REPOSITORY=acme/api:1.4.2 \
  INPUT_FROM_USERNAME=robot INPUT_FROM_PASSWORD=$'pa%ss\n'
if ! grep -qxF 'SREG_FROM_PASSWORD=pa%ss' "$work/sreg.log.env" ||
  ! grep -qxF 'INPUT_FROM_PASSWORD=<unset>' "$work/sreg.log.env"; then
  fail "publish.sh passed the wrong source password: $(cat "$work/sreg.log.env")"
elif [ "$(grep -c 'pa%' "$work/publish.log")" != 1 ] ||
  ! grep -qxF '::add-mask::pa%25ss' "$work/publish.log"; then
  fail "publish.sh printed the source password: $(cat "$work/publish.log")"
else
  pass "publish.sh hands the source password over in the environment and masks it"
fi

# Another image or signature under the same name is skipped with a warning.
mismatch='{"skipped":true,"eco":"oci","name":"acme/api","version":"1.4.2","localDigest":"sha256:aa","storedDigest":"sha256:bb","digestMismatch":true,"referrers":[{"version":"sha256-aa.sig","digest":"sha256:cc","status":"skipped","storedDigest":"sha256:dd","digestMismatch":true},{"version":"other","digest":"sha256:ee","status":"published"}]}'
for case in "true|2" "false|0"; do
  result="${mismatch//\"digestMismatch\":true/\"digestMismatch\":${case%|*}}"
  if publish INPUT_ECOSYSTEM=oci REGISTRY_URL=https://packages.example.com REGISTRY_TOKEN=t \
    INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api:1.4.2 FAKE_SREG_RESULT="$result" &&
    [ "$(grep -c '^::warning::' "$work/publish.log")" = "${case#*|}" ] &&
    [ "$(cat "$work/github_output")" = "$(printf 'name=acme/api\nversion=1.4.2\nurl=\nskipped=true')" ]; then
    pass "publish.sh reports a skipped image, digestMismatch ${case%|*}"
  else
    cat "$work/publish.log" "$work/github_output" >&2
    fail "publish.sh reported a skipped image wrongly, digestMismatch ${case%|*}"
  fi
done
check_oci "OIDC with a project" image.tar acme/api:1.4.2 --oidc --oidc-project acme \
  -- INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api:1.4.2 REGISTRY_TOKEN= \
  ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.com INPUT_OIDC_PROJECT=acme
check_oci "paths that look like flags" ./--login acme/api:1.4.2 \
  -- INPUT_SOURCE=--login INPUT_REPOSITORY=acme/api:1.4.2
check_oci "a chart that looks like a flag" --chart ./-c.tgz acme/charts/api \
  -- INPUT_CHART=-c.tgz INPUT_REPOSITORY=acme/charts/api

# Values with shell syntax: nothing is expanded, split or run.
hostile="a b'c\"d \$(touch $work/pwned) \`touch $work/pwned\`; * \\ &"$'\n::warning::x'
hostile_line="${hostile%%$'\n'*}"
check_oci "hostile values of a layout" "$hostile" "$hostile" --version "$hostile" \
  --tag "$hostile_line" --tag "::warning::x" --image "$hostile" \
  -- INPUT_SOURCE="$hostile" INPUT_REPOSITORY="$hostile" INPUT_VERSION="$hostile" \
  INPUT_TAGS="$hostile" INPUT_IMAGE="$hostile"
if grep -q '^::' "$work/publish.log"; then
  fail "publish.sh printed a workflow command from an input"
else
  pass "publish.sh prints no workflow command from an input"
fi
check_oci "a hostile image reference" --from-registry "$hostile" acme/api:1.4.2 \
  --platform "$hostile" --from-username "$hostile" \
  -- INPUT_FROM_REGISTRY="$hostile" INPUT_REPOSITORY=acme/api:1.4.2 INPUT_PLATFORM="$hostile" \
  INPUT_FROM_USERNAME="$hostile" INPUT_FROM_PASSWORD="$hostile"
if [ "$(grep -c '^::' "$work/publish.log")" = 1 ] && grep -q '^::add-mask::a b' "$work/publish.log"; then
  pass "publish.sh masks a hostile password with one workflow command"
else
  fail "publish.sh printed a workflow command from a password: $(cat "$work/publish.log")"
fi
check_oci "a hostile chart path" --chart "$hostile" acme/charts/api \
  -- INPUT_CHART="$hostile" INPUT_REPOSITORY=acme/charts/api
if [ -e "$work/pwned" ]; then
  fail "publish.sh ran a command from an input"
else
  pass "publish.sh runs no command from an input"
fi

layout=(INPUT_SOURCE=image.tar INPUT_REPOSITORY=acme/api:1.4.2)
reject_oci "is required" INPUT_REPOSITORY=acme/api:1.4.2
reject_oci "'repository' is required" INPUT_SOURCE=image.tar INPUT_VERSION=1.4.2
reject_oci "cannot be combined" "${layout[@]}" INPUT_FROM_REGISTRY=ghcr.io/acme/api:1
reject_oci "cannot be combined" "${layout[@]}" INPUT_CHART=charts/api
reject_oci "cannot be combined" INPUT_REPOSITORY=acme/api INPUT_FROM_REGISTRY=ghcr.io/acme/api:1 INPUT_CHART=charts/api
reject_oci "must not start with '-'" INPUT_SOURCE=image.tar INPUT_REPOSITORY=--login
reject_oci "'image' needs 'source'" INPUT_FROM_REGISTRY=ghcr.io/acme/api:1 INPUT_REPOSITORY=acme/api INPUT_IMAGE=api
reject_oci "'platform' needs 'from-registry'" "${layout[@]}" INPUT_PLATFORM=linux/amd64
reject_oci "'platform' needs 'from-registry'" INPUT_CHART=charts/api INPUT_REPOSITORY=acme/api INPUT_PLATFORM=linux/amd64
reject_oci "cannot be combined with 'chart'" INPUT_CHART=charts/api INPUT_REPOSITORY=acme/api INPUT_VERSION=1.4.2
reject_oci "need 'from-registry'" "${layout[@]}" INPUT_FROM_USERNAME=robot INPUT_FROM_PASSWORD=p
reject_oci "needed together" INPUT_FROM_REGISTRY=ghcr.io/acme/api:1 INPUT_REPOSITORY=acme/api:1.0.0 INPUT_FROM_USERNAME=robot
reject_oci "needed together" INPUT_FROM_REGISTRY=ghcr.io/acme/api:1 INPUT_REPOSITORY=acme/api:1.0.0 INPUT_FROM_PASSWORD=p
reject_oci "cannot be combined" "${layout[@]}" INPUT_NO_REFERRERS=true INPUT_REPLACE_SIGNATURES=true
reject_oci "cannot be combined with 'chart'" INPUT_CHART=charts/api INPUT_REPOSITORY=acme/api INPUT_NO_REFERRERS=true
reject_oci "expected true or false" "${layout[@]}" INPUT_NO_REFERRERS=maybe
reject_oci "'tag-prefix' is not supported" "${layout[@]}" INPUT_TAG_PREFIX=api/v
reject_oci "'args' is not supported" "${layout[@]}" INPUT_ARGS=--locked
reject_oci "does not apply to oci" "${layout[@]}" INPUT_PATH=.
reject_oci "does not apply to oci" "${layout[@]}" INPUT_ARCHIVE=image.tar
for input in SOURCE=a FROM_REGISTRY=a CHART=a REPOSITORY=a TAGS=a IMAGE=a PLATFORM=a NO_REFERRERS=true \
  FROM_USERNAME=a FROM_PASSWORD=a REPLACE_SIGNATURES=true; do
  reject_oci "does not apply to npm" INPUT_ECOSYSTEM=npm "INPUT_$input"
done

# The minimum sreg version of oci.
for old in 0.2.3 0.6.99; do
  reject_oci "needs sreg v0.7.0 or newer, but v$old is installed" "${layout[@]}" FAKE_SREG_VERSION="$old"
done
reject_oci "the installed sreg is unknown" "${layout[@]}" FAKE_SREG_VERSION=
for new in 0.7.0-rc.1 0.7.0 0.7.1 0.10.0 1.0.0; do
  check_oci "sreg $new" image.tar acme/api:1.4.2 -- "${layout[@]}" FAKE_SREG_VERSION="$new"
done
if publish INPUT_ECOSYSTEM=npm REGISTRY_URL=https://packages.example.com REGISTRY_TOKEN=t \
  FAKE_SREG_VERSION=0.2.3; then
  pass "publish.sh accepts an older sreg for the other ecosystems"
else
  cat "$work/publish.log" >&2
  fail "publish.sh refused an older sreg for npm"
fi

# --- auth.sh ---------------------------------------------------------------------------
# Runs a script of the action ($1) with only the given variables (and PATH, HOME) set.
run_script() {
  local script="$1"
  shift
  : > "$work/github_output"
  rm -f "$work/sreg.log" "$work/sreg.log.all" "$work/sreg.log.env"
  env -i PATH="$work/bin:$PATH" HOME="$work/home" GITHUB_OUTPUT="$work/github_output" \
    FAKE_SREG_LOG="$work/sreg.log" "$@" \
    bash "$root/$script" > "$work/script.log" 2>&1
}
mkdir -p "$work/home"

if run_script auth.sh INPUT_ECOSYSTEM=composer REGISTRY_URL=https://packages.example.com \
  REGISTRY_TOKEN=acme:secret COMPOSER_HOME="$work/composer"; then
  if [ "$(cat "$work/sreg.log.all")" != "auth composer --write $(native "$work/composer/auth.json")" ]; then
    fail "auth.sh ran: $(cat "$work/sreg.log.all")"
  elif ! grep -qx 'composer token=acme:secret' "$work/composer/auth.json"; then
    fail "auth.sh did not write auth.json in COMPOSER_HOME"
  elif ! grep -qxF "file=$(native "$work/composer/auth.json")" "$work/github_output"; then
    fail "auth.sh wrote the outputs: $(cat "$work/github_output")"
  else
    pass "auth.sh writes composer's auth.json in COMPOSER_HOME"
  fi
else
  cat "$work/script.log" >&2
  fail "auth.sh failed for composer"
fi

npmrc="$work/npm/.npmrc"
for _ in 1 2; do
  run_script auth.sh INPUT_ECOSYSTEM=npm REGISTRY_URL=https://ci:secret@packages.example.com/ \
    INPUT_WRITE="$npmrc" INPUT_NPM_SCOPE=acme || {
    cat "$work/script.log" >&2
    fail "auth.sh failed for npm"
  }
done
if [ "$(grep -c '^@acme:registry=https://packages.example.com/npm/$' "$npmrc")" = 1 ] &&
  grep -qx 'REGISTRY_TOKEN=<unset>' "$work/sreg.log.env" &&
  ! grep -q 'secret@' "$npmrc"; then
  pass "auth.sh writes the npm scope line once, without the URL credentials"
else
  cat "$npmrc" "$work/sreg.log.env" >&2
  fail "auth.sh wrote the npm scope line wrongly"
fi

for _ in 1 2; do
  run_script auth.sh INPUT_ECOSYSTEM=cargo REGISTRY_URL=https://packages.example.com \
    REGISTRY_TOKEN=acme:secret CARGO_HOME="$work/cargo" INPUT_REGISTRY_NAME=internal || {
    cat "$work/script.log" >&2
    fail "auth.sh failed for cargo"
  }
done
if [ "$(cat "$work/sreg.log.all")" = "auth cargo --write $(native "$work/cargo/credentials.toml") --registry-name internal" ] &&
  [ "$(grep -c -x '\[registries.internal\]' "$work/cargo/config.toml")" = 1 ] &&
  grep -qx 'index = "sparse+https://packages.example.com/cargo/index/"' "$work/cargo/config.toml"; then
  pass "auth.sh writes cargo's credentials and declares the registry once"
else
  cat "$work/sreg.log.all" "$work/cargo/config.toml" >&2
  fail "auth.sh configured cargo wrongly"
fi

if run_script auth.sh INPUT_ECOSYSTEM=maven REGISTRY_URL=https://packages.example.com \
  ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.com INPUT_OIDC_PROJECT=acme-sdk &&
  [ "$(cat "$work/sreg.log.all")" = "auth maven --write $(native "$work/home/.m2/settings.xml") --oidc --project acme-sdk" ]; then
  pass "auth.sh uses OIDC with --project and writes ~/.m2/settings.xml"
else
  cat "$work/script.log" "$work/sreg.log.all" >&2
  fail "auth.sh did not use OIDC for maven"
fi

if run_script auth.sh INPUT_ECOSYSTEM=composer REGISTRY_URL=https://packages.example.com \
  REGISTRY_TOKEN=acme:secret INPUT_WRITE="$work/auth.json" INPUT_NPM_SCOPE=acme; then
  fail "auth.sh accepted an npm input for composer"
elif grep -q "does not apply to composer" "$work/script.log" && [ ! -e "$work/sreg.log" ]; then
  pass "auth.sh rejects an input of another ecosystem before running sreg"
else
  cat "$work/script.log" >&2
  fail "auth.sh failed without naming the input"
fi

# oci: `docker login` with the two sides of the token. The fake docker records its
# arguments and what it reads from standard input.
cat > "$work/bin/docker" << 'DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FAKE_SREG_LOG.docker"
cat > "$FAKE_SREG_LOG.stdin"
exit "${FAKE_DOCKER_STATUS:-0}"
DOCKER
chmod +x "$work/bin/docker"

if run_script auth.sh INPUT_ECOSYSTEM=oci REGISTRY_URL=https://packages.example.com:8443/ \
  REGISTRY_TOKEN='acme:se%cr e;t' DOCKER_CONFIG="$work/docker"; then
  if [ "$(cat "$work/sreg.log.docker")" != "login packages.example.com:8443 --username acme --password-stdin" ]; then
    fail "auth.sh ran: docker $(cat "$work/sreg.log.docker")"
  elif [ "$(cat "$work/sreg.log.stdin")" != 'se%cr e;t' ]; then
    fail "auth.sh passed the wrong password to docker"
  elif [ "$(grep -c 'se%' "$work/script.log")" != 1 ] ||
    ! grep -qxF '::add-mask::se%25cr e;t' "$work/script.log"; then
    fail "auth.sh printed the password: $(cat "$work/script.log")"
  elif ! grep -qxF "file=$(native "$work/docker/config.json")" "$work/github_output"; then
    fail "auth.sh wrote the outputs: $(cat "$work/github_output")"
  else
    pass "auth.sh signs docker in and prints the password only to mask it"
  fi
else
  cat "$work/script.log" >&2
  fail "auth.sh failed for oci"
fi

if run_script auth.sh INPUT_ECOSYSTEM=oci REGISTRY_URL=https://packages.example.com \
  ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.com INPUT_OIDC_PROJECT=acme &&
  [ "$(cat "$work/sreg.log.all")" = "auth oci --json --oidc --project acme" ] &&
  [ "$(cat "$work/sreg.log.docker")" = "login packages.example.com --username _ --password-stdin" ] &&
  [ "$(cat "$work/sreg.log.stdin")" = gh.jwt ]; then
  pass "auth.sh signs docker in with OIDC"
else
  cat "$work/script.log" >&2
  fail "auth.sh did not sign docker in with OIDC"
fi

if run_script auth.sh INPUT_ECOSYSTEM=oci REGISTRY_URL=https://packages.example.com \
  REGISTRY_TOKEN=acme:secret FAKE_DOCKER_STATUS=1; then
  fail "auth.sh ignored a failed docker login"
else
  pass "auth.sh fails when docker login fails"
fi

# Usage: reject_docker_login <message> <variable>...
reject_docker_login() {
  local message="$1"
  shift
  rm -f "$work/sreg.log.docker"
  if run_script auth.sh INPUT_ECOSYSTEM=oci REGISTRY_TOKEN=acme:secret "$@"; then
    fail "auth.sh accepted oci with: $*"
  elif grep -qF -e "$message" "$work/script.log" && [ ! -e "$work/sreg.log" ] &&
    [ ! -e "$work/sreg.log.docker" ]; then
    pass "auth.sh rejects oci with: $*"
  else
    cat "$work/script.log" >&2
    fail "auth.sh failed with the wrong message for oci with: $*"
  fi
}
reject_docker_login "without a path" REGISTRY_URL=https://example.com/packages
reject_docker_login "without a path" REGISTRY_URL=https://--config
reject_docker_login "needs sreg v0.7.0 or newer" REGISTRY_URL=https://packages.example.com FAKE_SREG_VERSION=0.6.1
reject_docker_login "does not apply to oci" REGISTRY_URL=https://packages.example.com INPUT_WRITE=config.json

# Without docker on PATH; symbolic links to the few tools the script needs stand in for it.
if ! $windows; then
  mkdir -p "$work/no-docker"
  for tool in bash dirname sed tr; do
    ln -s "$(command -v "$tool")" "$work/no-docker/$tool"
  done
  reject_docker_login "docker is not installed" REGISTRY_URL=https://packages.example.com PATH="$work/no-docker"
fi

# --- get.sh ----------------------------------------------------------------------------
if run_script get.sh REGISTRY_URL=https://packages.example.com REGISTRY_TOKEN=acme:secret \
  INPUT_NAME=acme/tool INPUT_VERSION=^1 INPUT_LABELS="os=linux, arch=x64" INPUT_SOLE=true \
  INPUT_OUT="$work/dist" INPUT_PRERELEASE=false; then
  expected="$(printf '%s\n' \
    "generic get acme/tool ^1 --json --label os=linux --label arch=x64 --sole" \
    "generic get acme/tool 1.4.0 --label os=linux --label arch=x64 --sole --out $work/dist")"
  expected_outputs="$(printf '%s\n' version=1.4.0 "files=$work/dist/tool-linux.tar.gz" \
    "path=$work/dist/tool-linux.tar.gz")"
  if [ "$(cat "$work/sreg.log.all")" != "$expected" ]; then
    fail "get.sh ran: $(cat "$work/sreg.log.all")"
  elif [ "$(cat "$work/github_output")" != "$expected_outputs" ]; then
    fail "get.sh wrote the outputs: $(cat "$work/github_output")"
  else
    pass "get.sh resolves the version, downloads the sole file and writes the outputs"
  fi
else
  cat "$work/script.log" >&2
  fail "get.sh failed with sole"
fi

if run_script get.sh REGISTRY_URL=https://packages.example.com \
  ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.com INPUT_NAME=acme/tool \
  INPUT_OUT="$work/all"; then
  if [ "$(head -n 1 "$work/sreg.log.all")" != "generic get acme/tool latest --json --oidc" ]; then
    fail "get.sh ran: $(cat "$work/sreg.log.all")"
  elif ! grep -q '^files<<EOF_' "$work/github_output" || ! grep -qx 'path=' "$work/github_output" ||
    ! grep -qx "$work/all/tool-macos.tar.gz" "$work/github_output"; then
    fail "get.sh wrote the outputs: $(cat "$work/github_output")"
  else
    pass "get.sh downloads every file of the latest version with OIDC"
  fi
else
  cat "$work/script.log" >&2
  fail "get.sh failed without sole"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
