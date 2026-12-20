#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Shared by this path's checks. They read the lab's run history, because a
# fixed lab looks the same as one that was never broken.

# labctl sets LAB_STATE_DIR; the fallback is its default location.
HISTORY="${LAB_STATE_DIR:-${SNOWOPS_HOME:-$HOME/.snowops}/state/${CLUSTER_NAME:-snowops}}/history/results.jsonl"

# last_run <kind> <name> prints the most recent history record for that run.
last_run() {
  [ -f "$HISTORY" ] || return 0
  grep "\"kind\":\"$1\"" "$HISTORY" | grep "\"name\":\"$2\"" | tail -n 1
}

# incident_fixed_by_hand <incident> passes when the last run of the incident
# was fixed by the learner. labctl incident resolve does not count.
incident_fixed_by_hand() {
  last="$(last_run incident "$1")"
  if [ -z "$last" ]; then
    echo "No run of $1 yet. Start it with: labctl incident inject $1" >&2
    return 1
  fi
  if ! printf '%s\n' "$last" | grep -q '"resolvedBy":"manual"'; then
    echo "The last run of $1 was undone with labctl incident resolve, not fixed." >&2
    echo "  Start it again and fix it yourself: labctl incident inject $1" >&2
    return 1
  fi
}

# challenge_passed <challenge> passes when the last run of the challenge
# ended with every check passing.
challenge_passed() {
  last="$(last_run challenge "$1")"
  if [ -z "$last" ]; then
    echo "No run of $1 yet. Start it with: labctl challenge start $1" >&2
    return 1
  fi
  if ! printf '%s\n' "$last" | grep -q '"outcome":"passed"'; then
    echo "The last run of $1 did not pass. Try again: labctl challenge start $1" >&2
    return 1
  fi
}
