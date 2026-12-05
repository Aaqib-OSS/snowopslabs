#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# scripts/cluster-suite-pr.sh pushes the nightly fixtures branch and opens or
# updates its pull request. Each test runs it in a throwaway clone with a bare
# remote and a gh stand-in that answers as the test directs.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  git init --quiet --bare "$BATS_TEST_TMPDIR/remote.git"
  git init --quiet -b main "$BATS_TEST_TMPDIR/work"
  cd "$BATS_TEST_TMPDIR/work"
  git remote add origin "$BATS_TEST_TMPDIR/remote.git"
  echo one >file
  git add file
  git -c user.name=T -c user.email=t@example.com commit --quiet -m init
  echo two >file

  export GITHUB_REPOSITORY=acme/labs GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
  : >"$GITHUB_STEP_SUMMARY"
  export OPEN_PR="" CREATE_ERR="" EDIT_ERR=""
  stub_script gh <<'STUB'
case "$*" in
  "pr list"*) echo "$OPEN_PR" ;;
  "pr create"*)
    [ -z "$CREATE_ERR" ] || { echo "$CREATE_ERR" >&2; exit 1; }
    echo "https://github.com/acme/labs/pull/9"
    ;;
  "pr edit"*)
    [ -z "$EDIT_ERR" ] || { echo "$EDIT_ERR" >&2; exit 1; }
    ;;
esac
STUB
}

teardown() {
  stub_teardown
}

@test "pushes the branch and opens the pull request" {
  run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -eq 0 ]
  assert_called gh "pr create --base main --head cluster-suite/nightly"
  refute_called gh "pr edit"
  git --git-dir="$BATS_TEST_TMPDIR/remote.git" rev-parse --verify cluster-suite/nightly
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
}

@test "updates the pull request that is already open" {
  OPEN_PR=7 run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -eq 0 ]
  assert_called gh "pr edit 7"
  refute_called gh "pr create"
}

@test "a repository that bars Actions from opening pull requests gets a compare link" {
  CREATE_ERR="pull request create failed: GraphQL: GitHub Actions is not permitted to create or approve pull requests (createPullRequest)" \
    run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -eq 0 ]
  git --git-dir="$BATS_TEST_TMPDIR/remote.git" rev-parse --verify cluster-suite/nightly
  grep -q "cluster-suite/nightly" "$GITHUB_STEP_SUMMARY"
  grep -q "https://github.com/acme/labs/compare/main...cluster-suite/nightly?expand=1" "$GITHUB_STEP_SUMMARY"
}

@test "the refusal is tolerated when updating too" {
  OPEN_PR=7 EDIT_ERR="GitHub Actions is not permitted to create or approve pull requests" \
    run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -eq 0 ]
  grep -q "compare/main...cluster-suite/nightly" "$GITHUB_STEP_SUMMARY"
}

@test "any other gh failure fails the step and writes no summary" {
  CREATE_ERR="HTTP 500: server error" run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HTTP 500"* ]] || false
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
}

@test "a failed push fails the step before any pull request call" {
  git remote set-url origin "$BATS_TEST_TMPDIR/missing.git"
  run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -ne 0 ]
  refute_called gh "pr create"
}

@test "nothing changed means nothing is pushed or opened" {
  git checkout --quiet -- file
  run sh "$ROOT/scripts/cluster-suite-pr.sh"
  [ "$status" -eq 0 ]
  [ "$(call_count gh)" -eq 0 ]
}
