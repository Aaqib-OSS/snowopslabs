#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Publishes the nightly cluster-suite results: commits the working tree to the
# cluster-suite/nightly branch, pushes it and opens or updates its pull
# request. When the repository does not let Actions open pull requests, the
# branch and a compare link go to the job summary and the script succeeds;
# any other failure fails it.
#
# Usage: scripts/cluster-suite-pr.sh
# Environment: GITHUB_REPOSITORY, GITHUB_STEP_SUMMARY, GH_TOKEN (for gh)
set -eu

branch=cluster-suite/nightly
title="Nightly cluster suite: verified flags and check fixtures"
refusal="GitHub Actions is not permitted to create or approve pull requests"
body="The nightly cluster suite ran every item with a \`test/solve.sh\`.
Each item's \`verified\` flag now follows its result, and each passing
scenario's recorded check fixtures replace its old ones (docs/TESTING.md,
\"Real cluster\")."

if [ -z "$(git status --porcelain)" ]; then
  echo "No changes to publish."
  exit 0
fi

git checkout -B "$branch"
git add -A
git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
  commit -s -q -m "test(cluster): nightly verified flags and check fixtures

Tests-Not-Needed: generated from the nightly cluster-suite run"
git push --force origin "$branch"

out=$(mktemp)
trap 'rm -f "$out"' EXIT

status=0
number=$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')
if [ -n "$number" ]; then
  gh pr edit "$number" --title "$title" --body "$body" >"$out" 2>&1 || status=$?
else
  gh pr create --base main --head "$branch" --title "$title" --body "$body" >"$out" 2>&1 || status=$?
fi
cat "$out"

if [ "$status" -ne 0 ]; then
  if grep -q "$refusal" "$out"; then
    {
      echo "### Fixtures branch pushed, pull request not opened"
      echo
      echo "The repository does not allow GitHub Actions to create pull requests."
      echo "Branch: \`$branch\`"
      echo
      echo "Open it: https://github.com/${GITHUB_REPOSITORY}/compare/main...${branch}?expand=1"
    } >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    exit 0
  fi
  exit "$status"
fi
