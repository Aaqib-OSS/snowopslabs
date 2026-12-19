#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# The kubernetes-on-call path grades each step from the lab's run history: an
# incident step passes only when its last run was fixed by hand, and the
# challenge step only when its last run passed. Each check is run against no
# history, the solved step, and the shortcuts that leave a record without the
# work.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  PATH_DIR="$ROOT/learn/kubernetes-on-call"
  CHECKS="$PATH_DIR/checks"
  export LAB_STATE_DIR="$STUB_DIR/state"
  mkdir -p "$LAB_STATE_DIR/history"
  HISTORY="$LAB_STATE_DIR/history/results.jsonl"
}

teardown() { stub_teardown; }

# incident <name> <manual|auto> appends one incident run as labctl writes it.
incident() {
  outcome=resolved
  [ "$2" = auto ] && outcome=auto-resolved
  printf '{"kind":"incident","name":"%s","startedAt":"2026-05-01T10:00:00Z","endedAt":"2026-05-01T10:05:00Z","elapsedSeconds":300,"score":-1,"outcome":"%s","meta":{"category":"workload","resolvedBy":"%s","severity":"high","silent":false}}\n' \
    "$1" "$outcome" "$2" >>"$HISTORY"
}

# challenge <name> <passed|failed|aborted> appends one challenge run.
challenge() {
  printf '{"kind":"challenge","name":"%s","startedAt":"2026-05-01T10:00:00Z","endedAt":"2026-05-01T10:10:00Z","elapsedSeconds":600,"score":80,"outcome":"%s"}\n' \
    "$1" "$2" >>"$HISTORY"
}

@test "every module's check script exists and grades the step the module names" {
  refs="$(sed -n 's/^      ref: "*\([^"]*\)"*$/\1/p' "$PATH_DIR/path.yaml")"
  [ -n "$refs" ]
  for ref in $refs; do
    case "$ref" in labctl | challenge | start) continue ;; esac
    [ -f "$CHECKS/$ref.sh" ] || { echo "no check for $ref"; return 1; }
    grep -q -- " $ref\$" "$CHECKS/$ref.sh" || { echo "checks/$ref.sh does not grade $ref"; return 1; }
  done
}

@test "an incident step fails when the incident was never run" {
  run bash "$CHECKS/oom-kill.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl incident inject oom-kill"* ]] || false
}

@test "an incident step passes when its last run was fixed by hand" {
  incident oom-kill manual
  run bash "$CHECKS/oom-kill.sh"
  assert_success
}

@test "an incident step fails when labctl incident resolve undid it" {
  incident oom-kill auto
  run bash "$CHECKS/oom-kill.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl incident resolve"* ]] || false
}

@test "an older fix does not pass an incident that was run again and undone" {
  incident oom-kill manual
  incident oom-kill auto
  run bash "$CHECKS/oom-kill.sh"
  [ "$status" -ne 0 ]
}

@test "fixing a different incident does not pass the step" {
  incident crashloop-bad-config manual
  run bash "$CHECKS/oom-kill.sh"
  [ "$status" -ne 0 ]
}

@test "the challenge step passes when its last run passed" {
  challenge on-call-shift passed
  run bash "$CHECKS/on-call-shift.sh"
  assert_success
}

@test "the challenge step fails when it was never run, or its last run did not pass" {
  run bash "$CHECKS/on-call-shift.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl challenge start on-call-shift"* ]] || false

  challenge on-call-shift passed
  challenge on-call-shift failed
  run bash "$CHECKS/on-call-shift.sh"
  [ "$status" -ne 0 ]
}

@test "a fixed incident of the same name does not pass the challenge step" {
  incident on-call-shift manual
  run bash "$CHECKS/on-call-shift.sh"
  [ "$status" -ne 0 ]
}
