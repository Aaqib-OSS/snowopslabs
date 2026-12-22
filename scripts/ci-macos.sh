#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Runs the macOS suites (.github/workflows/macos.yaml) as a workflow run of
# their own and turns the result into this job's: a test that fails is a
# failure, and a Mac that GitHub cannot provide is a warning. A job that waits
# for a runner itself cannot do that: GitHub cancels it, and the commit shows
# as failed.
#
# Usage: scripts/ci-macos.sh start BRANCH REF GATES   prints the run's id
#        scripts/ci-macos.sh wait RUN                 waits for it
#   BRANCH  the branch whose macos.yaml runs
#   REF     the ref it tests
#   GATES   true to run the changed-lines gates
#
# Environment:
#   GITHUB_REPOSITORY    owner/name, set by Actions
#   MACOS_QUEUE_SECONDS  how long to wait for a machine (default 1200)
#   MACOS_POLL_SECONDS   time between two looks at the run (default 30)
set -eu

usage() {
  echo "usage: scripts/ci-macos.sh start BRANCH REF GATES | wait RUN" >&2
  exit 2
}
runs="repos/${GITHUB_REPOSITORY:?set it to owner/name}/actions"

start() {
  gh api -X POST "$runs/workflows/macos.yaml/dispatches" \
    -f "ref=$1" -f "inputs[ref]=$2" -f "inputs[gates]=$3" \
    -F return_run_details=true --jq .workflow_run_id
}

# states prints "<state> <job name>" per job. GitHub gives up on a job with no
# machine by cancelling it, so only a cancelled job that had a runner failed.
states() {
  jq -r '.jobs[] | (
    if .status == "in_progress" then "running"
    elif .status != "completed" then "queued"
    elif .conclusion == "success" then "passed"
    elif .conclusion == "cancelled" and (.runner_name // "") == "" then "queued"
    else "failed" end) + " " + .name'
}

# settled succeeds when no job can change any more.
settled() {
  printf '%s' "$1" | jq -e '(.jobs | length) > 0 and all(.jobs[]; .status == "completed")' >/dev/null
}

# discard removes a run that had no machine, so the Actions page does not list
# it as failed. Best effort: the result does not depend on it.
discard() {
  gh api -X POST "$runs/runs/$1/cancel" >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6; do
    gh api -X DELETE "$runs/runs/$1" >/dev/null 2>&1 && return 0
    sleep "$poll"
  done
}

wait_for() {
  run=$1
  poll=${MACOS_POLL_SECONDS:-30}
  deadline=$(($(date +%s) + ${MACOS_QUEUE_SECONDS:-1200}))
  url="https://github.com/$GITHUB_REPOSITORY/actions/runs/$run"
  echo "macOS suites: $url"

  while :; do
    list=""
    if jobs=$(gh api "$runs/runs/$run/jobs"); then
      list=$(printf '%s' "$jobs" | states)
      settled "$jobs" && break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      case $list in
        "") ;; # GitHub did not answer, or has listed no job
        *running*) ;;
        *) break ;;
      esac
    fi
    sleep "$poll"
  done

  printf '%s\n' "$list"
  if printf '%s\n' "$list" | grep -q '^failed '; then
    echo "::error title=macOS suites failed::$url"
    return 1
  fi
  if printf '%s\n' "$list" | grep -q '^queued '; then
    skipped=$(printf '%s\n' "$list" | sed -n 's/^queued //p' | paste -sd, -)
    echo "::warning title=Not tested on macOS::GitHub had no Mac available for: $skipped. The nightly run tries again."
    discard "$run"
  fi
}

case ${1:-} in
  start) [ $# -eq 4 ] || usage && start "$2" "$3" "$4" ;;
  wait) [ $# -eq 2 ] || usage && wait_for "$2" ;;
  *) usage ;;
esac
