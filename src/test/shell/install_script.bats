#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# install.sh run from a clone installs the labctl release named by the
# clone's LAB_VERSION, with no sudo, and records the clone so labctl finds it
# from any directory. Piped into sh outside a clone, it installs the latest
# release and downloads the lab with `labctl get`. Releases are served from a
# local directory through file:// URLs; curl's lookup of the latest release,
# git and uname are stubbed.

setup() {
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/snowops-install.XXXXXX")"
  export HOME="$WORK/home"
  mkdir -p "$HOME"
  export SNOWOPS_RELEASE_URL="file://$WORK/releases"
  unset SNOWOPS_VERSION
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
  ARCH="$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')"
  ARCHIVE="labctl_9.9.9_${OS}_${ARCH}.tar.gz"

  CLONE="$WORK/my lab"
  mkdir -p "$CLONE/scenarios" "$CLONE/runtimes" "$CLONE/config"
  CLONE="$(cd "$CLONE" && pwd)"
  cp "$ROOT/install.sh" "$CLONE/install.sh"
  echo "9.9.9" >"$CLONE/LAB_VERSION"
  echo "PROFILE=k3d" >"$CLONE/config/.env.example"

  # The link registration records its arguments instead of touching the OS;
  # link_handler.bats tests the real script.
  mkdir -p "$CLONE/bootstrap"
  printf '#!/bin/sh\necho "$*" >"%s/link-args"\nexit "${LINK_EXIT:-0}"\n' "$WORK" >"$CLONE/bootstrap/link-handler.sh"
  unset SNOWOPS_NO_LINK
}

teardown() {
  rm -rf "$WORK"
}

# release <marker> publishes labctl 9.9.9, a script that prints marker. Its
# `get` downloads a lab to ~/snowopslabs and records it, unless
# LABCTL_NO_GET=1 makes it a labctl from before `get` existed.
release() {
  local stage="$WORK/stage" dir="$WORK/releases/download/v9.9.9"
  rm -rf "$stage" && mkdir -p "$stage" "$dir"
  cat >"$stage/labctl" <<STUB
#!/bin/sh
if [ "\${1:-}" = get ]; then
  [ -z "\${LABCTL_NO_GET:-}" ] || { echo 'Error: unknown command "get" for "labctl"' >&2; exit 1; }
  if [ "\${2:-}" = --help ]; then
    [ -n "\${LABCTL_NO_UPGRADE:-}" ] || echo "      --upgrade   move the lab to the release of this labctl"
    exit 0
  fi
  if [ "\${2:-}" = --upgrade ]; then
    echo "\$*" >"$WORK/upgrade-args"
    [ "\${UPGRADE_EXIT:-0}" = 0 ] || { echo "Error: the lab cannot move on its own" >&2; exit 1; }
    echo "The lab is now 9.9.9."
    exit 0
  fi
  mkdir -p "\$HOME/snowopslabs/scenarios" "\$HOME/snowopslabs/runtimes" "\$HOME/.snowops"
  echo "\$HOME/snowopslabs" >"\$HOME/.snowops/lab-dir"
  echo "Your lab is \$HOME/snowopslabs; labctl uses it from any directory."
  exit 0
fi
echo labctl $1
STUB
  chmod +x "$stage/labctl"
  tar -czf "$dir/$ARCHIVE" -C "$stage" .
  (cd "$dir" && { command -v sha256sum >/dev/null && sha256sum "$ARCHIVE" || shasum -a 256 "$ARCHIVE"; } >checksums.txt)
}

@test "installs the labctl of LAB_VERSION and records the clone" {
  release v1
  run sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
  [ "$(cat "$HOME/.snowops/lab-dir")" = "$CLONE" ]
  [ -f "$CLONE/.env" ]
  [ "$(printf '%s\n' "$output" | tail -1)" = "  labctl start    # builds the lab and gives you a broken app to fix (about 5-10 minutes)" ]
  [ "$(printf '%s\n' "$output" | grep -c '^Next:')" -eq 1 ]
  [[ "$output" != *"labctl init"* ]] || false
  [[ "$output" != *"labctl ui"* ]] || false
}

@test "registers labctl for snowops:// links by its absolute path" {
  release v1
  run sh -c 'cd "$1" && SNOWOPS_BIN_DIR=rel sh "$2"' _ "$WORK" "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK/link-args")" = "$OS $(cd "$WORK" && pwd)/rel/labctl" ]
}

@test "SNOWOPS_NO_LINK=1 leaves snowops:// links alone" {
  release v1
  run env SNOWOPS_NO_LINK=1 sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/link-args" ]
}

@test "a failed link registration leaves the install working" {
  release v1
  run env LINK_EXIT=1 sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not register snowops:// links; the lab works without them."* ]] || false
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
  [[ "$(printf '%s\n' "$output" | tail -1)" == "  labctl start "* ]] || false
}

@test "works when run from another directory" {
  release v1
  cd "$HOME"
  run sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.snowops/lab-dir")" = "$CLONE" ]
}

@test "re-running keeps the user's .env" {
  release v1
  sh "$CLONE/install.sh" >/dev/null
  echo "CLUSTER_NAME=mine" >"$CLONE/.env"
  release v2
  run sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/labctl")" = "labctl v2" ]
  [ "$(cat "$CLONE/.env")" = "CLUSTER_NAME=mine" ]
}

@test "development content is refused with the way forward" {
  echo "9.9.10-dev" >"$CLONE/LAB_VERSION"
  run sh "$CLONE/install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"development content"*"git switch stable"* ]] || false
}

@test "snowops_version overrides lab_version" {
  echo "9.9.10-dev" >"$CLONE/LAB_VERSION"
  release v1
  run env SNOWOPS_VERSION=v9.9.9 sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
}

# stubs puts curl (answering the latest-release lookup with $LATEST_URL), git
# (recording its arguments) and uname
# (reporting $UNAME_S) first on PATH.
stubs() {
  local real_curl real_s real_m
  real_curl="$(command -v curl)"
  real_s="$(uname -s)"
  real_m="$(uname -m)"
  mkdir -p "$WORK/stubs"
  cat >"$WORK/stubs/curl" <<STUB
#!/bin/sh
case "\$*" in
  *url_effective*)
    echo "\$*" >"$WORK/latest-args"
    echo "\${LATEST_URL:-https://github.com/snowops-oss/snowopslabs/releases/tag/v9.9.9}"
    exit 0
    ;;
esac
exec "$real_curl" "\$@"
STUB
  cat >"$WORK/stubs/git" <<STUB
#!/bin/sh
echo "\$*" >>"$WORK/git-args"
for last; do :; done
mkdir -p "\$last/scenarios" "\$last/runtimes" "\$last/config"
echo "PROFILE=k3d" >"\$last/config/.env.example"
STUB
  cat >"$WORK/stubs/uname" <<STUB
#!/bin/sh
case "\$1" in
  -s) echo "\${UNAME_S:-$real_s}" ;;
  *) echo "$real_m" ;;
esac
STUB
  chmod +x "$WORK/stubs/curl" "$WORK/stubs/git" "$WORK/stubs/uname"
  export PATH="$WORK/stubs:$PATH"
  export SNOWOPS_NO_LINK=1
  mkdir -p "$WORK/elsewhere"
}

# piped runs install.sh the way `curl ... | sh` does, from a directory that is
# not a clone.
piped() {
  run sh -c 'cd "$1" && sh <"$2"' _ "$WORK/elsewhere" "$ROOT/install.sh"
}

@test "piped outside a clone installs the latest release and downloads the lab with labctl get" {
  stubs
  release v1
  piped
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK/latest-args")" = "-fsSLI -o /dev/null -w %{url_effective} $SNOWOPS_RELEASE_URL/latest" ]
  [[ "$output" == *"Downloading labctl 9.9.9"* ]] || false
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
  [ "$(cat "$HOME/.snowops/lab-dir")" = "$HOME/snowopslabs" ]
  [[ "$output" == *"Your lab is $HOME/snowopslabs; labctl uses it from any directory."* ]] || false
  [ ! -e "$WORK/git-args" ]
}

@test "piped outside a clone ends with labctl start as the one next step" {
  stubs
  release v1
  piped
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^Next:')" -eq 1 ]
  [[ "$(printf '%s\n' "$output" | tail -1)" == "  labctl start "* ]] || false
  [[ "$output" != *"labctl init"* ]] || false
}

@test "piped outside a clone puts the PATH hint before the next step" {
  stubs
  release v1
  PATH="$WORK/stubs:/usr/bin:/bin:/usr/sbin:/sbin" piped
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not on your PATH"*"Next:"*"labctl start"* ]] || false
}

@test "SNOWOPS_VERSION picks the release outside a clone" {
  stubs
  release v1
  SNOWOPS_VERSION=v9.9.9 LATEST_URL=https://example.invalid/releases/tag/v0.0.1 piped
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/latest-args" ]
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
}

@test "a latest release it cannot read says to set SNOWOPS_VERSION" {
  stubs
  LATEST_URL=https://github.com/snowops-oss/snowopslabs/releases piped
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the latest release"*"SNOWOPS_VERSION=X.Y.Z"* ]] || false
  [ ! -e "$HOME/.local/bin/labctl" ]
}

@test "a labctl without get still gets the lab: install.sh clones stable itself" {
  stubs
  release v1
  LABCTL_NO_GET=1 piped
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK/git-args")" = "clone --branch stable https://github.com/snowops-oss/snowopslabs.git $HOME/snowopslabs" ]
  [ "$(cat "$HOME/.snowops/lab-dir")" = "$HOME/snowopslabs" ]
  [ -f "$HOME/snowopslabs/.env" ]
  [[ "$(printf '%s\n' "$output" | tail -1)" == "  labctl start "* ]] || false
}

@test "the clone keeps a lab already in ~/snowopslabs" {
  stubs
  release v1
  mkdir -p "$HOME/snowopslabs/scenarios" "$HOME/snowopslabs/runtimes"
  LABCTL_NO_GET=1 piped
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/git-args" ]
  [[ "$output" == *"already holds a lab"* ]] || false
  [ "$(cat "$HOME/.snowops/lab-dir")" = "$HOME/snowopslabs" ]
}

@test "piped again over an existing lab moves it to the new release" {
  stubs
  release v1
  mkdir -p "$HOME/snowopslabs/scenarios" "$HOME/snowopslabs/runtimes"
  piped
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK/upgrade-args")" = "get --upgrade --dir $HOME/snowopslabs" ]
  [[ "$output" == *"The lab is now 9.9.9."*"Next:"* ]] || false
}

@test "a first piped install does not upgrade the lab it has just downloaded" {
  stubs
  release v1
  piped
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/upgrade-args" ]
}

@test "a lab that cannot move leaves the install working, with the way on" {
  stubs
  release v1
  mkdir -p "$HOME/snowopslabs/scenarios" "$HOME/snowopslabs/runtimes"
  UPGRADE_EXIT=1 piped
  [ "$status" -eq 0 ]
  [[ "$output" == *"Your lab stays on its release"*"labctl get --upgrade"* ]] || false
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
  [[ "$(printf '%s\n' "$output" | tail -1)" == "  labctl start "* ]] || false
}

@test "a labctl without get --upgrade leaves an existing lab as it is" {
  stubs
  release v1
  mkdir -p "$HOME/snowopslabs/scenarios" "$HOME/snowopslabs/runtimes"
  LABCTL_NO_UPGRADE=1 piped
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/upgrade-args" ]
}

@test "piped on Windows outside WSL it says to use WSL2" {
  stubs
  UNAME_S=MINGW64_NT-10.0-19045 piped
  [ "$status" -ne 0 ]
  [[ "$output" == *"run this inside WSL2 (Ubuntu), not in Windows directly"* ]] || false
  [ ! -e "$HOME/.local/bin/labctl" ]
}

@test "a script copy outside a clone works the same as a pipe" {
  stubs
  release v1
  cp "$ROOT/install.sh" "$WORK/elsewhere/"
  run sh "$WORK/elsewhere/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.snowops/lab-dir")" = "$HOME/snowopslabs" ]
}

@test "a corrupt download is refused and the current labctl is untouched" {
  release v1
  sh "$CLONE/install.sh" >/dev/null
  release v2
  echo "0000000000000000000000000000000000000000000000000000000000000000  $ARCHIVE" \
    >"$WORK/releases/download/v9.9.9/checksums.txt"
  run sh "$CLONE/install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]] || false
  [ "$("$HOME/.local/bin/labctl")" = "labctl v1" ]
}

@test "a missing release names the URL it tried" {
  echo "0.0.1" >"$CLONE/LAB_VERSION"
  run sh "$CLONE/install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not download"*"v0.0.1"* ]] || false
}

@test "says how to put labctl on PATH when it is not" {
  release v1
  run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not on your PATH"* ]] || false
}

@test "the PATH hint names the zsh startup file and is one paste-safe command" {
  release v1
  run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL="/bin/zsh" sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.zshrc"* ]] || false
  [[ "$output" == *"echo 'export PATH="*"' >>"* ]] || false
  [[ "$output" == *"&& source"* ]] || false
  # The printed command must be paste-safe: single quotes inside, so the
  # nested double quotes of the export line survive the echo.
  [[ "$output" != *'echo "export PATH='* ]] || false
}

@test "the PATH hint names the bash startup file for the platform" {
  release v1
  if [ "$OS" = darwin ]; then
    run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL="/bin/bash" sh "$CLONE/install.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$HOME/.bash_profile"* ]] || false
  else
    run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL="/bin/bash" sh "$CLONE/install.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$HOME/.bashrc"* ]] || false
  fi
}

@test "the printed PATH line keeps the home placeholder so it survives a moved home directory" {
  release v1
  run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL="/bin/zsh" sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *'export PATH="$HOME/.local/bin:$PATH"'* ]] || false
}

@test "an unknown shell still gets a PATH line to add by hand" {
  release v1
  run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL="/usr/bin/fish" sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not on your PATH"* ]] || false
  [[ "$output" == *"export PATH="* ]] || false
  [[ "$output" != *"source"* ]] || false
}

@test "the printed PATH command actually works" {
  release v1
  run env PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL="/bin/zsh" sh "$CLONE/install.sh"
  [ "$status" -eq 0 ]
  # Take the exact line the installer printed and run it: it must create the
  # startup file when it is missing and leave PATH set in that shell.
  line="$(printf '%s\n' "$output" | grep -F 'export PATH=' | head -1 | sed 's/^[[:space:]]*//')"
  [ -n "$line" ]
  # `source` is what the printed command uses, so run it under bash the way a
  # user's zsh would run it.
  run bash -c "$line"
  [ "$status" -eq 0 ]
  [ -f "$HOME/.zshrc" ]
  run bash -c "source \"$HOME/.zshrc\"; printf '%s' \"\$PATH\""
  [[ "$output" == *"$HOME/.local/bin"* ]] || false
}
