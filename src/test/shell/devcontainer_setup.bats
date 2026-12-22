#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# .devcontainer/setup.sh is a codespace's first run: it puts labctl on PATH
# from a release on stable, from source on main (toolchain.sh is a stub here),
# and leaves a marker for welcome.sh. welcome.sh (each attach) and ui.sh (each
# start) are tested at the end. Every command they call is a stub that logs its
# name.

setup() {
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/snowops-devcontainer.XXXXXX")" && pwd)"
  LOG="$WORK/calls"
  export LOG
  unset SNOWOPS_VERSION

  CLONE="$WORK/lab"
  mkdir -p "$CLONE/.devcontainer" "$CLONE/config" "$WORK/bin"
  cp "$ROOT/.devcontainer/setup.sh" "$ROOT/.devcontainer/welcome.sh" "$ROOT/.devcontainer/ui.sh" "$CLONE/.devcontainer/"
  HOME="$WORK/home"
  export HOME
  mkdir -p "$HOME"
  echo "PROFILE=k3d" >"$CLONE/config/.env.example"
  stub "$CLONE/install.sh" install.sh
  stub "$CLONE/.devcontainer/toolchain.sh" toolchain.sh
  for cmd in make labctl docker timeout kubectl code; do stub "$WORK/bin/$cmd" "$cmd"; done
  export PATH="$WORK/bin:$PATH"
}

teardown() {
  rm -rf "$WORK"
}

# stub <path> <name> writes a command that logs its name and arguments.
stub() {
  printf '#!/bin/sh\necho "%s $*" >>"$LOG"\n' "$2" >"$1"
  chmod +x "$1"
}

@test "a release checkout installs the released labctl and leaves the build to the first visit" {
  echo "1.8.0" >"$CLONE/LAB_VERSION"
  run sh "$CLONE/.devcontainer/setup.sh"
  [ "$status" -eq 0 ]
  grep -q '^install.sh' "$LOG"
  ! grep -qE '^(make|toolchain.sh)' "$LOG"
  ! grep -q '^labctl' "$LOG"
  [ -f "$HOME/.snowops/welcome-pending" ]
}

@test "main builds labctl from source and creates .env" {
  echo "1.8.0-dev" >"$CLONE/LAB_VERSION"
  run sh "$CLONE/.devcontainer/setup.sh"
  [ "$status" -eq 0 ]
  grep -q '^toolchain.sh' "$LOG"
  grep -qxF "make -C $CLONE cli-install" "$LOG"
  ! grep -q '^install.sh' "$LOG"
  [ "$(cat "$CLONE/.env")" = "PROFILE=k3d" ]
  ! grep -q '^labctl' "$LOG"
}

@test "main keeps an existing .env" {
  echo "1.8.0-dev" >"$CLONE/LAB_VERSION"
  echo "PROFILE=kind" >"$CLONE/.env"
  run sh "$CLONE/.devcontainer/setup.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$CLONE/.env")" = "PROFILE=kind" ]
}

@test "SNOWOPS_VERSION installs that release even on main" {
  echo "1.8.0-dev" >"$CLONE/LAB_VERSION"
  SNOWOPS_VERSION=9.9.9 run sh "$CLONE/.devcontainer/setup.sh"
  [ "$status" -eq 0 ]
  grep -q '^install.sh' "$LOG"
  ! grep -q '^make' "$LOG"
}

@test "a failed source build leaves no welcome marker" {
  echo "1.8.0-dev" >"$CLONE/LAB_VERSION"
  printf '#!/bin/sh\necho "make $*" >>"$LOG"\nexit 2\n' >"$WORK/bin/make"
  run sh "$CLONE/.devcontainer/setup.sh"
  [ "$status" -ne 0 ]
  ! grep -q '^labctl' "$LOG"
  [ ! -f "$HOME/.snowops/welcome-pending" ]
}

# release <version> makes the clone a git checkout of that release, whose
# origin has <version> on stable too.
release() {
  echo "$1" >"$CLONE/LAB_VERSION"
  git init -q -b stable "$CLONE"
  git -C "$CLONE" add LAB_VERSION
  git -C "$CLONE" -c user.name=t -c user.email=t@example.com commit -qm "$1"
  git clone -q --bare "$CLONE" "$WORK/origin.git"
  git -C "$CLONE" remote add origin "$WORK/origin.git"
  # These tests run the command timeout is given.
  printf '#!/bin/sh\nshift\nexec "$@"\n' >"$WORK/bin/timeout"
}

@test "the first attach after setup opens the welcome page and builds the lab" {
  echo "1.8.0" >"$CLONE/LAB_VERSION"
  mkdir -p "$HOME/.snowops"
  : >"$HOME/.snowops/welcome-pending"
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$LOG")" = "code $CLONE/.devcontainer/WELCOME.md
labctl start" ]
  [ ! -f "$HOME/.snowops/welcome-pending" ]
}

@test "a first build that is cut short goes on at the next attach" {
  mkdir -p "$HOME/.snowops"
  : >"$HOME/.snowops/welcome-pending"
  printf '#!/bin/sh\nexit 1\n' >"$WORK/bin/labctl"
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -ne 0 ]
  [ -f "$HOME/.snowops/welcome-pending" ]
  [[ "$output" == *"no incident until the build finishes"*"labctl start"* ]] || false
}

@test "the welcome page does not say an incident is running before the build ends" {
  page="$ROOT/.devcontainer/WELCOME.md"
  ! grep -q 'already running' "$page"
  grep -qF 'labctl incident status` says how far the build is' "$page"
}

@test "a later attach shows the incident and what is next, and injects nothing" {
  release 1.8.0
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -eq 0 ]
  [ "$(grep '^labctl' "$LOG")" = "labctl incident status" ]
  [[ "$output" == *"labctl path start kubernetes-on-call"* ]] || false
  [[ "$output" != *"is out"* ]] || false
}

@test "a later attach says when a newer release is out" {
  release 1.8.0
  git clone -q "$WORK/origin.git" "$WORK/next"
  echo "1.9.0" >"$WORK/next/LAB_VERSION"
  git -C "$WORK/next" -c user.name=t -c user.email=t@example.com commit -qam 1.9.0
  git -C "$WORK/next" push -q origin stable
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SnowOps Labs 1.9.0 is out, and this codespace has 1.8.0"* ]] || false
}

@test "a later attach without a network or on main says nothing about releases" {
  release 1.8.0
  rm -rf "$WORK/origin.git"
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"is out"* ]] || false
  echo "1.9.0-dev" >"$CLONE/LAB_VERSION"
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"is out"* ]] || false
}

@test "a later attach with the cluster down says how to start it" {
  release 1.8.0
  printf '#!/bin/sh\nexit 1\n' >"$WORK/bin/timeout"
  run sh "$CLONE/.devcontainer/welcome.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Start it with: labctl start"* ]] || false
}

@test "each start serves the dashboard in the background" {
  run sh "$CLONE/.devcontainer/ui.sh"
  [ "$status" -eq 0 ]
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    grep -qxF "labctl ui" "$LOG" 2>/dev/null && break
    sleep 0.2
  done
  grep -qxF "labctl ui" "$LOG"
}
