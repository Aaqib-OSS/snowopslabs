#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# llm-inference-serving's activation script starts each run clean, with the
# marker the checks measure from, and its teardown removes what the learner
# applied. Run against a recording kubectl.

load 'helpers/stub'

setup() {
  stub_setup
  stub_command kubectl
  ROOT="$(project_root)"
  SCRIPTS="$ROOT/scenarios/llm-inference-serving/scripts"
}

teardown() { stub_teardown; }

@test "stage-run: creates the namespace and clears what an earlier run left" {
  run "$SCRIPTS/stage-run.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "create namespace llm-serving --dry-run=client"
  assert_called kubectl "-n llm-serving delete scaledobject --all --ignore-not-found"
  assert_called kubectl "-n llm-serving delete hpa --all --ignore-not-found"
  assert_called kubectl "-n llm-serving delete deployment,service --all --ignore-not-found"
}

@test "stage-run: writes the run marker with the activation time" {
  before=$(date -u +%s)
  run "$SCRIPTS/stage-run.sh"
  [ "$status" -eq 0 ]
  marker=$(calls_for kubectl | grep "create configmap llm-run" | sed -n 's/.*activated-at=\([0-9]*\).*/\1/p')
  [ -n "$marker" ] && [ "$marker" -ge "$before" ]
}

@test "stage-run: clears the autoscaler before writing the marker" {
  run "$SCRIPTS/stage-run.sh"
  [ "$status" -eq 0 ]
  so=$(calls_for kubectl | grep -n "delete scaledobject" | cut -d: -f1)
  cm=$(calls_for kubectl | grep -n "create configmap llm-run" | cut -d: -f1)
  [ "$so" -lt "$cm" ]
}

@test "stage-run: stops when the cluster refuses, and writes no marker" {
  stub_when kubectl "delete scaledobject" 1 "the server is unavailable"
  run "$SCRIPTS/stage-run.sh"
  [ "$status" -ne 0 ]
  refute_called kubectl "create configmap llm-run"
}

@test "unstage-run: deletes the namespace with everything the learner applied" {
  run "$SCRIPTS/unstage-run.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "delete namespace llm-serving --ignore-not-found"
}

@test "unstage-run: a failed delete fails the teardown" {
  stub_exit kubectl 1
  run "$SCRIPTS/unstage-run.sh"
  [ "$status" -ne 0 ]
}
