#!/bin/sh
# Creates the pool, the gateway and its route, then moves the support chat.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=llm-lab

for file in pool gateway; do
  render llm-inference-routing "manifests/$file.yaml" | kubectl apply -f -
done
kubectl -n "$ns" wait --for=condition=Programmed gateway/chat --timeout=180s
kubectl -n "$ns" rollout status deployment/chat-picker --timeout=180s
answered() {
  kubectl -n "$ns" exec deploy/support-chat -- curl -s -f -m 10 -o /dev/null http://chat-istio/v1/chat/completions \
    -H 'Content-Type: application/json' -d '{"model":"chat-small","max_tokens":2,"messages":[{"role":"user","content":"hello"}]}'
}
wait_until 120 "an answer through the gateway" answered
kubectl -n "$ns" set env deployment/support-chat CHAT_URL=http://chat-istio.llm-lab
kubectl -n "$ns" rollout status deployment/support-chat --timeout=120s
