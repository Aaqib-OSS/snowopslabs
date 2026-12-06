#!/bin/sh
# The drill a learner walks, for the cluster suite: deploy the model server,
# measure its memory under a burst and size it from the peak, apply the
# ScaledObject, drive a second burst, and wait for it to scale out and back.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=llm-serving
target=http://llm.llm-serving.svc.cluster.local:8080/completion
peak_query='max(max_over_time(container_memory_working_set_bytes{namespace="llm-serving",container="server"}[30m]))'

burst() {
  "${LABCTL:-labctl}" traffic start --profile completion --rps 1 --target "$target"
}

# pods prints the Deployment's pods and how many of them are ready. A replica
# still downloading the model is a pod that is not ready yet.
pods() {
  kubectl -n "$ns" get deployment/llm -o 'jsonpath={.status.replicas} {.status.readyReplicas}'
}
scaled_out() { [ "$(pods | awk '{ print $1 + 0 }')" -gt 1 ]; }
back_to_one() { [ "$(pods | awk '{ print ($1 + 0) "/" ($2 + 0) }')" = 1/1 ]; }

render llm-inference-serving manifests/model-server.yaml | kubectl apply -f -
kubectl -n "$ns" rollout status deployment/llm --timeout=600s

# The peak comes from the burst, so the burst has to reach its hold first.
burst
wait_until 300 "the burst reaching the model server" \
  at_least 'sum(rate(k6_http_reqs_total{url=~"https?://llm[.]llm-serving[.:/].*"}[1m]))' 1
wait_until 300 "a queue building at the server" \
  at_least 'max_over_time(sum(llamacpp:requests_deferred{namespace="llm-serving"})[2m:10s])' 2
peak=$(prom "$peak_query")
[ -n "$peak" ] || {
  echo "Prometheus has no memory samples for the model server" >&2
  exit 1
}
mib=$(awk -v b="$peak" 'BEGIN { printf "%d", b / 1048576 + 1 }')
kubectl -n "$ns" set resources deployment/llm -c server \
  "--requests=memory=${mib}Mi" "--limits=memory=$((mib * 3 / 2))Mi"
kubectl -n "$ns" rollout status deployment/llm --timeout=600s

render llm-inference-serving manifests/scaledobject.yaml | kubectl apply -f -
wait_until 120 "KEDA creating hpa/keda-hpa-llm" kubectl -n "$ns" get hpa/keda-hpa-llm

burst
wait_until 420 "the model server scaling above one replica" scaled_out
# The burst holds for two minutes after a minute of baseline, then KEDA waits
# for the queue to stay empty before it scales back.
wait_until 900 "the model server back at one replica" back_to_one
