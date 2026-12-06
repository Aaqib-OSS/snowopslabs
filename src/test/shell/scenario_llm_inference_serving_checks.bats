#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# llm-inference-serving grades the model server from the cluster: a completion
# through the Service, a ScaledObject on the llama.cpp request queue, a replica
# history that rose and came back, and a memory limit above the measured peak
# with no OOMKill. Each check runs against the solved lab, the lab as activated,
# each shortcut that fakes the result, and a cluster or Prometheus that cannot
# answer.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  CHECKS="$ROOT/scenarios/llm-inference-serving/checks"
  export PROMETHEUS_URL=http://prometheus.test
  ACTIVATED=$(($(date -u +%s) - 1800))
  export ACTIVATED
  # A scripted kubectl for the solved lab. Each variable is what the cluster
  # holds (tabs written as \t); set to FAIL, that read fails as an unreachable
  # API would.
  stub_script kubectl <<'STUB'
answer() {
  [ "$1" = FAIL ] && exit 1
  printf '%b' "$1"
  exit 0
}
case "$*" in
  *" run "*)
    printf '%s\n' "${PROBE_OUT-}"
    exit "${PROBE_RC:-0}"
    ;;
  *"get service llm"*) [ "${SVC:-yes}" = yes ] && exit 0 || exit 1 ;;
  *"get configmap llm-run"*) answer "${ACTIVATED}" ;;
  *"get scaledobject -o"*) answer "${SOS-llm\t\tllm\n}" ;;
  *"get hpa"*) answer "${HPAS-keda-hpa-llm\tllm\n}" ;;
  *"spec.triggers"*) answer "${TRIGGERS-prometheus\tsum(llamacpp:requests_processing) + sum(llamacpp:requests_deferred)\n}" ;;
  *"minReplicaCount"*) answer "${SO_SPEC-1\t3\tTrue}" ;;
  *"{.spec.replicas}"*) answer "${DEPLOY_NOW-1\t1}" ;;
  *"resources.requests.memory"*) answer "${RES-384Mi\t512Mi}" ;;
  *"get replicaset"*) answer "${RSS-1\tllm-aaa\n2\tllm-bbb\n}" ;;
  *"get pods"*) answer "${PODS-llm-bbb-x1\t\n}" ;;
esac
exit 0
STUB
  # A scripted Prometheus. Each variable is the value one query answers; set
  # empty, the query has no samples. PROM=down refuses the connection and
  # PROM=error rejects the query.
  stub_script curl <<'STUB'
[ "${PROM:-up}" = down ] && exit 7
if [ "${PROM:-up}" = error ]; then
  printf '{"status":"error","error":"bad query"}'
  exit 0
fi
case "$*" in
  *k6_http_reqs_total*) v=${SENT-1200} ;;
  *kube_deployment_status_replicas*) v=${PEAK_REP-3} ;;
  *desired_replicas*requests_deferred*) v=${ASKED_WHILE_QUEUED-3} ;;
  *desired_replicas*) v=${DESIRED-3} ;;
  *container_memory_working_set_bytes*) v=${PEAK_MEM-314572800} ;;
  *kube_replicaset_created*) v=${RS_AGE-900.5} ;;
  *last_terminated_reason*) v=${OOM-} ;;
  *) v= ;;
esac
if [ -n "$v" ]; then
  printf '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1733400000.1,"%s"]}]}}' "$v"
else
  printf '{"status":"success","data":{"resultType":"vector","result":[]}}'
fi
STUB
}

teardown() { stub_teardown; }

# ── model-answers-through-service ────────────────────────────────────────────

ANSWER=$'code=200\nbody={"content":" Paris, the city of light.","tokens_predicted":16,"model":"model.gguf"}'

@test "answers: a completion with generated text through the Service passes" {
  PROBE_OUT="$ANSWER" run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"returned generated text"* ]] || false
  assert_called kubectl "http://llm.llm-serving.svc.cluster.local:8080/completion"
}

@test "answers: no Service, as the lab is activated, fails with the apply command" {
  SVC=no run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"there is no Service llm"* ]] || false
  [[ "$output" == *"manifests/model-server.yaml"* ]] || false
  refute_called kubectl " run "
}

@test "answers: a Service with no ready pods behind it fails" {
  PROBE_OUT=$'code=000\nbody=' run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing answered"* ]] || false
  [[ "$output" == *"fetch-model"* ]] || false
}

@test "answers: a server still loading the model (503) fails" {
  PROBE_OUT=$'code=503\nbody={"error":{"message":"Loading model"}}' run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still loading the model"* ]] || false
}

@test "answers: a server error (500) fails" {
  PROBE_OUT=$'code=500\nbody=' run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"answered 500"* ]] || false
}

@test "answers: another server behind the Service that answers 200 without a completion fails" {
  PROBE_OUT=$'code=200\nbody={"path":"/completion","method":"POST"}' run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a llama.cpp completion"* ]] || false
}

@test "answers: a completion with no generated text fails" {
  PROBE_OUT=$'code=200\nbody={"content":"","tokens_predicted":1}' run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"generated no text"* ]] || false
}

@test "answers: a probe pod that cannot run is a failure, never a pass" {
  PROBE_RC=1 PROBE_OUT="" run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe pod gave no answer"* ]] || false
}

@test "answers: a cluster that cannot answer fails" {
  SVC=FAIL run "$CHECKS/model-answers-through-service.sh"
  [ "$status" -eq 1 ]
}

# ── scaledobject-scales-on-queue ─────────────────────────────────────────────

@test "scaledobject: a prometheus trigger on the llama.cpp queue passes" {
  run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"from 1 to 3 replicas on the llama.cpp request queue"* ]] || false
}

@test "scaledobject: none, as the lab is activated, fails with the apply command" {
  SOS="" run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no ScaledObject in llm-serving scales deployment/llm"* ]] || false
  [[ "$output" == *"manifests/scaledobject.yaml"* ]] || false
}

@test "scaledobject: a plain HPA on CPU and no ScaledObject fails" {
  SOS="" HPAS=$'llm\tllm\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no ScaledObject"* ]] || false
}

@test "scaledobject: a plain HPA beside the ScaledObject fails" {
  HPAS=$'keda-hpa-llm\tllm\nllm-cpu\tllm\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"llm-cpu also scales deployment/llm"* ]] || false
}

@test "scaledobject: a ScaledObject for another workload fails" {
  SOS=$'web\t\tweb\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no ScaledObject"* ]] || false
}

@test "scaledobject: a CPU trigger fails" {
  TRIGGERS=$'cpu\t\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has a cpu trigger"* ]] || false
}

@test "scaledobject: a memory trigger beside the queue trigger fails" {
  TRIGGERS=$'prometheus\tsum(llamacpp:requests_deferred)\nmemory\t\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has a memory trigger"* ]] || false
}

@test "scaledobject: a prometheus trigger on something other than the queue fails" {
  TRIGGERS=$'prometheus\tsum(rate(llamacpp:tokens_predicted_total[1m]))\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no prometheus trigger on the llama.cpp request queue"* ]] || false
}

@test "scaledobject: a trigger on requests_processing alone passes" {
  TRIGGERS=$'prometheus\tsum(llamacpp:requests_processing{namespace="llm-serving"})\n' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 0 ]
}

@test "scaledobject: a floor of zero fails" {
  SO_SPEC=$'0\t3\tTrue' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"scale to zero"* ]] || false
}

@test "scaledobject: no minReplicaCount means KEDA's floor of zero and fails" {
  SO_SPEC=$'\t3\tTrue' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"scale to zero"* ]] || false
}

@test "scaledobject: a fixed count (min equals max) fails" {
  SO_SPEC=$'3\t3\tTrue' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"can never add a replica"* ]] || false
}

@test "scaledobject: one KEDA has not accepted fails" {
  SO_SPEC=$'1\t3\tFalse' run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has not accepted"* ]] || false
}

@test "scaledobject: a cluster that cannot list ScaledObjects fails" {
  SOS=FAIL run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be read"* ]] || false
}

@test "scaledobject: a cluster that cannot list HPAs fails" {
  HPAS=FAIL run "$CHECKS/scaledobject-scales-on-queue.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be read"* ]] || false
}

# ── scaled-out-under-burst-and-back ──────────────────────────────────────────

@test "scaling: rose under the burst on KEDA's request and back at the floor passes" {
  run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"to 3 replicas"* ]] || false
  [[ "$output" == *"back at 1"* ]] || false
  assert_called curl 'horizontalpodautoscaler="keda-hpa-llm"'
}

@test "scaling: no ScaledObject, as the lab is activated, fails" {
  SOS="" run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no ScaledObject"* ]] || false
}

@test "scaling: a CPU trigger fails even when the replicas rose and came back" {
  TRIGGERS=$'cpu\t\n' run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cpu trigger"* ]] || false
}

@test "scaling: a plain HPA beside the ScaledObject fails" {
  HPAS=$'keda-hpa-llm\tllm\nllm\tllm\n' run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
}

@test "scaling: no burst in this run fails with the traffic command" {
  SENT=0 run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no k6 requests reached the model server"* ]] || false
  [[ "$output" == *"--profile completion"* ]] || false
}

@test "scaling: no k6 series at all fails" {
  SENT="" run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no k6 requests"* ]] || false
}

@test "scaling: a single replica that copes with the burst fails" {
  PEAK_REP=1 DESIRED=1 run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"never ran more than 1 replica(s)"* ]] || false
}

@test "scaling: replicas raised by hand while the autoscaler never asked fails" {
  PEAK_REP=3 DESIRED=1 run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"never asked for more than 1"* ]] || false
}

@test "scaling: KEDA asking only while nothing was queued (a paused ScaledObject) fails" {
  ASKED_WHILE_QUEUED="" run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no request was waiting"* ]] || false
  [[ "$output" == *"paused-replicas"* ]] || false
}

@test "scaling: asks Prometheus whether KEDA wanted more replicas while requests waited" {
  run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 0 ]
  assert_called curl 'requests_deferred{namespace="llm-serving"}) >= 1'
}

@test "scaling: replicas raised with no KEDA HPA history fails" {
  DESIRED="" run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"never asked"* ]] || false
}

@test "scaling: a fixed three replicas through a ScaledObject with min equal to max fails" {
  SO_SPEC=$'3\t3\tTrue' DEPLOY_NOW=$'3\t3' run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"can never add a replica"* ]] || false
}

@test "scaling: still scaled out after the burst fails until it comes back" {
  DEPLOY_NOW=$'3\t3' run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still runs 3 replica(s)"* ]] || false
}

@test "scaling: no replica history in Prometheus fails" {
  PEAK_REP="" run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no replica history"* ]] || false
}

@test "scaling: reads the window from the run marker" {
  run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 0 ]
  assert_called curl '\[180[0-9]s\]'
}

@test "scaling: a missing run marker fails with the command for a clean run" {
  ACTIVATED=FAIL run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"run marker"* ]] || false
  [[ "$output" == *"scenario up llm-inference-serving --force"* ]] || false
}

@test "scaling: a Prometheus that does not answer fails" {
  PROM=down run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not answer"* ]] || false
}

@test "scaling: a Prometheus that rejects the query fails" {
  PROM=error run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not answer"* ]] || false
}

@test "scaling: a Deployment that cannot be read fails" {
  DEPLOY_NOW=FAIL run "$CHECKS/scaled-out-under-burst-and-back.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be read"* ]] || false
}

# ── memory-sized-above-peak ──────────────────────────────────────────────────

@test "memory: request and limit sized from the peak, through a burst with no OOMKill, passes" {
  run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"request 384Mi and limit 512Mi against a peak of 300Mi"* ]] || false
}

@test "memory: counts OOMKills only on the pods of the current ReplicaSet" {
  run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 0 ]
  assert_called curl 'pod=~"llm-bbb-.*"'
}

@test "memory: quantities in Gi are read" {
  RES=$'0.375Gi\t0.5Gi' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 0 ]
}

@test "memory: no Deployment, as the lab is activated, fails with the apply command" {
  RES=FAIL run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"manifests/model-server.yaml"* ]] || false
}

@test "memory: the server as shipped, with no request or limit, fails" {
  RES=$'\t' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no memory limit"* ]] || false
}

@test "memory: a container name that is not server is read as no limit" {
  RES="" run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no memory limit"* ]] || false
}

@test "memory: a limit with no request fails" {
  RES=$'\t512Mi' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no request"* ]] || false
}

@test "memory: a limit below the measured peak fails" {
  RES=$'200Mi\t256Mi' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not above the peak working set of 300Mi"* ]] || false
}

@test "memory: a limit far above the peak fails" {
  RES=$'384Mi\t8Gi' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"more than four times the peak"* ]] || false
}

@test "memory: a token request under half the peak fails" {
  RES=$'16Mi\t512Mi' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"less than half the peak"* ]] || false
}

@test "memory: a quantity the check cannot read fails" {
  RES=$'384Mi\t1e9' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a quantity"* ]] || false
}

@test "memory: limits set but never tested by a burst fail" {
  SENT=40 run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"have not taken a burst"* ]] || false
}

@test "memory: an OOMKill Prometheus recorded under the current limit fails" {
  OOM=1 run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"OOMKilled under the current limit"* ]] || false
}

@test "memory: an OOMKill on a current pod fails" {
  PODS=$'llm-bbb-x1\tOOMKilled\n' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"OOMKilled under the current limit"* ]] || false
  [[ "$output" == *"llm-bbb-x1"* ]] || false
}

@test "memory: an OOMKill under an earlier ReplicaSet does not count" {
  PODS=$'llm-aaa-z9\tOOMKilled\nllm-bbb-x1\t\n' run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 0 ]
}

@test "memory: no memory samples in Prometheus fails" {
  PEAK_MEM="" run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no memory samples"* ]] || false
}

@test "memory: a ReplicaSet Prometheus has not seen yet fails" {
  RS_AGE="" run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has not seen ReplicaSet llm-bbb"* ]] || false
}

@test "memory: no ReplicaSet for the Deployment fails" {
  RSS="" run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no ReplicaSet"* ]] || false
}

@test "memory: a missing run marker fails with the command for a clean run" {
  ACTIVATED=FAIL run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--force"* ]] || false
}

@test "memory: a Prometheus that does not answer fails" {
  PROM=down run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not answer"* ]] || false
}

@test "memory: pods that cannot be read fail" {
  PODS=FAIL run "$CHECKS/memory-sized-above-peak.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"pods could not be read"* ]] || false
}
