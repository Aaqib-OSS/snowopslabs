#!/bin/sh
# shellcheck disable=SC2034  # names here are read by the scripts that source this
# Shared by the llm-inference-serving check scripts; source it, do not run it.
#
# Every helper fails when its question goes unanswered: a cluster or a
# Prometheus that cannot reply is never read as "nothing wrong".

NS=llm-serving
DEPLOY=llm
SERVICE_URL="http://llm.$NS.svc.cluster.local:8080"
PROBE_IMAGE="${PROBE_IMAGE:-curlimages/curl:8.11.1}"
PROMETHEUS_URL="${PROMETHEUS_URL:-http://prometheus.${INGRESS_URL_SUFFIX:-${DOMAIN_SUFFIX:-${CLUSTER_NAME:-snowops}.localhost}}}"
# The k6 requests that reached the model server, whatever path they used.
K6_LLM='k6_http_reqs_total{url=~"https?://llm[.]llm-serving[.:/].*"}'
RENDER="labctl scenario render llm-inference-serving"
BURST="labctl traffic start --profile completion --rps 1 --target $SERVICE_URL/completion"

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# prom <query> prints the first sample's value, or nothing for an empty result.
# It returns 1 when Prometheus does not answer or rejects the query.
prom() {
  _body=$(curl -s -m 20 --get "$PROMETHEUS_URL/api/v1/query" \
    --data-urlencode "query=$1" 2>/dev/null) || return 1
  case "$_body" in *'"status":"success"'*) ;; *) return 1 ;; esac
  printf '%s' "$_body" | sed -n 's/.*"value":\[[^,]*,"\([^"]*\)".*/\1/p' | head -1
}

# prom_down stops with the message for a Prometheus that did not answer.
prom_down() {
  fail "Prometheus at $PROMETHEUS_URL did not answer, so this cannot be measured." \
    "Check it is up: kubectl -n ${MONITORING_NAMESPACE:-monitoring} get pods -l app.kubernetes.io/name=prometheus"
}

# gt <a> <b> succeeds when a is greater than b, both read as numbers.
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }

# to_bytes <quantity> prints a Kubernetes memory quantity (512Mi, 1Gi, 300M,
# 268435456) in bytes, and fails on anything else.
to_bytes() {
  awk -v q="$1" 'BEGIN {
    if (q !~ /^[0-9]+(\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$/) exit 1
    u = q; sub(/^[0-9.]+/, "", u)
    m["Ki"] = 1024; m["Mi"] = 1048576; m["Gi"] = 1073741824; m["Ti"] = 1099511627776
    m["k"] = 1e3; m["M"] = 1e6; m["G"] = 1e9; m["T"] = 1e12; m[""] = 1
    printf "%.0f\n", (q + 0) * m[u]
  }'
}

# mib <bytes> prints bytes as whole MiB, rounded up.
mib() { awk -v b="$1" 'BEGIN { m = b / 1048576; printf "%d\n", (m == int(m)) ? m : int(m) + 1 }'; }

# run_window sets WINDOW to the seconds since this run began (at least 60),
# read from the marker the activation writes.
run_window() {
  _at=$(kubectl -n "$NS" get configmap llm-run -o jsonpath='{.data.activated-at}' 2>/dev/null) || _at=""
  case "$_at" in
    '' | *[!0-9]*)
      fail "the run marker (ConfigMap llm-run in $NS) could not be read, so this run has no start to measure from." \
        "Start a clean run: labctl scenario up llm-inference-serving --force"
      ;;
  esac
  WINDOW=$(($(date -u +%s) - _at))
  [ "$WINDOW" -ge 60 ] || WINDOW=60
}

# probe <snippet> runs the snippet with sh in a curl pod in the namespace, so
# the request goes through the Service the way another workload's would.
probe() {
  kubectl -n "$NS" run "llm-probe-$$" --rm -i -q --restart=Never --pod-running-timeout=60s \
    --image="$PROBE_IMAGE" --command -- sh -c "$1"
}

# need_queue_scaledobject sets SO, MIN and MAX from the ScaledObject that scales
# deployment/llm, or stops naming what is wrong with it: none, a second
# autoscaler, a CPU or memory trigger, no trigger on the llama.cpp queue, a
# floor of zero, no room to scale, or KEDA not accepting it.
need_queue_scaledobject() {
  _sos=$(kubectl -n "$NS" get scaledobject \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.scaleTargetRef.kind}{"\t"}{.spec.scaleTargetRef.name}{"\n"}{end}' 2>/dev/null) ||
    fail "the ScaledObjects in $NS could not be read." "kubectl -n $NS get scaledobject"
  SO=$(printf '%s\n' "$_sos" | awk -F '\t' -v d="$DEPLOY" '$3 == d && ($2 == "" || $2 == "Deployment") { print $1; exit }')
  [ -n "$SO" ] || fail "no ScaledObject in $NS scales deployment/$DEPLOY." \
    "Write one that scales on the server's request queue: $RENDER manifests/scaledobject.yaml | kubectl apply -f -"

  _hpas=$(kubectl -n "$NS" get hpa \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.scaleTargetRef.name}{"\n"}{end}' 2>/dev/null) ||
    fail "the HorizontalPodAutoscalers in $NS could not be read." "kubectl -n $NS get hpa"
  _plain=$(printf '%s\n' "$_hpas" | awk -F '\t' -v d="$DEPLOY" -v k="keda-hpa-$SO" '$2 == d && $1 != k { printf "%s ", $1 }')
  [ -z "$_plain" ] || fail "HorizontalPodAutoscaler ${_plain}also scales deployment/$DEPLOY, so two autoscalers fight over its replicas." \
    "Leave scaling to the ScaledObject: kubectl -n $NS delete hpa $_plain"

  _trig=$(kubectl -n "$NS" get scaledobject "$SO" \
    -o jsonpath='{range .spec.triggers[*]}{.type}{"\t"}{.metadata.query}{"\n"}{end}' 2>/dev/null) ||
    fail "ScaledObject $SO could not be read." "kubectl -n $NS get scaledobject $SO -o yaml"
  _res=$(printf '%s\n' "$_trig" | awk -F '\t' '$1 == "cpu" || $1 == "memory" { print $1; exit }')
  [ -z "$_res" ] || fail "ScaledObject $SO has a $_res trigger. A model server is busy at full CPU with one request or with twenty, so resource use cannot say how many are waiting." \
    "Scale on the queue instead: a prometheus trigger on llamacpp:requests_deferred and llamacpp:requests_processing. $RENDER manifests/scaledobject.yaml | kubectl apply -f -"
  printf '%s\n' "$_trig" | awk -F '\t' '$1 == "prometheus" && $2 ~ /llamacpp:requests_(deferred|processing)/ { found = 1 } END { exit !found }' ||
    fail "ScaledObject $SO has no prometheus trigger on the llama.cpp request queue (llamacpp:requests_deferred or llamacpp:requests_processing)." \
      "Read what the server reports: kubectl -n $NS exec deploy/$DEPLOY -- curl -s localhost:8080/metrics | grep requests_" \
      "Then point the trigger's query at it: $RENDER manifests/scaledobject.yaml | kubectl apply -f -"

  _spec=$(kubectl -n "$NS" get scaledobject "$SO" \
    -o jsonpath='{.spec.minReplicaCount}{"\t"}{.spec.maxReplicaCount}{"\t"}{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) ||
    fail "ScaledObject $SO could not be read." "kubectl -n $NS get scaledobject $SO -o yaml"
  MIN=$(printf '%s' "$_spec" | cut -f1)
  MAX=$(printf '%s' "$_spec" | cut -f2)
  _ready=$(printf '%s' "$_spec" | cut -f3)
  # KEDA's own defaults when the fields are left out.
  MIN=${MIN:-0}
  MAX=${MAX:-100}
  [ "$MIN" -ge 1 ] || fail "ScaledObject $SO lets the server scale to zero. With no pod there is no queue metric to wake it, and the first request waits for a model download." \
    "Set minReplicaCount: 1"
  [ "$MAX" -gt "$MIN" ] || fail "ScaledObject $SO has maxReplicaCount $MAX and minReplicaCount $MIN, so it can never add a replica." \
    "Give it room: minReplicaCount: 1, maxReplicaCount: 3"
  [ "$_ready" = True ] || fail "KEDA has not accepted ScaledObject $SO (Ready is '${_ready:-unset}')." \
    "Read why: kubectl -n $NS describe scaledobject $SO"
}
