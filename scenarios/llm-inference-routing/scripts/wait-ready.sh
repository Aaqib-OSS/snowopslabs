#!/bin/sh
# Waits for the model servers, and for the batch job to fill the first one's
# queue, so the symptom is there when the drill starts.
set -eu
. "$(dirname "$0")/../checks/_llm.sh"

kubectl -n "$NS" rollout status statefulset/chat-model --timeout=240s
for deploy in nightly-report support-chat; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=120s
done
waited=0
until [ "$(waiting chat-model-0)" -ge 5 ]; do
  [ "$waited" -lt 60 ] || fail "chat-model-0 has no queue. Look: kubectl -n $NS logs deploy/nightly-report"
  sleep 2
  waited=$((waited + 2))
done
echo "chat-model-0 has $(waiting chat-model-0) requests waiting. The other two are free."
