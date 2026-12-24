#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# llm-inference-routing is graded by which model server answered each chat.
# Each check runs against the solved lab, the untouched one, each shortcut,
# and a gateway that does not answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  DRILL="$ROOT/scenarios/llm-inference-routing"
  # The defaults are the solved lab: chat-model-0 busy, the others in turn.
  export QUEUE=8.0 CODE=200 SECS=0.3 SERVERS='chat-model-1 chat-model-2' STICK='chat-model-2'
  export LOG='12:00:01 200 after 0.4s from chat-model-1' LINES=10 CRDS=0 CHAT=http://chat-istio.llm-lab CLASS=0 CLASSES="class/istio\nclass/istio-remote\n" ACCEPTED=0 OTHERS=llm-lab
  stub_script kubectl <<'STUB'
case "$*" in
  *"/metrics"*) printf 'vllm:num_requests_running{model_name="m"} 2\nvllm:num_requests_waiting{model_name="m"} %s\n' "$QUEUE" ;;
  *"exec deploy/support-chat"*)
    n=$(printf '%s' "$*" | sed -n 's/.*-lt \([0-9]*\) .*/\1/p')
    pool=$SERVERS
    case "$*" in *Handbook*) pool=$STICK ;; esac
    set -- $pool
    i=0
    while [ "$i" -lt "$n" ]; do
      if [ "$CODE" = 200 ]; then echo "$CODE $SECS $1"; else echo "$CODE $SECS "; fi
      first=$1; shift; set -- "$@" "$first"; i=$((i + 1))
    done ;;
  *"CHAT_URL"*) printf %s "$CHAT" ;;
  *"logs deploy/support-chat"*) i=0; while [ "$i" -lt "$LINES" ]; do echo "$LOG"; i=$((i + 1)); done ;;
  "get crd"*) exit "$CRDS" ;;
  "get gatewayclass -o name"*) printf "$CLASSES" ;;
  "get gatewayclass"*) exit "$CLASS" ;;
  "wait --for=condition=Accepted"*) exit "$ACCEPTED" ;;
  "get gateways."*) printf '%s\n' "$OTHERS" ;;
esac
exit 0
STUB
  stub_command sleep
}

teardown() { stub_teardown; }

@test "llm routing: the solved lab passes all four checks" {
  for check in gateway-serves-model chats-avoid-busy-server same-prompt-same-server support-chat-fast; do
    run "$DRILL/checks/$check.sh"
    assert_success
  done
}

@test "llm routing: without a gateway all four fail" {
  export CODE=000 LOG='12:00:01 000 after 10.0s from nobody'
  for check in gateway-serves-model chats-avoid-busy-server same-prompt-same-server support-chat-fast; do
    run "$DRILL/checks/$check.sh"
    [ "$status" -eq 1 ]
  done
}

@test "llm routing: a gateway without a pool behind it fails, and points at the route" {
  CODE=500 run "$DRILL/checks/gateway-serves-model.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"answered HTTP 500"* ]] || false
}

@test "llm routing: a route to the Service still reaches the busy server, and fails" {
  SERVERS='chat-model-0 chat-model-1 chat-model-2' run "$DRILL/checks/chats-avoid-busy-server.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still went to chat-model-0"* ]] || false
  STICK='chat-model-0 chat-model-1 chat-model-2' run "$DRILL/checks/same-prompt-same-server.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"were spread out"* ]] || false
}

@test "llm routing: one hand-picked server does not pass for a pool" {
  SERVERS=chat-model-1 run "$DRILL/checks/chats-avoid-busy-server.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"all 12 chats went to one server"* ]] || false
}

@test "llm routing: stopping the batch job proves nothing" {
  QUEUE=0.0 run "$DRILL/checks/chats-avoid-busy-server.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no busy server to avoid"* ]] || false
}

@test "llm routing: slow answers fail" {
  SECS=4.2 run "$DRILL/checks/chats-avoid-busy-server.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"took more than three seconds"* ]] || false
}

@test "llm routing: a support chat that still meets the busy server fails" {
  LOG='12:00:01 200 after 0.4s from chat-model-0' run "$DRILL/checks/support-chat-fast.sh"
  [ "$status" -eq 1 ]
  LINES=4 run "$DRILL/checks/support-chat-fast.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"4 of the support chat's last 10"* ]] || false
}

@test "llm routing: a support chat pinned to one free server fails, however quick" {
  CHAT=http://chat-model-1.chat-model-pods.llm-lab:8000 run "$DRILL/checks/support-chat-fast.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not the gateway"* ]] || false
}

@test "llm routing: definitions the cluster has are kept, missing ones are added and labelled" {
  export GATEWAY_API_VERSION=v9.9.9 INFERENCE_EXTENSION_VERSION=v8.8.8
  run "$DRILL/scripts/install-crds.sh"
  assert_success
  refute_called kubectl "apply"
  CRDS=1 run "$DRILL/scripts/install-crds.sh"
  assert_success
  assert_called kubectl "download/v9.9.9/standard-install.yaml"
  assert_called kubectl "download/v8.8.8/manifests.yaml"
  assert_called kubectl "app.kubernetes.io/part-of=llm-inference-routing"
}

@test "llm routing: the gateway class is added when Istio does not, and must be accepted" {
  export GATEWAY_API_VERSION=v9.9.9 INFERENCE_EXTENSION_VERSION=v8.8.8
  run "$DRILL/scripts/install-crds.sh"
  assert_success
  refute_called kubectl "apply -f -"
  CLASS=1 run "$DRILL/scripts/install-crds.sh"
  assert_success
  assert_called kubectl "apply -f -"
  ACCEPTED=1 run "$DRILL/scripts/install-crds.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not accept"* ]] || false
}

@test "llm routing: teardown removes only its own definitions, and none that others use" {
  run "$DRILL/scripts/remove-crds.sh"
  assert_success
  assert_called kubectl "-l app.kubernetes.io/part-of=llm-inference-routing"
  : >"$STUB_LOG"
  OTHERS=$'llm-lab\nother' run "$DRILL/scripts/remove-crds.sh"
  assert_success
  refute_called kubectl "delete crd"
  CLASSES='class/istio\nclass/eg\n' run "$DRILL/scripts/remove-crds.sh"
  assert_success
  refute_called kubectl "delete crd"
}
