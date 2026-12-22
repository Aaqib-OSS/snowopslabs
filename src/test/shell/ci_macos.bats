#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# scripts/ci-macos.sh starts the macOS suites and reports them: a failing test
# fails, a Mac that GitHub cannot provide only warns. gh is stubbed: it answers
# with the jobs in $JOBS and records each call.

setup() {
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/snowops-ci-macos.XXXXXX")"
  export JOBS="$WORK/jobs.json" CALLS="$WORK/calls"
  export GITHUB_REPOSITORY=acme/lab MACOS_POLL_SECONDS=0 MACOS_QUEUE_SECONDS=0
  mkdir "$WORK/bin"
  cat >"$WORK/bin/gh" <<'STUB'
#!/bin/sh
echo "$*" >>"$CALLS"
case "$*" in
  */dispatches*) echo 42 ;;
  */jobs)
    # A second answer, when there is one, replaces the first.
    cat "$JOBS"
    if [ -f "$JOBS.next" ]; then mv "$JOBS.next" "$JOBS"; fi
    ;;
esac
STUB
  chmod +x "$WORK/bin/gh"
  export PATH="$WORK/bin:$PATH"
  : >"$CALLS"
}

teardown() {
  rm -rf "$WORK"
}

# job <name> <status> <conclusion> <runner> prints one job as GitHub lists it.
job() {
  jq -n --arg n "$1" --arg s "$2" --arg c "$3" --arg r "$4" \
    '{name: $n, status: $s, conclusion: (if $c == "" then null else $c end), runner_name: $r}'
}

# answer <file> <job>... writes the jobs GitHub lists for the run.
answer() {
  local file="$1"
  shift
  printf '%s\n' "$@" | jq -s '{jobs: .}' >"$file"
}

@test "start runs macos.yaml from the branch, on the ref, and prints the run" {
  run "$ROOT/scripts/ci-macos.sh" start main refs/tags/v1.2.3 false
  [ "$status" -eq 0 ]
  [ "$output" = 42 ]
  grep -q "repos/acme/lab/actions/workflows/macos.yaml/dispatches" "$CALLS"
  grep -q "ref=main -f inputs\[ref\]=refs/tags/v1.2.3 -f inputs\[gates\]=false" "$CALLS"
}

@test "a run that passes is a pass and is kept" {
  answer "$JOBS" "$(job Go completed success mac-1)" "$(job Shell completed success mac-2)"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"::"* ]] || { echo "$output"; false; }
  run grep -c DELETE "$CALLS"
  [ "$output" = 0 ]
}

@test "a failing test fails, also when the other job got no Mac" {
  answer "$JOBS" "$(job Go completed failure mac-1)" "$(job Shell completed cancelled "")"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error title=macOS suites failed::https://github.com/acme/lab/actions/runs/42"* ]] || { echo "$output"; false; }
  run grep -c DELETE "$CALLS"
  [ "$output" = 0 ]
}

@test "a job that stops after it got a Mac fails" {
  answer "$JOBS" "$(job Go completed cancelled mac-1)"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 1 ]
}

@test "jobs GitHub cancelled for want of a Mac are a warning, and the run is removed" {
  answer "$JOBS" "$(job Go completed cancelled "")" "$(job Shell completed success mac-1)"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"::warning title=Not tested on macOS::GitHub had no Mac available for: Go."* ]] || { echo "$output"; false; }
  grep -q "DELETE repos/acme/lab/actions/runs/42" "$CALLS"
}

@test "jobs still queued at the deadline are a warning, and the run is stopped" {
  answer "$JOBS" "$(job Go queued "" "")" "$(job Shell queued "" "")"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"no Mac available for: Go,Shell."* ]] || { echo "$output"; false; }
  grep -q "actions/runs/42/cancel" "$CALLS"
}

@test "a job that runs at the deadline is waited for, and its failure counts" {
  answer "$JOBS" "$(job Go in_progress "" mac-1)"
  answer "$JOBS.next" "$(job Go completed failure mac-1)"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 1 ]
}

@test "before the deadline a queued job is waited for" {
  export MACOS_QUEUE_SECONDS=60
  answer "$JOBS" "$(job Go queued "" "")"
  answer "$JOBS.next" "$(job Go completed success mac-1)"
  run "$ROOT/scripts/ci-macos.sh" wait 42
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"passed Go"* ]] || { echo "$output"; false; }
  [[ "$output" != *"::warning"* ]] || { echo "$output"; false; }
}

@test "wrong arguments print the usage" {
  run "$ROOT/scripts/ci-macos.sh" start main
  [ "$status" -eq 2 ]
  [[ "$output" == usage:* ]] || { echo "$output"; false; }
}
