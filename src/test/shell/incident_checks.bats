#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# Detection checks grade a learner's fix. Each one is run against the state of
# a solved lab, the state the fault leaves behind, and the wrong fixes that
# silence the symptom without repairing the cause. A check that passes any
# state but the first tells a learner they are done when they are not.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  export TARGET_NAMESPACE=shop TARGET_WORKLOAD=cart
  export DOMAIN_SUFFIX=lab.test INGRESS_URL_SUFFIX=lab.test:8081
  stub_script curl <<'STUB'
if [ "${HTTP_CODE:-200}" = "000" ]; then printf '000'; exit 7; fi
printf '%s' "${HTTP_CODE:-200}"
STUB
}

teardown() {
  stub_teardown
}

check() {
  run bash "$ROOT/incidents/$1/checks/resolved.sh"
}

# ── A workload that must be serving: crashloop-bad-config, bad-deploy-rollout ──

# REPLICAS, READY and ROLLED_OUT describe the Deployment the check asks about.
workload_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-2}" ;;
  *"get pods"*) echo "cart-7d9f-abcde   false   CrashLoopBackOff   7" ;;
esac
STUB
}

serving_checks() {
  echo crashloop-bad-config
  echo bad-deploy-rollout
}

@test "serving checks pass when every replica is ready after a completed rollout" {
  workload_stub
  for fault in $(serving_checks); do
    check "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
  done
}

@test "serving checks fail while the fault is in: the rollout has not completed" {
  workload_stub
  for fault in $(serving_checks); do
    ROLLED_OUT=no READY="" check "$fault"
    [ "$status" -ne 0 ] || { echo "$fault passed a stalled rollout"; return 1; }
    [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
    [[ "$output" == *"CrashLoopBackOff"* ]] || false
  done
}

@test "a failing serving check points at the incident hint on its own" {
  workload_stub
  for fault in $(serving_checks); do
    ROLLED_OUT=no READY="" check "$fault"
    [[ "$output" == *"'labctl incident hint' walks you in."* ]] || { echo "$fault: $output"; return 1; }
    [[ "$output" != *"challenge hint"* ]] || false
  done
}

@test "during a challenge a failing check points at the challenge hint and what it costs" {
  workload_stub
  export LAB_HINT_COMMAND="labctl challenge hint" LAB_HINT_COST=10
  for fault in $(serving_checks); do
    ROLLED_OUT=no READY="" check "$fault"
    [[ "$output" == *"'labctl challenge hint' walks you in. Each hint costs 10% of the score."* ]] || { echo "$fault: $output"; return 1; }
    [[ "$output" != *"incident hint"* ]] || false
  done
}

@test "serving checks fail the wrong fix: scaled to zero" {
  workload_stub
  for fault in $(serving_checks); do
    REPLICAS=0 READY="" check "$fault"
    [ "$status" -ne 0 ] || { echo "$fault passed a workload scaled to zero"; return 1; }
    [[ "$output" == *"scaled to 0 replicas"* ]] || false
  done
}

@test "serving checks fail when fewer replicas are ready than asked for" {
  workload_stub
  for fault in $(serving_checks); do
    REPLICAS=3 READY=1 check "$fault"
    [ "$status" -ne 0 ]
    [[ "$output" == *"1/3 replicas ready"* ]] || false
  done
}

@test "serving checks fail when the workload is gone" {
  workload_stub
  for fault in $(serving_checks); do
    DEPLOY_EXISTS=no check "$fault"
    [ "$status" -ne 0 ]
    [[ "$output" == *"deployment shop/cart not found"* ]] || false
  done
}

# ── oom-kill ──────────────────────────────────────────────────────────────────

# RS lists "<owner>=<pod-template-hash>" for each ReplicaSet scaled above zero;
# TERMINATED and EXIT_CODES are the last-terminated reasons and exit codes of
# the pods in the serving one.
oom_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*) echo "${REPLICAS-2}" ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-2}" ;;
  *"get rs"*) [ -z "${RS-cart=abc123}" ] || printf '%s\n' "${RS-cart=abc123}" ;;
  *"get pods"*"pod-template-hash=abc123"*"terminated.exitCode"*) printf '%s' "${EXIT_CODES:-}" ;;
  *"get pods"*"pod-template-hash=abc123"*) printf '%s' "${TERMINATED:-}" ;;
  *"get pods"*) echo "cart-abc123-xyz   false   OOMKilled   4" ;;
esac
STUB
}

@test "oom-kill passes when the serving pods have not been OOMKilled" {
  oom_stub
  check oom-kill
  [ "$status" -eq 0 ]
}

@test "oom-kill fails while the fault is in: the serving pods are OOMKilled" {
  oom_stub
  TERMINATED="OOMKilled OOMKilled" check oom-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"OOMKilled"* ]] || false
}

@test "oom-kill fails while the fault is in on a runtime that reports the kill as Error 137" {
  oom_stub
  TERMINATED="Error" EXIT_CODES="137" check oom-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"exit code 137"* ]] || false
}

@test "oom-kill passes pods that last exited with another code" {
  oom_stub
  TERMINATED="Error Completed" EXIT_CODES="1 0 1137" check oom-kill
  [ "$status" -eq 0 ]
}

@test "oom-kill fails while the rollout is stalled, and shows the pods" {
  oom_stub
  ROLLED_OUT=no check oom-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  [[ "$output" == *"cart-abc123-xyz"* ]] || false
}

@test "oom-kill ignores the history of pods outside the serving ReplicaSet" {
  oom_stub
  RS="$(printf 'other=zzz999\ncart=abc123')" check oom-kill
  [ "$status" -eq 0 ]
}

@test "oom-kill fails the wrong fix: scaled to zero, and says so" {
  oom_stub
  REPLICAS=0 READY="" RS="" check oom-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "oom-kill fails with a reason when the serving ReplicaSet cannot be found" {
  oom_stub
  RS="" check oom-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot find the ReplicaSet serving shop/cart"* ]] || false
}

@test "oom-kill fails when the workload is gone" {
  oom_stub
  REPLICAS="" check oom-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── service-selector-broken ───────────────────────────────────────────────────

selector_stub() {
  stub_script kubectl <<'STUB'
healthy_selector='{"app.kubernetes.io/name":"cart"}'
healthy_labels='{"app.kubernetes.io/name":"cart","tier":"web"}'
case "$*" in
  *"get ingressclass"*) printf '%s' "${INGRESS_CLASS-ingressclass.networking.k8s.io/traefik}" ;;
  *"get svc"*"ports[0].port"*) printf '8080' ;;
  *"get --raw"*) printf '%s\n' "$*" >>"$STUB_DIR/raw.calls"; [ "${PROXY:-ok}" = ok ] || { echo "Error from server (ServiceUnavailable): no endpoints available for service \"cart:8080\"" >&2; exit 1; } ;;
  *"get svc"*"jsonpath={.spec.selector}"*) printf '%s' "${SELECTOR-$healthy_selector}" ;;
  *"get deploy"*"jsonpath={.spec.template.metadata.labels}"*) printf '%s' "${LABELS-$healthy_labels}" ;;
esac
STUB
}

@test "service-selector-broken passes when the Service selects the pod template's labels" {
  selector_stub
  check service-selector-broken
  [ "$status" -eq 0 ]
  [[ "$output" == *"answers 200"* ]] || false
}

@test "service-selector-broken fails while the fault is in, naming the label that differs" {
  selector_stub
  SELECTOR='{"app.kubernetes.io/name":"cart-v2"}' check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *'Service wants "cart-v2", pods are labelled "cart"'* ]] || false
}

@test "service-selector-broken fails the wrong fix: a pod relabelled to match, so the URL answers" {
  selector_stub
  SELECTOR='{"app.kubernetes.io/name":"cart-v2"}' HTTP_CODE=200 check service-selector-broken
  [ "$status" -ne 0 ]
}

@test "service-selector-broken fails when one key of several is wrong" {
  selector_stub
  SELECTOR='{"app.kubernetes.io/name":"cart","tier":"api"}' check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *'tier: Service wants "api", pods are labelled "web"'* ]] || false
}

@test "service-selector-broken fails the wrong fix: the selector deleted outright" {
  selector_stub
  SELECTOR='{}' check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *"no selector at all"* ]] || false
}

@test "service-selector-broken fails when the selector matches but nothing answers" {
  selector_stub
  HTTP_CODE=503 check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *"returned 503"* ]] || false
}

# A cluster with no ingress controller has no IngressClass: the Service is asked
# through the API server's service proxy and curl is never called.
@test "service-selector-broken without an ingress passes through the service proxy" {
  selector_stub
  INGRESS_CLASS="" HTTP_CODE=000 check service-selector-broken
  [ "$status" -eq 0 ]
  [[ "$output" == *"answers 200 through the API server's service proxy"* ]] || false
  grep -q "get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/health" "$STUB_DIR/raw.calls"
}

@test "service-selector-broken without an ingress fails while the selector is wrong" {
  selector_stub
  INGRESS_CLASS="" SELECTOR='{"app.kubernetes.io/name":"cart-v2"}' check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *'Service wants "cart-v2", pods are labelled "cart"'* ]] || false
  [ ! -e "$STUB_DIR/raw.calls" ]
}

@test "service-selector-broken without an ingress fails when the proxy gets no answer, and says why" {
  selector_stub
  INGRESS_CLASS="" PROXY=down check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *"service proxy for shop/cart (/health) returned 000"* ]] || false
  [[ "$output" == *"no endpoints available"* ]] || false
}

@test "service-selector-broken with an ingress still asks the ingress, not the proxy" {
  selector_stub
  HTTP_CODE=503 PROXY=ok check service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *"http://cart.lab.test:8081/health returned 503"* ]] || false
  [ ! -e "$STUB_DIR/raw.calls" ]
}

# ── stray-pod-behind-service ─────────────────────────────────────────────────

stray_pod_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"rollout status"*) exit 0 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*) printf '%s' "${REPLICAS-2}" ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) printf '%s' "${READY-2}" ;;
  *"get svc"*"go-template={{range"*) printf '%s' "${SELECTOR-app.kubernetes.io/name=cart}" ;;
  *"get pods"*"custom-columns=POD"*) printf '%s\n' "${PODS-cart-abc123-xyz abc123 ReplicaSet cart-abc123}" ;;
  *"get rs"*) printf '%s' "${RS_OWNER-cart}" ;;
esac
STUB
}

@test "stray-pod-behind-service passes when selected pods belong to the Deployment and / answers" {
  stray_pod_stub
  check stray-pod-behind-service
  [ "$status" -eq 0 ]
  [[ "$output" == *"every Service-selected pod belongs"* ]] || false
}

@test "stray-pod-behind-service fails while an extra selected pod is not Deployment-owned" {
  stray_pod_stub
  PODS='cart-abc123-xyz abc123 ReplicaSet cart-abc123
cart-debug - None -' check stray-pod-behind-service
  [ "$status" -ne 0 ]
  [[ "$output" == *"not owned by deployment cart"* ]] || false
}

@test "stray-pod-behind-service fails the wrong fix: ingress answers but the stray pod remains selected" {
  stray_pod_stub
  PODS='cart-abc123-xyz abc123 ReplicaSet cart-abc123
cart-debug - None -' HTTP_CODE=200 check stray-pod-behind-service
  [ "$status" -ne 0 ]
}

@test "stray-pod-behind-service passes after the stray pod is relabelled away" {
  stray_pod_stub
  PODS='cart-abc123-xyz abc123 ReplicaSet cart-abc123' check stray-pod-behind-service
  [ "$status" -eq 0 ]
}

@test "stray-pod-behind-service fails when its Deployment is scaled to zero" {
  stray_pod_stub
  REPLICAS=0 READY= PODS='' check stray-pod-behind-service
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

# ── network-blackhole ─────────────────────────────────────────────────────────

# POLICIES lists "<name>|<policyTypes>|<ingress rules>" for each NetworkPolicy
# in the workload's namespace.
policy_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get ingressclass"*) printf '%s' "${INGRESS_CLASS-ingressclass.networking.k8s.io/traefik}" ;;
  *"get svc"*"ports[0].port"*) printf '8080' ;;
  *"get --raw"*) printf '%s\n' "$*" >>"$STUB_DIR/raw.calls"; [ "${PROXY:-ok}" = ok ] || { echo "Error from server (Forbidden): connection refused" >&2; exit 1; } ;;
  *"get networkpolicy"*)
    [ "${CLUSTER:-up}" = up ] || exit 1
    [ -z "${POLICIES:-}" ] || printf '%s\n' "$POLICIES"
    ;;
esac
STUB
}

@test "network-blackhole passes when no policy denies ingress and the app answers" {
  policy_stub
  check network-blackhole
  [ "$status" -eq 0 ]
}

@test "network-blackhole fails while the fault is in, naming the policy" {
  policy_stub
  POLICIES='default-deny-ingress|["Ingress"]|' HTTP_CODE=000 check network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"default-deny-ingress"* ]] || false
}

@test "network-blackhole fails a deny-all policy even while old connections still answer" {
  policy_stub
  POLICIES='default-deny-ingress|["Ingress"]|[]' HTTP_CODE=200 check network-blackhole
  [ "$status" -ne 0 ]
}

@test "network-blackhole passes a policy the learner opened with an allow rule" {
  policy_stub
  POLICIES='default-deny-ingress|["Ingress"]|[{"from":[{"namespaceSelector":{}}]}]' check network-blackhole
  [ "$status" -eq 0 ]
}

@test "network-blackhole leaves another deny baseline with its own allows alone" {
  policy_stub
  POLICIES="$(printf 'default-deny-all|["Ingress","Egress"]|\nallow-ingress-traffic|["Ingress"]|[{"from":[]}]')" \
    check network-blackhole
  [ "$status" -eq 0 ]
}

@test "network-blackhole fails when the policy is gone but the app does not answer" {
  policy_stub
  HTTP_CODE=502 check network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"returned 502"* ]] || false
}

@test "network-blackhole fails with a reason when the policies cannot be listed" {
  policy_stub
  CLUSTER=down check network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not list the NetworkPolicies in shop"* ]] || false
}

# ── noisy-neighbor ────────────────────────────────────────────────────────────

# LIMITS is one CPU limit per running pod (an empty line for a pod with none).
neighbor_stub() {
  export TARGET_NAMESPACE=labfault-batch TARGET_WORKLOAD=report-batch
  stub_script kubectl <<'STUB'
case "$*" in
  "get deployment"*) [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*) echo "${REPLICAS:-2}" ;;
  *"get rs"*) echo "2026-01-01T00:00:00Z ${REPLICAS:-2} abc123" ;;
  *"get pods"*"resources.limits.cpu"*) printf '%s\n' "${LIMITS-}" ;;
  *"get pods"*"nodeName"*) printf 'node-1' ;;
  *"get node"*) printf '%s' "${NODE_CPU:-4}" ;;
esac
STUB
}

@test "noisy-neighbor passes when the batch workload is gone or scaled to zero" {
  neighbor_stub
  DEPLOY_EXISTS=no check noisy-neighbor
  [ "$status" -eq 0 ]
  REPLICAS=0 check noisy-neighbor
  [ "$status" -eq 0 ]
}

@test "noisy-neighbor fails while the fault is in: the pods carry no CPU limit" {
  neighbor_stub
  LIMITS="" check noisy-neighbor
  [ "$status" -ne 0 ]
  [[ "$output" == *"only 0 of 2 pod(s)"* ]] || false
}

@test "noisy-neighbor fails when only some pods are capped" {
  neighbor_stub
  LIMITS="$(printf '500m\n\n')" check noisy-neighbor
  [ "$status" -ne 0 ]
  [[ "$output" == *"only 1 of 2 pod(s)"* ]] || false
}

@test "noisy-neighbor fails the wrong fix: a limit too large to bound anything" {
  neighbor_stub
  LIMITS="$(printf '4\n4')" check noisy-neighbor
  [ "$status" -ne 0 ]
  [[ "$output" == *"too big to be one"* ]] || false
}

@test "noisy-neighbor passes when every pod is capped within half the node" {
  neighbor_stub
  LIMITS="$(printf '500m\n500m')" check noisy-neighbor
  [ "$status" -eq 0 ]
  [[ "$output" == *"capped at 500m, 1000m in total on a 4000m node"* ]] || false
}

# ── pending-unschedulable ─────────────────────────────────────────────────────

# PENDING lists the workload's Pending pods; PODS=fail makes listing them fail.
pending_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"go-template"*) printf '%s' "${SELECTOR-app.kubernetes.io/name=cart,tier=web,}" ;;
  *"get pods -l app.kubernetes.io/name=cart,tier=web --field-selector=status.phase=Pending,spec.nodeName= "*)
    [ "${PODS:-ok}" = ok ] || exit 1
    [ -z "${PENDING:-}" ] || printf '%s\n' $PENDING
    ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-4}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-4}" ;;
  *"get pods"*) echo "cart-7d9f-abcde   true   <none>   0" ;;
esac
STUB
}

@test "pending-unschedulable passes when every replica is scheduled and ready" {
  pending_stub
  check pending-unschedulable
  [ "$status" -eq 0 ]
  [[ "$output" == *"every replica of shop/cart is scheduled and ready"* ]] || false
}

@test "pending-unschedulable fails while the fault is in: replicas are Pending" {
  pending_stub
  PENDING="pod/cart-new-1 pod/cart-new-2 pod/cart-new-3" ROLLED_OUT=no READY=2 check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"3 pod(s) of shop/cart are Pending"* ]] || false
}

@test "pending-unschedulable fails the wrong fix: scaled back to the old count, one new pod still Pending" {
  pending_stub
  PENDING="pod/cart-new-1" REPLICAS=2 READY=2 ROLLED_OUT=no check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"1 pod(s) of shop/cart are Pending"* ]] || false
}

@test "pending-unschedulable fails while recreated pods have not finished rolling out" {
  pending_stub
  ROLLED_OUT=no READY=2 check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
}

@test "pending-unschedulable fails the wrong fix: scaled to zero" {
  pending_stub
  REPLICAS=0 check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "pending-unschedulable fails with a reason when the pods cannot be listed" {
  pending_stub
  PODS=fail check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not list the pods of shop/cart"* ]] || false
}

@test "pending-unschedulable fails with a reason when the selector cannot be read" {
  pending_stub
  SELECTOR="" check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read the pod selector of shop/cart"* ]] || false
}

@test "pending-unschedulable fails when the workload is gone" {
  pending_stub
  DEPLOY_EXISTS=no check pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── liveness-probe-kill ───────────────────────────────────────────────────────

# PROBE is the container's liveness probe as JSON; PROBE_PATH, PORT and SCHEME
# are its httpGet fields; GET=fail makes the pod answer the path with an error.
liveness_stub() {
  stub_script kubectl <<'STUB'
default_probe='{"httpGet":{}}'
case "$*" in
  *"livenessProbe.httpGet.path}"*) printf '%s' "${PROBE_PATH-/health}" ;;
  *"livenessProbe.httpGet.port}"*) printf '%s' "${PORT-http}" ;;
  *"livenessProbe.httpGet.scheme}"*) printf '%s' "${SCHEME-HTTP}" ;;
  *"livenessProbe}"*) printf '%s' "${PROBE-$default_probe}" ;;
  *'ports[?(@.name=="http")].containerPort}'*) printf '8080' ;;
  *"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get pods"*"status.phase=Running"*) printf '%s' "${RUNNING-cart-abc}" ;;
  *"get --raw /api/v1/namespaces/shop/pods/"*) [ "${GET:-ok}" = ok ] || exit 1 ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-1}" ;;
  *"get pods"*) echo "cart-abc   false   <none>   4" ;;
esac
STUB
}

@test "liveness-probe-kill passes when the probe's path answers and every replica is ready" {
  liveness_stub
  check liveness-probe-kill
  [ "$status" -eq 0 ]
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/cart-abc:8080/proxy/health"
}

@test "liveness-probe-kill fails while the fault is in: the probe's path does not answer" {
  liveness_stub
  PROBE_PATH=/healthz GET=fail check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"GET /healthz on port 8080) does not succeed on cart-abc"* ]] || false
}

@test "liveness-probe-kill fails the wrong fix: a longer delay on a path that still 404s" {
  liveness_stub
  PROBE='{"httpGet":{"path":"/healthz"},"initialDelaySeconds":600}' PROBE_PATH=/healthz GET=fail \
    check liveness-probe-kill
  [ "$status" -ne 0 ]
}

@test "liveness-probe-kill fails the wrong fix: the probe deleted" {
  liveness_stub
  PROBE="" PROBE_PATH="" check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no liveness probe"* ]] || false
}

@test "liveness-probe-kill passes a probe that is not HTTP" {
  liveness_stub
  PROBE='{"tcpSocket":{"port":8080}}' PROBE_PATH="" check liveness-probe-kill
  [ "$status" -eq 0 ]
  refute_called kubectl "get --raw"
}

@test "liveness-probe-kill asks a numbered port and an HTTPS probe the way the kubelet does" {
  liveness_stub
  PORT=9443 SCHEME=HTTPS check liveness-probe-kill
  [ "$status" -eq 0 ]
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/https:cart-abc:9443/proxy/health"
}

@test "liveness-probe-kill fails with a reason when the probe names an undeclared port" {
  liveness_stub
  PORT=metrics check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"names a port the container does not declare"* ]] || false
}

@test "liveness-probe-kill fails with a reason when no pod is running to try the probe on" {
  liveness_stub
  RUNNING="" check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"no pod of shop/cart is running"* ]] || false
}

@test "liveness-probe-kill fails while the rollout has not completed" {
  liveness_stub
  ROLLED_OUT=no READY=0 check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
}

@test "liveness-probe-kill fails the wrong fix: scaled to zero" {
  liveness_stub
  REPLICAS=0 check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "liveness-probe-kill fails when the workload is gone" {
  liveness_stub
  DEPLOY_EXISTS=no check liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── probe-misconfigured ───────────────────────────────────────────────────────

# PROBE is the container's readiness probe as JSON; PROBE_PATH, PORT and
# SCHEME are its httpGet fields; GET=fail makes the pod answer the path with
# an error.
readiness_stub() {
  stub_script kubectl <<'STUB'
default_probe='{"httpGet":{}}'
case "$*" in
  *"readinessProbe.httpGet.path}"*) printf '%s' "${PROBE_PATH-/ready}" ;;
  *"readinessProbe.httpGet.port}"*) printf '%s' "${PORT-http}" ;;
  *"readinessProbe.httpGet.scheme}"*) printf '%s' "${SCHEME-HTTP}" ;;
  *"readinessProbe}"*) printf '%s' "${PROBE-$default_probe}" ;;
  *'ports[?(@.name=="http")].containerPort}'*) printf '8080' ;;
  *"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get pods"*"status.phase=Running"*) printf '%s' "${RUNNING-cart-abc}" ;;
  *"get --raw /api/v1/namespaces/shop/pods/"*) [ "${GET:-ok}" = ok ] || exit 1 ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-1}" ;;
  *"get pods"*) echo "cart-abc   false   <none>   0" ;;
esac
STUB
}

@test "probe-misconfigured passes when the probe's path answers and every replica is ready" {
  readiness_stub
  check probe-misconfigured
  [ "$status" -eq 0 ]
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/cart-abc:8080/proxy/ready"
}

@test "probe-misconfigured fails while the fault is in: the probe's path does not answer" {
  readiness_stub
  PROBE_PATH=/healthz GET=fail check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"GET /healthz on port 8080) does not succeed on cart-abc"* ]] || false
}

@test "probe-misconfigured fails the wrong fix: a longer delay on a path that still 404s" {
  readiness_stub
  PROBE='{"httpGet":{"path":"/healthz"},"initialDelaySeconds":600}' PROBE_PATH=/healthz GET=fail \
    check probe-misconfigured
  [ "$status" -ne 0 ]
}

@test "probe-misconfigured fails the wrong fix: the probe deleted" {
  readiness_stub
  PROBE="" PROBE_PATH="" check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no readiness probe"* ]] || false
}

@test "probe-misconfigured passes a probe that is not HTTP" {
  readiness_stub
  PROBE='{"tcpSocket":{"port":8080}}' PROBE_PATH="" check probe-misconfigured
  [ "$status" -eq 0 ]
  refute_called kubectl "get --raw"
}

@test "probe-misconfigured asks a numbered port and an HTTPS probe the way the kubelet does" {
  readiness_stub
  PORT=9443 SCHEME=HTTPS check probe-misconfigured
  [ "$status" -eq 0 ]
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/https:cart-abc:9443/proxy/ready"
}

@test "probe-misconfigured fails with a reason when the probe names an undeclared port" {
  readiness_stub
  PORT=metrics check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"names a port the container does not declare"* ]] || false
}

@test "probe-misconfigured fails with a reason when no pod is running to try the probe on" {
  readiness_stub
  RUNNING="" check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"no pod of shop/cart is running"* ]] || false
}

@test "probe-misconfigured fails while the rollout has not completed" {
  readiness_stub
  ROLLED_OUT=no READY=0 check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
}

@test "probe-misconfigured fails the wrong fix: scaled to zero" {
  readiness_stub
  REPLICAS=0 check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "probe-misconfigured fails when the workload is gone" {
  readiness_stub
  DEPLOY_EXISTS=no check probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── missing-secret-key ────────────────────────────────────────────────────────

# REFS is "<env>|<secret>|<key>" per variable, KEYS the Secret's keys, and
# RECORDED the variable the fault's record names.
secret_stub() {
  stub_script kubectl <<'STUB'
default_refs="$(printf 'PORT||\nAPI_TOKEN|cart-secret|api-token')"
case "$*" in
  *"get configmap labfault-missing-secret-key"*"data.env}"*) printf '%s' "${RECORDED-}" ;;
  *"secretKeyRef.key}"*) [ "${ENV_READ:-ok}" = ok ] || exit 1; printf '%s\n' "${REFS-$default_refs}" ;;
  *"get secret cart-secret"*"go-template"*) printf '%s\n' "${KEYS-api-token}" ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-1}" ;;
  *"get pods"*) echo "cart-abc   false   CreateContainerConfigError   0" ;;
esac
STUB
}

@test "missing-secret-key passes when every Secret key it reads exists and the replicas are ready" {
  secret_stub
  RECORDED=API_TOKEN check missing-secret-key
  [ "$status" -eq 0 ]
}

@test "missing-secret-key fails while the fault is in, showing only what get pods shows" {
  secret_stub
  RECORDED=API_TOKEN KEYS=API_TOKEN ROLLED_OUT=no READY=0 check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  [[ "$output" == *"CreateContainerConfigError"* ]] || false
  [[ "$output" != *"api-token"* ]] || false
}

@test "missing-secret-key passes when the reference names the key the Secret has now" {
  secret_stub
  RECORDED=API_TOKEN REFS="API_TOKEN|cart-secret|API_TOKEN" KEYS=API_TOKEN check missing-secret-key
  [ "$status" -eq 0 ]
}

@test "missing-secret-key fails the wrong fix: the reference marked optional, pods up without the key" {
  secret_stub
  RECORDED=API_TOKEN KEYS=API_TOKEN check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *'API_TOKEN reads key "api-token" of Secret cart-secret, which does not have it'* ]] || false
}

@test "missing-secret-key fails the wrong fix: the variable removed" {
  secret_stub
  RECORDED=API_TOKEN REFS="PORT||" KEYS=API_TOKEN check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"API_TOKEN no longer comes from a Secret"* ]] || false
}

@test "missing-secret-key fails the wrong fix: the value hardcoded in the pod template" {
  secret_stub
  RECORDED=API_TOKEN REFS="$(printf 'PORT||\nAPI_TOKEN||')" KEYS=API_TOKEN check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"API_TOKEN no longer comes from a Secret"* ]] || false
}

@test "missing-secret-key passes a healthy lab with no record" {
  secret_stub
  check missing-secret-key
  [ "$status" -eq 0 ]
}

@test "missing-secret-key fails with a reason when the environment cannot be read" {
  secret_stub
  ENV_READ=fail check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the environment of shop/cart"* ]] || false
}

@test "missing-secret-key fails the wrong fix: scaled to zero" {
  secret_stub
  REPLICAS=0 check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "missing-secret-key fails when the workload is gone" {
  secret_stub
  DEPLOY_EXISTS=no check missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── cpu-throttling ────────────────────────────────────────────────────────────

# LIMIT is the container's CPU limit; DEMAND and ORIGINAL come from the record.
throttle_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap labfault-cpu-throttling"*"demand-millicores}"*) printf '%s' "${DEMAND-40}" ;;
  *"get configmap labfault-cpu-throttling"*"original-limit}"*) printf '%s' "${ORIGINAL-200m}" ;;
  *"resources.limits.cpu}"*) printf '%s' "${LIMIT-200m}" ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-${REPLICAS:-1}}" ;;
  *"get pods"*) echo "cart-abc   false   <none>   0" ;;
esac
STUB
}

@test "cpu-throttling passes when the limit has headroom over the measured demand" {
  throttle_stub
  check cpu-throttling
  [ "$status" -eq 0 ]
  LIMIT=80m check cpu-throttling
  [ "$status" -eq 0 ]
}

@test "cpu-throttling fails while the fault is in: the limit is a third of the demand" {
  throttle_stub
  LIMIT=13m check cpu-throttling
  [ "$status" -ne 0 ]
  [[ "$output" == *"not sized for the load it serves"* ]] || false
}

@test "cpu-throttling fails a half fix: a limit below twice the demand" {
  throttle_stub
  LIMIT=79m check cpu-throttling
  [ "$status" -ne 0 ]
}

@test "cpu-throttling fails the wrong fix: scaled out under the same low limit" {
  throttle_stub
  LIMIT=13m REPLICAS=4 check cpu-throttling
  [ "$status" -ne 0 ]
}

@test "cpu-throttling passes with the limit removed" {
  throttle_stub
  LIMIT="" check cpu-throttling
  [ "$status" -eq 0 ]
}

@test "cpu-throttling passes a rollback to an original limit below the usual headroom" {
  throttle_stub
  DEMAND=40 ORIGINAL=60m LIMIT=60m check cpu-throttling
  [ "$status" -eq 0 ]
}

@test "cpu-throttling passes a healthy lab with no record" {
  throttle_stub
  DEMAND="" ORIGINAL="" LIMIT=13m check cpu-throttling
  [ "$status" -eq 0 ]
}

@test "cpu-throttling fails while the rollout has not completed" {
  throttle_stub
  ROLLED_OUT=no READY=0 check cpu-throttling
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
}

@test "cpu-throttling fails the wrong fix: scaled to zero" {
  throttle_stub
  REPLICAS=0 check cpu-throttling
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "cpu-throttling fails when the workload is gone" {
  throttle_stub
  DEPLOY_EXISTS=no check cpu-throttling
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── hpa-not-scaling ───────────────────────────────────────────────────────────

# HPA is what the check's template prints for the workload's autoscaler:
# name|min|max|desired|current|ScalingActive|CPU reading|its %|target %|target a pod|last scale.
# CPU is the container's "<request>|<limit>" and DEMAND what a pod used under the
# load, in millicores. RECORD is yes, no, or down for a cluster that cannot answer.
autoscaler_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap labfault-hpa-not-scaling"*"-o name"*)
    [ "${RECORD:-yes}" != down ] || exit 1
    [ "${RECORD:-yes}" = no ] || echo configmap/labfault-hpa-not-scaling
    ;;
  *"get configmap labfault-hpa-not-scaling"*"min-replicas}"*) printf '%s' "${ORIGINAL_MIN-1}" ;;
  *"get configmap labfault-hpa-not-scaling"*"demand-millicores}"*) printf '%s' "${DEMAND-40}" ;;
  *"get deploy"*"resources.requests.cpu}|"*) printf '%s' "${CPU-50m|200m}" ;;
  *"get hpa"*) [ "${HPA-}" != down ] || exit 1; [ -z "${HPA-}" ] || printf '%s\n' "$HPA" ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-${REPLICAS:-2}}" ;;
  *"get pods"*) echo "cart-abc   false   <none>   0" ;;
esac
STUB
}
HPA_SOLVED='cart|1|5|2|2|True|20m|40|40||2026-12-27T10:00:00Z'
HPA_BROKEN='cart|1|5|0|1|False|||40||'

@test "hpa-not-scaling passes when the autoscaler reads CPU and has scaled the workload" {
  autoscaler_stub
  HPA="$HPA_SOLVED" check hpa-not-scaling
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "hpa-not-scaling still passes after the load ended and the replicas went back down" {
  autoscaler_stub
  REPLICAS=1 HPA='cart|1|5|1|1|True|1m|2|40||2026-12-27T10:00:00Z' check hpa-not-scaling
  [ "$status" -eq 0 ]
}

@test "hpa-not-scaling passes a CPU target that needs no request" {
  autoscaler_stub
  CPU='|' HPA='cart|1|5|2|2|True|20m|||20m|2026-12-27T10:00:00Z' check hpa-not-scaling
  [ "$status" -eq 0 ]
}

@test "hpa-not-scaling passes when a hand scale-up is already the count the autoscaler asks for" {
  autoscaler_stub
  HPA='cart|1|5|2|2|True|20m|40|40||' check hpa-not-scaling
  [ "$status" -eq 0 ]
}

@test "hpa-not-scaling passes other numbers that leave the load above the target" {
  autoscaler_stub
  # request|limit | the autoscaler
  while IFS=';' read -r cpu hpa; do
    CPU="$cpu" HPA="$hpa" check hpa-not-scaling
    [ "$status" -eq 0 ] || { echo "$cpu $hpa: $output"; return 1; }
  done <<'TABLE'
80m|200m;cart|1|5|2|2|True|20m|25|40||2026-12-27T10:00:00Z
200m|;cart|1|5|2|2|True|20m|10|10||2026-12-27T10:00:00Z
|50m;cart|1|5|2|2|True|20m|40|40||2026-12-27T10:00:00Z
TABLE
}

@test "hpa-not-scaling fails while the fault is in: the autoscaler has no reading" {
  autoscaler_stub
  REPLICAS=1 HPA="$HPA_BROKEN" check hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot work out how many replicas"* ]] || false
  [[ "$output" == *"labctl incident hint"* ]] || false
  [[ "$output" != *"request"* ]] || false
}

@test "hpa-not-scaling fails each wrong fix" {
  autoscaler_stub
  # state | replicas | request|limit | the autoscaler | what the message says
  while IFS=';' read -r why replicas cpu hpa want; do
    REPLICAS="$replicas" CPU="$cpu" HPA="$hpa" check hpa-not-scaling
    [ "$status" -ne 0 ] || { echo "$why passed"; return 1; }
    [[ "$output" == *"$want"* ]] || { echo "$why: $output"; return 1; }
  done <<'TABLE'
scaled by hand;4;|;cart|1|5|0|4|False|||40||;cannot work out how many replicas
autoscaler deleted;1;|;;has no autoscaler any more
minimum raised;3;|;cart|3|5|3|3|False|||40||2026-12-27T10:00:00Z;had a minimum of 1
minimum raised, request back;3;50m|200m;cart|3|5|3|3|True|13m|26|40||2026-12-27T10:00:00Z;had a minimum of 1
maximum lowered, request back;1;50m|200m;cart|1|1|1|1|True|40m|80|40||2026-12-27T10:00:00Z;at most 1 replicas
scaling on memory instead;2;|;cart|1|5|2|2|True|||||2026-12-27T10:00:00Z;does not read the CPU use
request too large to act on;1;2|2;cart|1|5|1|1|True|40m|2|40||;aims for 800m of CPU a pod
request too large, a hand scale-up taken back;1;2|2;cart|1|5|1|1|True|40m|2|40||2026-12-27T10:00:00Z;aims for 800m of CPU a pod
request twice what it was, a hand scale-up taken back;1;100m|200m;cart|1|5|1|1|True|40m|40|40||2026-12-27T10:00:00Z;aims for 40m of CPU a pod
no request and too large a limit;1;|2;cart|1|5|1|1|True|40m|2|40||2026-12-27T10:00:00Z;aims for 800m of CPU a pod
target raised, a hand scale-up taken back;1;50m|200m;cart|1|5|1|1|True|40m|80|90||2026-12-27T10:00:00Z;aims for 45m of CPU a pod
target in millicores too high, a hand scale-up taken back;1;|;cart|1|5|1|1|True|40m|||1|2026-12-27T10:00:00Z;aims for 1000m of CPU a pod
scaled by hand past what the load needs;4;50m|200m;cart|1|5|4|4|True|2m|4|40||;has not scaled it
scaled to zero;0;|;cart|1|5|0|0|False|||40||;scaled to 0 replicas
TABLE
}

@test "hpa-not-scaling fails while the new pods are not ready" {
  autoscaler_stub
  ROLLED_OUT=no READY=1 HPA="$HPA_SOLVED" check hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
}

@test "hpa-not-scaling fails with a reason when the workload is gone or the cluster cannot answer" {
  autoscaler_stub
  DEPLOY_EXISTS=no HPA="$HPA_SOLVED" check hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
  RECORD=down HPA="$HPA_SOLVED" check hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"Is the cluster reachable?"* ]] || false
  HPA=down check hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the autoscalers"* ]] || false
}

@test "hpa-not-scaling passes a healthy lab with no record" {
  autoscaler_stub
  RECORD=no HPA="" check hpa-not-scaling
  [ "$status" -eq 0 ]
}

# ── dns-egress-blocked ────────────────────────────────────────────────────────

# POLICIES is "<name>|<policyTypes>|<egress rules>" per policy; UPSTREAM the
# app's UPSTREAM_URL; RECORDED the upstream the fault's record names.
egress_stub() {
  stub_script kubectl <<'STUB'
url=http://echo-server.echo-server.svc.cluster.local:8080/
baseline='default-deny-egress|["Egress"]|[{"ports":[{"port":8080,"protocol":"TCP"}]},{"ports":[{"port":53,"protocol":"UDP"}]}]'
case "$*" in
  *"get configmap labfault-dns-egress-blocked"*"data.upstream}"*) printf '%s' "${RECORDED-$url}" ;;
  *'env[?(@.name=="UPSTREAM_URL")].value}'*) printf '%s' "${UPSTREAM-$url}" ;;
  *"get networkpolicy"*)
    [ "${CLUSTER:-up}" = up ] || exit 1
    [ -z "${POLICIES-$baseline}" ] || printf '%s\n' "${POLICIES-$baseline}"
    ;;
  *"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get pods"*"status.phase=Running"*) printf '%s' "${RUNNING-cart-abc}" ;;
  *"containers[0].ports[0].containerPort}"*) printf '8080' ;;
  *"get --raw /api/v1/namespaces/shop/pods/cart-abc:8080/proxy/"*)
    [ "${GET:-ok}" = ok ] || exit 1
    printf '%s' "${BODY-{\"service\":\"cart\",\"upstreamStatus\":200\}}"
    ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-1}" ;;
  *"get pods"*) echo "cart-abc   true   <none>   0" ;;
esac
STUB
}

# An image older than UPSTREAM_URL ignores it and answers 200 without calling
# anything, which is a lab where the fault never happened, not a fix.
@test "dns-egress-blocked fails an app that answers without calling its upstream" {
  egress_stub
  BODY='{"service":"cart"}' check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"answers without calling its upstream"* ]] || false
  [[ "$output" == *"labctl app build cart"* ]] || false
}

@test "dns-egress-blocked passes when the app reaches its upstream by name behind an egress baseline" {
  egress_stub
  check dns-egress-blocked
  [ "$status" -eq 0 ]
}

@test "dns-egress-blocked fails while the fault is in: a request that calls the upstream fails" {
  egress_stub
  GET=fail check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"calls its upstream still fails on cart-abc"* ]] || false
}

@test "dns-egress-blocked passes a DNS rule in a policy of its own" {
  egress_stub
  POLICIES="$(printf 'default-deny-egress|["Egress"]|[{"ports":[{"port":8080}]}]\nallow-dns|["Egress"]|[{"ports":[{"port":53,"protocol":"UDP"}],"to":[{"namespaceSelector":{}}]}]')" \
    check dns-egress-blocked
  [ "$status" -eq 0 ]
}

@test "dns-egress-blocked fails the wrong fix: the egress policy deleted" {
  egress_stub
  POLICIES="" check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing restricts egress from shop any more"* ]] || false
}

@test "dns-egress-blocked fails the wrong fix: a rule that allows all egress" {
  egress_stub
  POLICIES='default-deny-egress|["Egress"]|[{"ports":[{"port":8080}]},{}]' check dns-egress-blocked
  [ "$status" -ne 0 ]
  POLICIES="$(printf 'default-deny-egress|["Egress"]|[{"ports":[{"port":8080}]}]\nallow-all|["Egress"]|[{}]')" check dns-egress-blocked
  [ "$status" -ne 0 ]
}

@test "dns-egress-blocked fails the wrong fix: the upstream addressed by IP" {
  egress_stub
  UPSTREAM=http://10.43.207.135:8080/ check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer calls its upstream at http://echo-server"* ]] || false
}

@test "dns-egress-blocked fails the wrong fix: the upstream call switched off" {
  egress_stub
  UPSTREAM="" check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *'UPSTREAM_URL is ""'* ]] || false
}

@test "dns-egress-blocked passes a healthy lab with no record and no policy" {
  egress_stub
  RECORDED="" UPSTREAM="" POLICIES="" check dns-egress-blocked
  [ "$status" -eq 0 ]
}

@test "dns-egress-blocked fails with a reason when the policies cannot be listed" {
  egress_stub
  CLUSTER=down check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not list the NetworkPolicies in shop"* ]] || false
}

@test "dns-egress-blocked fails with a reason when no pod is running" {
  egress_stub
  RUNNING="" check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"no pod of shop/cart is running"* ]] || false
}

@test "dns-egress-blocked fails while the rollout has not completed, or scaled to zero, or gone" {
  egress_stub
  ROLLED_OUT=no READY=0 check dns-egress-blocked
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  REPLICAS=0 check dns-egress-blocked
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
  DEPLOY_EXISTS=no check dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── webhook-cert-expired ──────────────────────────────────────────────────────

# COMPLIANT is what the API server says to a pod like the workload's own,
# NONCOMPLIANT to one without the label: admitted, refused (by the webhook) or
# other (refused by another admission check). HOOKS is "<name>|<failurePolicy>"
# per webhook in the configuration, empty when it is gone. Every dry-run
# request is kept in dry-run.json.
webhook_stub() {
  stub_script kubectl <<'STUB'
[ "${CLUSTER:-up}" = up ] || { echo "The connection to the server was refused" >&2; exit 1; }
case "$*" in
  *"get configmap labfault-webhook-cert-expired"*"data.webhook}"*) printf '%s' "${RECORDED-pod-policy}" ;;
  *"get configmap labfault-webhook-cert-expired"*"data.label}"*) printf 'app.kubernetes.io/name' ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"get deploy"*"jsonpath={.spec.template.spec}"*) printf '%s' '{"containers":[{"image":"cart:1.4","name":"cart"}]}' ;;
  *"get deploy"*"jsonpath={.spec.template.metadata.labels}"*) printf '%s' '{"app.kubernetes.io/name":"cart"}' ;;
  *"get validatingwebhookconfiguration pod-policy"*)
    hooks="${HOOKS-require-labels.pod-policy.svc|Fail}"
    [ -n "$hooks" ] || { echo 'Error from server (NotFound): validatingwebhookconfigurations "pod-policy" not found' >&2; exit 1; }
    printf '%s\n' "$hooks"
    ;;
  *"create --dry-run=server"*)
    pod="$(cat)"
    printf '%s\n' "$pod" >>"$STUB_DIR/dry-run.json"
    case "$pod" in
      *'"labels":{}'*) answer="${NONCOMPLIANT:-refused}" ;;
      *) answer="${COMPLIANT:-admitted}" ;;
    esac
    case "$answer" in
      admitted) echo "pod/admission-check-x7k2p created (server dry run)" ;;
      refused)
        case "$pod" in
          *'"labels":{}'*) echo 'Error from server (Forbidden): admission webhook "require-labels.pod-policy.svc" denied the request: pod has no app.kubernetes.io/name label; every pod here needs one' >&2 ;;
          *) echo 'Error from server (InternalError): Internal error occurred: failed calling webhook "require-labels.pod-policy.svc": failed to call webhook: Post "https://pod-policy-webhook.pod-policy.svc:443/validate?timeout=5s": tls: failed to verify certificate: x509: certificate has expired or is not yet valid' >&2 ;;
        esac
        exit 1
        ;;
      other)
        echo 'Error from server: admission webhook "validate.kyverno.svc-fail" denied the request: require-team-label' >&2
        exit 1
        ;;
    esac
    ;;
esac
STUB
}

@test "webhook-cert-expired passes when pods are admitted and the label rule still refuses one without the label" {
  webhook_stub
  check webhook-cert-expired
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "webhook-cert-expired tries pods built from the workload's own template, with and without its labels" {
  webhook_stub
  check webhook-cert-expired
  grep -q '"namespace":"shop","labels":{"app.kubernetes.io/name":"cart"}},"spec":{"containers":\[{"image":"cart:1.4"' "$STUB_DIR/dry-run.json"
  grep -q '"labels":{}},"spec":{"containers":\[{"image":"cart:1.4"' "$STUB_DIR/dry-run.json"
}

@test "webhook-cert-expired fails while the fault is in: a pod like the workload's own is refused" {
  webhook_stub
  COMPLIANT=refused check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"a new pod of shop/cart is still refused"* ]] || false
  [[ "$output" == *"x509: certificate has expired"* ]] || false
}

@test "webhook-cert-expired fails the wrong fix: the webhook deleted" {
  webhook_stub
  HOOKS="" NONCOMPLIANT=admitted check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"ValidatingWebhookConfiguration pod-policy is gone"* ]] || false
}

@test "webhook-cert-expired fails the wrong fix: failurePolicy Ignore, with or without a valid certificate" {
  webhook_stub
  HOOKS='require-labels.pod-policy.svc|Ignore' NONCOMPLIANT=admitted check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"failurePolicy Ignore"* ]] || false
  HOOKS='require-labels.pod-policy.svc|Ignore' check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"failurePolicy Ignore"* ]] || false
}

@test "webhook-cert-expired fails the wrong fix: the rule narrowed until it checks nothing in the namespace" {
  webhook_stub
  NONCOMPLIANT=admitted check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"a pod without the app.kubernetes.io/name label is admitted in shop"* ]] || false
}

@test "webhook-cert-expired fails when the pod without the label is refused by another check, not the webhook" {
  webhook_stub
  NONCOMPLIANT=other check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"but not by the webhook in pod-policy"* ]] || false
}

@test "webhook-cert-expired passes a healthy lab with no record and no webhook" {
  webhook_stub
  RECORDED="" HOOKS="" NONCOMPLIANT=admitted check webhook-cert-expired
  [ "$status" -eq 0 ]
}

@test "webhook-cert-expired fails with a reason when the cluster cannot answer, or the workload is gone or scaled to zero" {
  webhook_stub
  CLUSTER=down check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL:"* ]] || false
  DEPLOY_EXISTS=no check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
  REPLICAS=0 check webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

# ── tls-cert-renewal-failed ───────────────────────────────────────────────────

# tls_pki makes, once per file, the certificates the check reads, with real
# openssl: the lab CA; valid.crt (signed by it, 90 days); expired.crt (signed by
# it, ran out in 2024); fake.crt (self-signed, claims to be lab-ca, valid for
# ten years, the pasted-by-hand certificate).
tls_pki() {
  PKI="$BATS_FILE_TMPDIR/tls-pki"
  export PKI
  [ ! -f "$PKI/fake.crt" ] || return 0
  mkdir -p "$PKI"
  : >"$PKI/index.txt"
  echo 01 >"$PKI/serial"
  printf '%s\n' '[ req ]' 'distinguished_name = dn' 'prompt = no' '[ dn ]' 'CN = cart.lab.test' \
    '[ ca ]' 'default_ca = lab' '[ lab ]' "database = $PKI/index.txt" "new_certs_dir = $PKI" \
    "serial = $PKI/serial" 'default_md = sha256' 'policy = any' 'unique_subject = no' \
    '[ any ]' 'commonName = supplied' >"$PKI/openssl.cnf"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=lab-ca \
    -keyout "$PKI/ca.key" -out "$PKI/ca.crt" >/dev/null 2>&1
  openssl req -new -newkey rsa:2048 -nodes -subj /CN=cart.lab.test \
    -keyout "$PKI/leaf.key" -out "$PKI/leaf.csr" >/dev/null 2>&1
  openssl x509 -req -in "$PKI/leaf.csr" -CA "$PKI/ca.crt" -CAkey "$PKI/ca.key" -CAcreateserial \
    -days 90 -out "$PKI/valid.crt" >/dev/null 2>&1
  openssl ca -batch -notext -config "$PKI/openssl.cnf" -cert "$PKI/ca.crt" -keyfile "$PKI/ca.key" \
    -in "$PKI/leaf.csr" -out "$PKI/expired.crt" -startdate 240101000000Z -enddate 240401000000Z >/dev/null 2>&1
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=lab-ca \
    -keyout "$PKI/fake.key" -out "$PKI/fake.crt" >/dev/null 2>&1
}

# SERVED names the certificate in the ingress's Secret (valid, expired or
# fake; empty for a Secret with none). INGRESS_TLS is "<secret>|<hosts>" for
# the ingress's tls section. CERTS is "<name>|<secret>|<Ready>|<issuer
# kind>|<issuer name>" for each Certificate. ISSUER_READY is the Ready status of
# the issuer the Certificate names; LAB_CA_SECRET is the key pair Secret of the
# working issuer, empty when the issuer is gone.
tls_stub() {
  tls_pki
  stub_script kubectl <<'STUB'
[ "${CLUSTER:-up}" = up ] || { echo "The connection to the server was refused" >&2; exit 1; }
cert_b64() { base64 <"$PKI/$1.crt" | tr -d '\n'; }
case "$*" in
  *"get ingress"*"rules[0].host"*) printf '%s' "${INGRESS_HOST-cart.lab.test}" ;;
  *"get ingress"*"spec.tls[*]"*)
    tls="${INGRESS_TLS-cart-tls-secret|cart.lab.test}"
    [ -z "$tls" ] || printf '%s\n' "$tls"
    ;;
  *"get clusterissuer lab-ca-issuer"*"spec.ca.secretName"*) printf '%s' "${LAB_CA_SECRET-lab-ca-secret}" ;;
  *"get secret lab-ca-secret"*) cert_b64 ca ;;
  *"get secret"*) [ -z "${SERVED-valid}" ] || cert_b64 "${SERVED-valid}" ;;
  *"get certificate"*"message"*) printf 'Issuing certificate as Secret does not exist' ;;
  *"get certificate"*) printf '%s\n' "${CERTS-cart-tls|cart-tls-secret|True|ClusterIssuer|lab-ca-issuer}" ;;
  *"get clusterissuer"*"Ready"*) printf '%s' "${ISSUER_READY-True}" ;;
  *"get issuer"*"Ready"*) printf '%s' "${ISSUER_READY-True}" ;;
esac
STUB
}

@test "tls-cert-renewal-failed passes when the ingress serves an unexpired lab CA certificate that a Ready Certificate renews" {
  tls_stub
  check tls-cert-renewal-failed
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"OK: cart.lab.test is served with a lab CA certificate"* ]] || false
}

@test "tls-cert-renewal-failed passes when the learner gave the broken issuer its CA Secret, and when the Certificate uses a namespaced Issuer" {
  tls_stub
  CERTS='cart-tls|cart-tls-secret|True|ClusterIssuer|internal-ca-issuer' check tls-cert-renewal-failed
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  CERTS='cart-tls|cart-tls-secret|True|Issuer|lab-ca' check tls-cert-renewal-failed
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "tls-cert-renewal-failed passes when the learner renamed the Certificate and its Secret, as long as the ingress serves them" {
  tls_stub
  INGRESS_TLS='cart-cert|cart.lab.test' CERTS='renewed|cart-cert|True|ClusterIssuer|lab-ca-issuer' check tls-cert-renewal-failed
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "tls-cert-renewal-failed fails the untouched lab: the served certificate is expired and the Certificate is not Ready" {
  tls_stub
  SERVED=expired ISSUER_READY=False CERTS='cart-tls|cart-tls-secret|False|ClusterIssuer|internal-ca-issuer' check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"certificate served for cart.lab.test is expired"* ]] || false
  [[ "$output" == *"notAfter=Apr  1 00:00:00 2024"* ]] || false
}

@test "tls-cert-renewal-failed fails the wrong fix: a hand-made self-signed certificate with a long expiry in the Secret" {
  tls_stub
  SERVED=fake check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"was not signed by the lab CA"* ]] || false
  SERVED=fake CERTS='cart-tls|cart-tls-secret|False|ClusterIssuer|internal-ca-issuer' ISSUER_READY=False check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"was not signed by the lab CA"* ]] || false
}

@test "tls-cert-renewal-failed fails the wrong fix: the broken issuer given a new CA of its own, and says to use the lab CA's key pair" {
  tls_stub
  SERVED=fake CERTS='cart-tls|cart-tls-secret|True|ClusterIssuer|internal-ca-issuer' ISSUER_READY=True check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"was not signed by the lab CA"* ]] || false
  [[ "$output" == *"give the issuer the lab CA's key pair"* ]] || false
  [[ "$output" != *"not renewed by anything"* ]] || false
}

@test "tls-cert-renewal-failed fails the wrong fix: TLS removed from the ingress" {
  tls_stub
  INGRESS_TLS= check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no tls section"* ]] || false
  [[ "$output" == *"plain HTTP"* ]] || false
}

@test "tls-cert-renewal-failed fails when the ingress's tls section does not cover its host" {
  tls_stub
  INGRESS_TLS='cart-tls-secret|other.lab.test' check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"no tls entry of ingress shop/cart covers cart.lab.test"* ]] || false
}

@test "tls-cert-renewal-failed fails a valid lab CA certificate pasted into the Secret while the Certificate still cannot be issued" {
  tls_stub
  CERTS='cart-tls|cart-tls-secret|False|ClusterIssuer|internal-ca-issuer' ISSUER_READY=False check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"Certificate shop/cart-tls is not Ready"* ]] || false
  [[ "$output" == *"Secret does not exist"* ]] || false
}

@test "tls-cert-renewal-failed fails a Ready Certificate whose issuer still cannot sign, because the next renewal would fail" {
  tls_stub
  CERTS='cart-tls|cart-tls-secret|True|ClusterIssuer|internal-ca-issuer' ISSUER_READY=False check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"internal-ca-issuer, which is not Ready"* ]] || false
}

@test "tls-cert-renewal-failed fails when no Certificate manages the Secret the ingress serves" {
  tls_stub
  CERTS='other|other-secret|True|ClusterIssuer|lab-ca-issuer' check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"no Certificate in shop manages Secret cart-tls-secret"* ]] || false
  CERTS= check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"no Certificate in shop manages Secret cart-tls-secret"* ]] || false
}

@test "tls-cert-renewal-failed fails when the Secret was deleted and cert-manager cannot reissue it from the broken issuer" {
  tls_stub
  SERVED= ISSUER_READY=False CERTS='cart-tls|cart-tls-secret|False|ClusterIssuer|internal-ca-issuer' check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no certificate"* ]] || false
}

@test "tls-cert-renewal-failed fails with a reason when the Secret holds no certificate, the lab CA is gone or the cluster cannot answer" {
  tls_stub
  SERVED= check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no certificate"* ]] || false
  LAB_CA_SECRET= check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the lab CA"* ]] || false
  CLUSTER=down check tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read ingress shop/cart"* ]] || false
}

# ── rbac-forbidden-serviceaccount ─────────────────────────────────────────────

# ACCESS is what the pod-reporter's ServiceAccount may do: least (read the
# app's pods, list its services), none, readall (get, list and watch on every
# resource), wildverbs (every verb on pods and services), podsonly (pods but not
# services) or admin. GRANT_FOR is the identity the grants belong to; WIDE=yes
# grants them in every namespace; DEFAULT_CAN=yes lets ops' default account list
# pods too; RUNS_AS the reporter's serviceAccountName; CRB_ROLES the
# ClusterRoles bound to the reporter's account; LOG_LINE its latest log line.
rbac_stub() {
  stub_script kubectl <<'STUB'
[ "${CLUSTER:-up}" = up ] || { echo "The connection to the server was refused" >&2; exit 1; }
sa=system:serviceaccount:ops:pod-reporter
case "$*" in
  *"auth can-i"*)
    case "$*" in
      *"--as=system:serviceaccount:ops:default"*)
        [ "${DEFAULT_CAN:-no}" = yes ] && { echo yes; exit 0; } ;;
    esac
    case "$*" in
      *"--as=${GRANT_FOR:-$sa}"*) ;;
      *) echo no; exit 1 ;;
    esac
    case "$*" in
      *--all-namespaces*)
        [ "${ACCESS:-least}" = admin ] || [ "${WIDE:-no}" = yes ] || { echo no; exit 1; } ;;
    esac
    q="$(printf '%s' "$*" | sed -e 's/auth can-i //' -e 's/ -n [^ ]*//' -e 's/ --as=[^ ]*//' -e 's/ --all-namespaces//')"
    verb="${q%% *}"
    res="${q#* }"
    case "${ACCESS:-least}" in
      admin) echo yes ;;
      none) echo no; exit 1 ;;
      readall) case "$verb" in get | list | watch) echo yes ;; *) echo no; exit 1 ;; esac ;;
      wildverbs) case "$res" in pods | services) echo yes ;; *) echo no; exit 1 ;; esac ;;
      podsonly)
        case "$verb $res" in
          "get pods" | "list pods" | "watch pods") echo yes ;;
          *) echo no; exit 1 ;;
        esac
        ;;
      least)
        case "$verb $res" in
          "get pods" | "list pods" | "watch pods" | "list services") echo yes ;;
          *) echo no; exit 1 ;;
        esac
        ;;
    esac
    ;;
  *"get clusterrolebinding"*) printf '%s' "${CRB_ROLES-}" ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"serviceAccountName"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf 'pod-reporter:%s' "${RUNS_AS-pod-reporter}"
    ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-1}"
    ;;
  *"logs deploy/pod-reporter"*) printf '%s' "${LOG_LINE-10:00:00 shop: 2 pods}" ;;
  *"get pods"*) echo "pod-reporter-abc   0/1   CrashLoopBackOff   5" ;;
esac
STUB
}

@test "rbac-forbidden-serviceaccount passes when the reporter has least privilege and is reporting" {
  rbac_stub
  check rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "rbac-forbidden-serviceaccount asks as the reporter's own account, about the app's namespace" {
  rbac_stub
  check rbac-forbidden-serviceaccount
  assert_called kubectl "auth can-i list pods -n shop --as=system:serviceaccount:ops:pod-reporter"
}

@test "rbac-forbidden-serviceaccount fails while the fault is in, without naming the cause" {
  rbac_stub
  ACCESS=none check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"pod reporter in ops is still not reporting on shop"* ]] || false
  [[ "$output" != *"serviceaccount"* ]] || false
  [[ "$output" != *"can-i"* ]] || false
}

@test "rbac-forbidden-serviceaccount names the missing grant once the reporter has some of its access" {
  rbac_stub
  ACCESS=podsonly check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"system:serviceaccount:ops:pod-reporter cannot list services in shop"* ]] || false
  [[ "$output" == *"kubectl auth can-i --list -n shop --as=system:serviceaccount:ops:pod-reporter"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: the default account granted instead of the reporter's" {
  rbac_stub
  GRANT_FOR=system:serviceaccount:ops:default check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"still not reporting on shop"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: cluster-admin bound to the default account" {
  rbac_stub
  GRANT_FOR=system:serviceaccount:ops:default ACCESS=admin check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"still not reporting on shop"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: the reporter moved onto the default account" {
  rbac_stub
  for sa in default ""; do
    RUNS_AS="$sa" GRANT_FOR=system:serviceaccount:ops:default check rbac-forbidden-serviceaccount
    [ "$status" -ne 0 ] || { echo "runs as '$sa' passed"; return 1; }
    [[ "$output" == *"runs as the ServiceAccount default, not pod-reporter"* ]] || false
  done
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: the reporter added to the binding with default left in" {
  rbac_stub
  DEFAULT_CAN=yes check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"default ServiceAccount in ops can still list pods in shop"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: the reads granted in every namespace" {
  rbac_stub
  WIDE=yes check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"can list pods in every namespace, not only shop"* ]] || false
  [[ "$output" == *"Least privilege is required"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: cluster-admin bound to the reporter" {
  rbac_stub
  ACCESS=admin CRB_ROLES=cluster-admin check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"bound to the ClusterRole cluster-admin"* ]] || false
  [[ "$output" == *"Least privilege is required"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: admin or edit bound to the reporter" {
  rbac_stub
  for role in admin edit; do
    CRB_ROLES="$role" check rbac-forbidden-serviceaccount
    [ "$status" -ne 0 ] || { echo "$role passed"; return 1; }
    [[ "$output" == *"bound to the ClusterRole $role"* ]] || false
  done
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: a wildcard resource rule, even read-only" {
  rbac_stub
  ACCESS=readall check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"can also get secrets in shop"* ]] || false
  [[ "$output" == *"Least privilege is required"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: wildcard verbs on pods and services" {
  rbac_stub
  ACCESS=wildverbs check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"can also delete pods in shop"* ]] || false
  [[ "$output" == *"Least privilege is required"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails with the access in place while the reporter is not reporting" {
  rbac_stub
  LOG_LINE='Error from server (Forbidden): pods is forbidden' check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"latest log line is not a report"* ]] || false
  LOG_LINE="" check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  ROLLED_OUT=no check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of ops/pod-reporter has not completed"* ]] || false
  [[ "$output" == *"rollout restart"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails the wrong fix: the reporter scaled to zero or deleted" {
  rbac_stub
  REPLICAS=0 check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
  DEPLOY_EXISTS=no check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment ops/pod-reporter not found"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails with a reason when the cluster cannot answer" {
  rbac_stub
  CLUSTER=down check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL:"* ]] || false
  [[ "$output" == *"Is the cluster reachable?"* ]] || false
}

@test "rbac-forbidden-serviceaccount fails with a reason when a permission query gets no answer" {
  stub_script kubectl <<'STUB'
case "$*" in
  *"auth can-i"*) echo "error: the server is unavailable" >&2; exit 1 ;;
esac
STUB
  check rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not answer whether"* ]] || false
}

# ── envoy-upstream-reset ──────────────────────────────────────────────────────

# SVC_EXISTS, ENDPOINTS (addresses), POD_LIST (pods behind the Service, one
# "<pod>=<containers>" per line), CLIENT (the meshed load client's pod) and
# WGET (where its k6 container has it) describe the lab. MESH_CODE is the status
# every request gets; MESH_FLAKY fails every fourth request.
mesh_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get svc cart-canary"*"ports[0].port}"*) printf '80' ;;
  *"get svc cart-canary"*) [ "${SVC_EXISTS:-yes}" = yes ] || exit 1 ;;
  *"get endpoints cart-canary"*) printf '%s' "${ENDPOINTS-10.42.0.7}" ;;
  *"get pods"*"app=cart-canary-client"*) printf '%s' "${CLIENT-cart-canary-client-abc}" ;;
  *"get pods"*"app=cart-canary"*) printf '%s\n' "${POD_LIST-cart-v1-abc=cart istio-proxy}" ;;
  *"exec"*"-c k6"*"command -v wget"*) printf '%s' "${WGET-/usr/bin/wget}" ;;
  *"exec"*" wget "*)
    code="${MESH_CODE-200}"
    if [ -n "${MESH_FLAKY-}" ]; then
      echo x >>"$STUB_DIR/requests"
      [ $(($(wc -l <"$STUB_DIR/requests") % 4)) -ne 0 ] || code=502
    fi
    printf '  HTTP/1.1 %s X\n' "$code"
    [ "$code" = 200 ] || exit 1
    ;;
  *"exec"*) exit 1 ;;
esac
STUB
}

@test "envoy-upstream-reset passes when every request from the meshed client returns 200" {
  mesh_stub
  check envoy-upstream-reset
  [ "$status" -eq 0 ]
  assert_call_count kubectl 10 "exec cart-canary-client-abc -c k6 -- wget -S -q -O /dev/null"
}

@test "envoy-upstream-reset sends its requests through the client's sidecar, never from the sidecar itself" {
  mesh_stub
  check envoy-upstream-reset
  [ "$status" -eq 0 ]
  refute_called kubectl "-c istio-proxy"
}

@test "envoy-upstream-reset fails while the fault is in: the mesh answers 502" {
  mesh_stub
  MESH_CODE=502 check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"10 of 10 requests"* ]] || false
  [[ "$output" == *"did not return 200 (last: HTTP 502)"* ]] || false
  [[ "$output" != *appProtocol* && "$output" != *grpc* ]] || false
}

@test "envoy-upstream-reset fails when only some requests succeed" {
  mesh_stub
  MESH_FLAKY=1 check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"2 of 10 requests"* ]] || false
}

@test "envoy-upstream-reset fails the wrong fix: the pods taken out of the mesh" {
  mesh_stub
  POD_LIST="cart-v1-abc=cart" check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"no istio-proxy sidecar: cart-v1-abc"* ]] || false
  POD_LIST="$(printf 'cart-v1-abc=cart istio-proxy\ncart-v2-def=cart')" check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-v2-def"* ]] || false
}

@test "envoy-upstream-reset fails the wrong fix: the Service deleted or left with no endpoints" {
  mesh_stub
  SVC_EXISTS=no check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"Service shop/cart-canary not found"* ]] || false
  ENDPOINTS="" check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no endpoints"* ]] || false
}

@test "envoy-upstream-reset fails with a reason when no pod is running behind the Service" {
  mesh_stub
  POD_LIST="" check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"no Running pod of shop/cart-canary"* ]] || false
}

@test "envoy-upstream-reset fails with a reason when the load client pod is missing" {
  mesh_stub
  CLIENT="" check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"no Running pod of cart-canary-client in shop"* ]] || false
}

@test "envoy-upstream-reset fails with a reason when the client has no tool to send a request" {
  mesh_stub
  WGET="" check envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no wget in its k6 container"* ]] || false
}

# ── helm-release-stuck ────────────────────────────────────────────────────────

# release_history <"rev status">... - what `helm history -o json` prints.
release_history() {
  local out="" sep="" row
  for row in "$@"; do
    out="$out$sep{\"revision\":${row% *},\"updated\":\"2026-12-15T10:00:00Z\",\"status\":\"${row#* }\",\"chart\":\"cart-0.1.0\",\"app_version\":\"1\",\"description\":\"x\"}"
    sep=,
  done
  printf '[%s]' "$out"
}

# HELM_HISTORY is what helm prints, HELM_FAILS=yes makes it report no such
# release. The fault's record holds revision 2 and the UID of its Secret;
# SECRET_UID is the UID the cluster reports now.
helm_release_stub() {
  stub_script helm <<'STUB'
case "$*" in
  *history*)
    [ "${HELM_FAILS-}" != yes ] || { echo "Error: release: not found" >&2; exit 1; }
    printf '%s' "$HELM_HISTORY"
    ;;
esac
STUB
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap"*"{.data.revision}"*) printf '%s' "${RECORD_revision-2}" ;;
  *"get configmap"*"{.data.uid}"*) printf '%s' "${RECORD_uid-uid-2}" ;;
  *"get secret sh.helm.release"*"metadata.uid"*) printf '%s' "${SECRET_UID-uid-2}" ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*) echo 1 ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-1}" ;;
esac
STUB
}

@test "helm-release-stuck passes when the release is deployed at its recorded revision" {
  helm_release_stub
  HELM_HISTORY="$(release_history '1 superseded' '2 deployed')" check helm-release-stuck
  [ "$status" -eq 0 ]
  [[ "$output" == *"revision 2"* ]] || false
}

@test "helm-release-stuck passes after a rollback, which deploys a new revision past the pending one" {
  helm_release_stub
  HELM_HISTORY="$(release_history '1 superseded' '2 superseded' '3 superseded' '4 deployed')" check helm-release-stuck
  [ "$status" -eq 0 ]
}

@test "helm-release-stuck passes after a rollback that leaves the old pending revision in the history" {
  helm_release_stub
  HELM_HISTORY="$(release_history '1 superseded' '2 superseded' '3 pending-upgrade' '4 deployed')" check helm-release-stuck
  [ "$status" -eq 0 ]
}

@test "helm-release-stuck passes after a later upgrade, and when the record is gone" {
  helm_release_stub
  HELM_HISTORY="$(release_history '2 superseded' '3 superseded' '4 deployed')" check helm-release-stuck
  [ "$status" -eq 0 ]
  RECORD_revision= RECORD_uid= HELM_HISTORY="$(release_history '1 superseded' '2 deployed')" check helm-release-stuck
  [ "$status" -eq 0 ]
}

@test "helm-release-stuck fails while the latest revision is pending, saying so" {
  helm_release_stub
  HELM_HISTORY="$(release_history '1 superseded' '2 deployed' '3 pending-upgrade')" check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"is 3, with status pending-upgrade, not deployed"* ]] || false
}

@test "helm-release-stuck fails when the latest revision failed" {
  helm_release_stub
  HELM_HISTORY="$(release_history '2 superseded' '3 failed')" check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"status failed"* ]] || false
}

@test "helm-release-stuck fails the wrong fix: the release removed and installed again, so the history starts over" {
  helm_release_stub
  HELM_HISTORY="$(release_history '1 deployed')" check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"history was lost or restarted"* ]] || false
}

@test "helm-release-stuck fails the wrong fix: a new history that has grown past the recorded revision" {
  helm_release_stub
  SECRET_UID=uid-new HELM_HISTORY="$(release_history '1 superseded' '2 superseded' '3 deployed')" check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"history was lost or restarted"* ]] || false
}

@test "helm-release-stuck fails the wrong fix: every release Secret deleted and one revision restored by a deploy" {
  helm_release_stub
  SECRET_UID= HELM_HISTORY="$(release_history '1 deployed' '2 deployed')" check helm-release-stuck
  [ "$status" -ne 0 ]
}

@test "helm-release-stuck fails with a reason when the release does not exist" {
  helm_release_stub
  HELM_FAILS=yes check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm cannot read release cart in namespace shop: Error: release: not found"* ]] || false
}

@test "helm-release-stuck fails with a reason when helm reports no revisions" {
  helm_release_stub
  HELM_HISTORY='[]' check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no revisions"* ]] || false
}

@test "helm-release-stuck fails with a reason when helm is not installed" {
  helm_release_stub
  rm "$STUB_BIN/helm"
  if PATH="/usr/bin:/bin" command -v helm >/dev/null; then skip "helm is in a system directory"; fi
  PATH="$STUB_BIN:/usr/bin:/bin" check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm is not installed"* ]] || false
}

@test "helm-release-stuck fails when the release is deployed but the Deployment is not available" {
  helm_release_stub
  HELM_HISTORY="$(release_history '1 superseded' '2 deployed')" ROLLED_OUT=no check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  HELM_HISTORY="$(release_history '2 deployed')" READY=0 check helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"0/1 replicas ready"* ]] || false
}

# ── exec-format-error ─────────────────────────────────────────────────────────

# The Deployment as the check reads it. REPLICAS is what the Deployment asks
# for and REC_REPLICAS what the fault's record says it ran with. OBSERVED,
# TOTAL, UPDATED and AVAILABLE are its status; PODS is "<pod> <waiting reason>"
# per line; PAUSED is "true" for a paused rollout.
exec_format_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap labfault-exec-format-error"*"data.replicas"*) printf '%s' "${REC_REPLICAS-1}" ;;
  *"get deploy"*"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get deploy"*"jsonpath={.metadata.generation}|"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf '7|%s|%s|%s|%s|%s' "${OBSERVED-7}" "${REPLICAS-1}" "${TOTAL-1}" "${UPDATED-1}" "${AVAILABLE-1}"
    ;;
  *"get deploy"*"jsonpath={.spec.paused}"*) printf '%s' "${PAUSED-}" ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    printf '%s' "${REPLICAS-1}"
    ;;
  *"get pods"*"range"*) printf '%s\n' "${PODS-cart-7d9f-abcde }" ;;
  *"get pods"*) printf '%s\n' "  ${PODS-cart-7d9f-abcde}" ;;
esac
exit 0
STUB
}

@test "exec-format-error passes when the rollout is complete and no pod is failing" {
  exec_format_stub
  check exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "exec-format-error passes after a rollback: one pod, the release complete" {
  exec_format_stub
  REPLICAS=2 REC_REPLICAS=2 TOTAL=2 UPDATED=2 AVAILABLE=2 check exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "exec-format-error passes when the workload was scaled above its original size" {
  exec_format_stub
  REPLICAS=3 REC_REPLICAS=1 TOTAL=3 UPDATED=3 AVAILABLE=3 check exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "exec-format-error passes with no record, asking only for one replica" {
  exec_format_stub
  REC_REPLICAS="" check exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "exec-format-error fails while the fault is in: the new pod crash-loops beside the old one" {
  exec_format_stub
  TOTAL=2 UPDATED=1 AVAILABLE=1 PODS=$'cart-old \ncart-new CrashLoopBackOff' check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  [[ "$output" == *"1 updated, 1 available, 2 total, 1 wanted"* ]] || false
}

@test "exec-format-error fails the wrong fix: scaled to zero" {
  exec_format_stub
  REPLICAS=0 TOTAL=0 UPDATED=0 AVAILABLE=0 PODS="" check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "exec-format-error fails the wrong fix: scaled below the original size" {
  exec_format_stub
  REC_REPLICAS=2 REPLICAS=1 check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"below the 2 it ran with"* ]] || false
}

@test "exec-format-error fails the wrong fix: the rollout paused with the crashing pod in place" {
  exec_format_stub
  PAUSED=true TOTAL=2 UPDATED=1 AVAILABLE=1 PODS=$'cart-old \ncart-new CrashLoopBackOff' check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"paused"* ]] || false
}

@test "exec-format-error fails a paused rollout even when the counts look complete" {
  exec_format_stub
  PAUSED=true check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"paused"* ]] || false
}

@test "exec-format-error fails the wrong fix: only the crashing pod deleted, its replacement not up yet" {
  exec_format_stub
  TOTAL=2 UPDATED=0 AVAILABLE=1 PODS=$'cart-old ' check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"has not completed"* ]] || false
}

@test "exec-format-error fails when the controller has not seen the latest spec" {
  exec_format_stub
  OBSERVED=6 check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"has not completed"* ]] || false
}

@test "exec-format-error fails a complete rollout while a pod still waits in a crash state" {
  exec_format_stub
  for reason in CrashLoopBackOff Error StartError; do
    PODS="cart-abc $reason" check exec-format-error
    [ "$status" -ne 0 ] || { echo "$reason passed"; return 1; }
    [[ "$output" == *"still failing to run"* ]] || false
    [[ "$output" == *"cart-abc $reason"* ]] || false
  done
}

@test "exec-format-error fails with a reason when the Deployment is missing" {
  exec_format_stub
  DEPLOY_EXISTS=no check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

@test "exec-format-error fails with a reason when the cluster cannot answer" {
  stub_script kubectl <<'STUB'
exit 1
STUB
  check exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"not found"* ]] || false
}

# ── postgres-too-many-clients ─────────────────────────────────────────────────

# RUNNING_PODS are the running pods, BAD_PODS the ones whose "/" fails;
# ROLE_LIMIT is the app role's rolconnlimit on the primary and RECORDED_LIMIT the
# quota inject set; POOL_NOW the app's DB_POOL_SIZE; DB_ENV the name of the
# app's database variable; RECORDED_REPLICAS what the fault's record says.
pg_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap labfault-postgres-too-many-clients"*"data.original-replicas}"*) printf '%s' "${RECORDED_REPLICAS-1}" ;;
  *"get configmap labfault-postgres-too-many-clients"*"data.role-limit}"*) printf '%s' "${RECORDED_LIMIT-40}" ;;
  *'env[?(@.name=="DATABASE_URL")].name}'*) printf '%s' "${DB_ENV-DATABASE_URL}" ;;
  *'env[?(@.name=="DB_POOL_SIZE")].value}'*) printf '%s' "${POOL_NOW-10}" ;;
  *"get secret lab-postgres-app"*) printf 'appuser' ;;
  *"get cluster lab-postgres"*) printf '%s' "${PG_PRIMARY-lab-postgres-1}" ;;
  *" exec "*)
    [ -z "${PG_FAIL-}" ] || { printf '%s\n' "${PG_FAIL_MSG-}" >&2; exit 1; }
    printf '%s\n' "${ROLE_LIMIT-40}"
    ;;
  *"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get pods"*"status.phase=Running"*) printf '%s\n' "${RUNNING_PODS-$(printf 'cart-a\ncart-b')}" ;;
  *"containers[0].ports[0].containerPort}"*) printf '8080' ;;
  *"get --raw /api/v1/namespaces/shop/pods/"*)
    args="$*"
    pod="${args#*pods/}"
    pod="${pod%%:*}"
    case " ${BAD_PODS-} " in *" $pod "*) exit 1 ;; esac
    printf '%s' "${BODY-{\"service\":\"cart\",\"database\":\"ok\"\}}"
    ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-2}" ;;
  *"get pods"*) echo "cart-a   true   <none>   0" ;;
esac
STUB
}

@test "postgres-too-many-clients passes when every pod answers through the database and the server has room" {
  pg_stub
  check postgres-too-many-clients
  [ "$status" -eq 0 ]
}

@test "postgres-too-many-clients fails while the fault is in: one pod has no connection" {
  pg_stub
  BAD_PODS="cart-b" POOL_NOW=50 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"requests to / fail on: cart-b"* ]] || false
}

@test "postgres-too-many-clients fails the wrong fix: restart alone, the pods come back with the same pool" {
  pg_stub
  # Even if a restart left every pod one connection, the pool asks for more than the quota.
  POOL_NOW=50 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"ask for 100 connections; role appuser may open 40"* ]] || false
}

@test "postgres-too-many-clients fails the wrong fix: scaled to one pod" {
  pg_stub
  REPLICAS=1 READY=1 RUNNING_PODS=cart-a POOL_NOW=50 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"runs 1 replica(s) and needs at least 2"* ]] || false
}

@test "postgres-too-many-clients fails when the app runs fewer replicas than it did before the fault" {
  pg_stub
  RECORDED_REPLICAS=3 REPLICAS=2 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs at least 3"* ]] || false
}

@test "postgres-too-many-clients fails the wrong fix: DATABASE_URL removed" {
  pg_stub
  DB_ENV="" check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer has a DATABASE_URL"* ]] || false
}

@test "postgres-too-many-clients fails the wrong fix: only the newest pods replaced, which come back failing" {
  pg_stub
  BAD_PODS="cart-c cart-d" RUNNING_PODS="$(printf 'cart-a\ncart-c\ncart-d')" REPLICAS=3 READY=3 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-c cart-d"* ]] || false
}

@test "postgres-too-many-clients fails the wrong fix: the role's limit removed, although every pod answers" {
  pg_stub
  ROLE_LIMIT=-1 POOL_NOW=50 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"has been removed"* ]] || false
  [[ "$output" == *"the quota is the DBA's"* ]] || false
}

@test "postgres-too-many-clients fails the wrong fix: the role's limit raised, although every pod answers" {
  pg_stub
  ROLE_LIMIT=200 POOL_NOW=50 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"was raised to 200 from 40"* ]] || false
}

@test "postgres-too-many-clients fails when the pool times the replicas is over the limit although pods answer" {
  pg_stub
  POOL_NOW=21 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"ask for 42 connections; role appuser may open 40"* ]] || false
}

@test "postgres-too-many-clients passes when the pool times the replicas exactly fits the limit" {
  pg_stub
  POOL_NOW=20 check postgres-too-many-clients
  [ "$status" -eq 0 ]
}

@test "postgres-too-many-clients fails when the app has no numeric pool size" {
  pg_stub
  POOL_NOW="" check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"no numeric DB_POOL_SIZE"* ]] || false
}

@test "postgres-too-many-clients fails with a reason when the primary cannot be asked" {
  pg_stub
  PG_FAIL=1 check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the connection limit"* ]] || false
  PG_PRIMARY="" check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the connection limit"* ]] || false
}

@test "postgres-too-many-clients fails an app that answers without using the database" {
  pg_stub
  BODY='{"service":"cart"}' check postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app build cart"* ]] || false
}

@test "postgres-too-many-clients asks every pod several times" {
  pg_stub
  check postgres-too-many-clients
  [ "$status" -eq 0 ]
  [ "$(call_count kubectl 'pods/cart-a:8080/proxy/')" -ge 3 ]
  [ "$(call_count kubectl 'pods/cart-b:8080/proxy/')" -ge 3 ]
}

@test "postgres-too-many-clients fails with a reason when no pod is running, the rollout is stuck, scaled to zero or gone" {
  pg_stub
  RUNNING_PODS="" check postgres-too-many-clients
  [[ "$status" -ne 0 && "$output" == *"no pod of shop/cart is running"* ]] || false
  ROLLED_OUT=no READY=0 check postgres-too-many-clients
  [[ "$status" -ne 0 && "$output" == *"rollout of shop/cart has not completed"* ]] || false
  REPLICAS=0 check postgres-too-many-clients
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
  DEPLOY_EXISTS=no check postgres-too-many-clients
  [[ "$status" -ne 0 && "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── liveness-checks-dependency ────────────────────────────────────────────────

# MAINT_POLICY=no removes the maintenance policy, DB_REACHABLE=yes lets "/" use
# the database, FAILING_PATHS are the pod paths that answer with an error,
# SVC_VERSION=fail breaks /version through the Service, and FINISHED holds
# "<pod>|<deletion time>|<last termination times>" rows; RECORDED_POLICY is the
# policy name in the record. CHECK_NOW_EPOCH fixes the clock at 10:00:00 UTC.
ldep_stub() {
  export CHECK_NOW_EPOCH=1797415200
  stub_script kubectl <<'STUB'
default_probe='{"httpGet":{"path":"/health","port":"http"}}'
case "$*" in
  *"get configmap labfault-liveness-checks-dependency"*"data.policy}"*) printf '%s' "${RECORDED_POLICY-db-maintenance-window}" ;;
  *"-n postgres get networkpolicy db-maintenance-window"*) [ "${MAINT_POLICY:-yes}" = yes ] || exit 1 ;;
  *'env[?(@.name=="DATABASE_URL")].name}'*) printf '%s' "${DB_ENV-DATABASE_URL}" ;;
  *"livenessProbe.httpGet.path}"*) printf '%s' "${PROBE_PATH-/health}" ;;
  *"livenessProbe.httpGet.port}"*) printf 'http' ;;
  *"livenessProbe.httpGet.scheme}"*) printf 'HTTP' ;;
  *"livenessProbe}"*) printf '%s' "${PROBE-$default_probe}" ;;
  *'ports[?(@.name=="http")].containerPort}'*) printf '8080' ;;
  *"containers[0].ports[0].containerPort}"*) printf '8080' ;;
  *"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get pods"*"status.phase=Running"*) printf '%s' "${RUNNING-cart-abc}" ;;
  *"finishedAt"*) printf '%s\n' "${FINISHED-cart-abc||}" ;;
  *"get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/version"*) [ "${SVC_VERSION:-ok}" = ok ] || exit 1 ;;
  *"get --raw /api/v1/namespaces/shop/pods/"*)
    args="$*"
    path="${args#*/proxy}"
    path="${path%% *}"
    if [ "$path" = / ]; then
      [ "${DB_REACHABLE-}" = yes ] || exit 1
      printf '{"service":"cart","database":"ok"}'
    else
      case " ${FAILING_PATHS-} " in *" $path "*) exit 1 ;; esac
    fi
    ;;
  *"get svc cart"*"ports[0].port}"*) printf '8080' ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-2}" ;;
  *"get pods"*) echo "cart-abc   false   <none>   4" ;;
esac
STUB
}

@test "liveness-checks-dependency passes when the probe answers with the database down, nothing restarted and /version answers" {
  ldep_stub
  check liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/cart-abc:8080/proxy/health"
  assert_called kubectl "get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/version"
}

@test "liveness-checks-dependency passes a liveness probe moved to a path that does not use the database" {
  ldep_stub
  PROBE_PATH=/ready FAILING_PATHS="/health" check liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "pods/cart-abc:8080/proxy/ready"
}

@test "liveness-checks-dependency passes a probe that is not an HTTP request when nothing restarts" {
  ldep_stub
  PROBE='{"tcpSocket":{"port":"http"}}' PROBE_PATH="" check liveness-checks-dependency
  [ "$status" -eq 0 ]
}

@test "liveness-checks-dependency passes when the record is lost, using the policy's usual name" {
  ldep_stub
  RECORDED_POLICY="" check liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n postgres get networkpolicy db-maintenance-window"
}

@test "liveness-checks-dependency fails while the fault is in: the probe's path needs the database" {
  ldep_stub
  FAILING_PATHS="/health" check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"(GET /health on port 8080) fails on cart-abc while the database is down"* ]] || false
}

@test "liveness-checks-dependency fails the wrong fix: the policy removed" {
  ldep_stub
  MAINT_POLICY=no DB_REACHABLE=yes check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"the database is down for maintenance; the app must survive it"* ]] || false
}

@test "liveness-checks-dependency fails the wrong fix: the policy changed so that the database answers again" {
  ldep_stub
  DB_REACHABLE=yes check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"the maintenance window is not in effect"* ]] || false
}

@test "liveness-checks-dependency fails the wrong fix: the liveness probe deleted" {
  ldep_stub
  PROBE="" PROBE_PATH="" check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no liveness probe"* ]] || false
}

@test "liveness-checks-dependency fails the wrong fix: the deployment restarted and the probe unchanged" {
  ldep_stub
  FAILING_PATHS="/health" FINISHED="cart-new||" check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"fails on cart-abc"* ]] || false
}

@test "liveness-checks-dependency fails the wrong fix: the probe slowed down but still on the path that needs the database" {
  ldep_stub
  FAILING_PATHS="/health" PROBE='{"httpGet":{"path":"/health"},"periodSeconds":600,"failureThreshold":30}' \
    check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"fails on cart-abc"* ]] || false
}

@test "liveness-checks-dependency fails the wrong fix: DATABASE_URL removed" {
  ldep_stub
  DB_ENV="" check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer has a DATABASE_URL"* ]] || false
}

@test "liveness-checks-dependency fails when a container was killed in the last two minutes" {
  ldep_stub
  FINISHED="cart-abc||2026-12-16T09:58:30Z" check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"killed in the last 120s: cart-abc (90s ago)"* ]] || false
}

@test "liveness-checks-dependency passes when the last kill was more than two minutes ago" {
  ldep_stub
  FINISHED="cart-abc||2026-12-16T09:57:59Z" check liveness-checks-dependency
  [ "$status" -eq 0 ]
}

@test "liveness-checks-dependency ignores a pod that is being deleted, and reads every container's last kill" {
  ldep_stub
  FINISHED="$(printf 'cart-old|2026-12-16T09:59:50Z|2026-12-16T09:59:40Z\ncart-abc||2026-12-16T08:00:00Z 2026-12-16T09:59:00Z')" \
    check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-abc (60s ago)"* ]] || false
  [[ "$output" != *"cart-old"* ]] || false
}

@test "liveness-checks-dependency reads a kill that crosses a month and year boundary" {
  ldep_stub
  CHECK_NOW_EPOCH=1767225610 FINISHED="cart-abc||2025-12-31T23:59:50Z" check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-abc (20s ago)"* ]] || false
}

@test "liveness-checks-dependency fails when /version does not answer through the Service" {
  ldep_stub
  SVC_VERSION=fail check liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"GET /version through the Service shop/cart does not answer"* ]] || false
}

@test "liveness-checks-dependency fails with a reason when no pod is running, the rollout is stuck, scaled to zero or gone" {
  ldep_stub
  RUNNING="" check liveness-checks-dependency
  [[ "$status" -ne 0 && "$output" == *"no pod of shop/cart is running"* ]] || false
  ROLLED_OUT=no READY=0 check liveness-checks-dependency
  [[ "$status" -ne 0 && "$output" == *"rollout of shop/cart has not completed"* ]] || false
  REPLICAS=0 check liveness-checks-dependency
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
  DEPLOY_EXISTS=no check liveness-checks-dependency
  [[ "$status" -ne 0 && "$output" == *"deployment shop/cart not found"* ]] || false
}

@test "liveness-checks-dependency fails when the cluster cannot answer" {
  stub_command kubectl
  stub_exit kubectl 1
  check liveness-checks-dependency
  [ "$status" -ne 0 ]
}

# ── stale-upstream-ip ────────────────────────────────────────────────────────

# UP_URL, RESOLVE and the Service the URL names (SVC_IP is its clusterIP,
# SVC_SELECTOR its selector, BACKENDS the pods that selector finds) describe the
# app's settings; BAD_EVERY makes every Nth request through the Service fail,
# BODY is what the app answers.
upstream_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-2}" ;;
  *'env[?(@.name=="UPSTREAM_URL")].value}'*) printf '%s' "${UP_URL-http://inventory.shop.svc.cluster.local:8080/}" ;;
  *'env[?(@.name=="UPSTREAM_RESOLVE")].value}'*) printf '%s' "${RESOLVE-once}" ;;
  *"get svc cart"*"ports[0].port}"*) printf '%s' "${APP_PORT-8080}" ;;
  *"get svc"*"clusterIP}"*)
    [ -z "${SVC_GONE-}" ] || exit 1
    printf '%s' "${SVC_IP-None}"
    ;;
  *"get svc"*"go-template"*) printf '%s' "${SVC_SELECTOR-app=inventory,}" ;;
  *"get pods -l"*"-o name"*) printf '%s' "${BACKENDS-pod/inventory-abc}" ;;
  *"get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/"*)
    echo "$*" >>"$STUB_DIR/requests"
    n="$(wc -l <"$STUB_DIR/requests" | tr -d ' ')"
    if [ -n "${BAD_EVERY-}" ] && [ $((n % BAD_EVERY)) -eq 0 ]; then exit 1; fi
    printf '%s' "${BODY-{\"service\":\"cart\",\"upstreamStatus\":200\}}"
    ;;
  *"get pods"*) echo "cart-a   true   <none>   0" ;;
esac
STUB
}

@test "stale-upstream-ip gives each request a time limit, so ten hung requests still fit in the check's minute" {
  upstream_stub
  RESOLVE=per-request check stale-upstream-ip
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STUB_DIR/requests" | tr -d ' ')" -eq 10 ]
  if grep -v -- '--request-timeout=4s' "$STUB_DIR/requests"; then return 1; fi
}

@test "stale-upstream-ip passes when the app looks the upstream up on every request" {
  upstream_stub
  RESOLVE=per-request check stale-upstream-ip
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  RESOLVE="" check stale-upstream-ip
  [ "$status" -eq 0 ]
}

@test "stale-upstream-ip passes when the app calls a Service with a stable IP, whatever it resolves" {
  upstream_stub
  SVC_IP=10.43.7.7 UP_URL=http://inventory-stable:8080/ check stale-upstream-ip
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "stale-upstream-ip fails while the fault is in, naming the failing requests and not the cause" {
  upstream_stub
  BAD_EVERY=1 check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"10 of 10 requests"*"failed"* ]] || false
  [[ "$output" != *"once"* ]] || false
}

@test "stale-upstream-ip fails the wrong fix: the app restarted and the settings left as they were" {
  upstream_stub
  # A restart gives the new pods the current IP, so every request is answered.
  check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"requests work now"*"looks up inventory.shop.svc.cluster.local once"* ]] || false
}

@test "stale-upstream-ip fails the wrong fix: UPSTREAM_URL removed" {
  upstream_stub
  UP_URL="" RESOLVE=per-request check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer calls its upstream"* ]] || false
}

@test "stale-upstream-ip fails the wrong fix: UPSTREAM_URL set to the upstream pod's IP" {
  upstream_stub
  UP_URL=http://10.42.0.7:8080/ RESOLVE=per-request check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"calls the address 10.42.0.7"* ]] || false
}

@test "stale-upstream-ip fails the wrong fix: UPSTREAM_URL set to another namespace's Service" {
  upstream_stub
  UP_URL=http://echo-server.echo-server.svc.cluster.local:8080/ RESOLVE=per-request check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"namespace echo-server"* ]] || false
}

@test "stale-upstream-ip fails the wrong fix: a stable Service that routes somewhere other than the upstream" {
  upstream_stub
  SVC_IP=10.43.7.7 BACKENDS="pod/other-abc" UP_URL=http://other:8080/ check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not route to the pods of inventory"* ]] || false
  SVC_IP=10.43.7.7 BACKENDS="" check stale-upstream-ip
  [ "$status" -ne 0 ]
  SVC_IP=10.43.7.7 SVC_SELECTOR="" check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not route to the pods of inventory"* ]] || false
}

@test "stale-upstream-ip fails when requests through the Service still fail" {
  upstream_stub
  BAD_EVERY=4 RESOLVE=per-request check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"2 of 10 requests"* ]] || false
}

@test "stale-upstream-ip fails an app that answers without calling its upstream" {
  upstream_stub
  BODY='{"service":"cart"}' RESOLVE=per-request check stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app build cart"* ]] || false
}

@test "stale-upstream-ip sends ten requests through the Service and changes nothing" {
  upstream_stub
  RESOLVE=per-request check stale-upstream-ip
  [ "$status" -eq 0 ]
  [ "$(call_count kubectl 'services/cart:8080/proxy/')" -eq 10 ]
  check stale-upstream-ip
  # Nothing but reads and rollout status: no patch, set, delete, apply or restart.
  if calls_for kubectl | grep -v -e ' get ' -e '^get ' -e 'rollout status' | grep .; then
    echo "the check changed or ran something other than a read"
    return 1
  fi
}

@test "stale-upstream-ip fails with a reason when the cluster cannot answer" {
  upstream_stub
  SVC_GONE=1 RESOLVE=per-request check stale-upstream-ip
  [[ "$status" -ne 0 && "$output" == *"no Service inventory"* ]] || false
  APP_PORT="" RESOLVE=per-request check stale-upstream-ip
  [[ "$status" -ne 0 && "$output" == *"could not read the port"* ]] || false
  stub_script kubectl <<'STUB'
exit 1
STUB
  check stale-upstream-ip
  [ "$status" -ne 0 ]
  [ -n "$output" ]
}

@test "stale-upstream-ip fails with a reason when the app is stuck, scaled to zero or gone" {
  upstream_stub
  ROLLED_OUT=no READY=0 RESOLVE=per-request check stale-upstream-ip
  [[ "$status" -ne 0 && "$output" == *"rollout of shop/cart has not completed"* ]] || false
  REPLICAS=0 RESOLVE=per-request check stale-upstream-ip
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
  DEPLOY_EXISTS=no RESOLVE=per-request check stale-upstream-ip
  [[ "$status" -ne 0 && "$output" == *"deployment shop/cart not found"* ]] || false
}

# ── configmap-mount-shadows-dir ───────────────────────────────────────────────

# The Deployment and pods as a lab leaves them. COUNTS is the rollout's
# generation|observed|desired|total|updated|available; SETTINGS_VOLUMES and
# SETTINGS_MOUNTS are the Deployment's volumes ("name|configmap") and the first
# container's mounts ("name|mountPath|subPath"); STUCK is a pod that cannot
# start; CM_GONE removes the ConfigMap, HIDDEN is a file the mount covers and
# POD_FILE what the pods read from the settings file.
mount_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap labfault-configmap-mount-shadows-dir"*)
    [ "${NO_RECORD-}" != yes ] || exit 0
    args="$*"
    key="${args##*jsonpath=\{.data.}"
    key="${key%%\}*}"
    case "$key" in
      settings-configmap) printf 'cart-settings' ;;
      config-key) printf 'config.yaml' ;;
      known-file) printf 'app' ;;
      mount-dir) printf '/app' ;;
      replicas) printf '%s' "${RECORDED_REPLICAS-2}" ;;
    esac
    ;;
  *"get cm cart-settings"*"jsonpath"*) printf 'log_level: info' ;;
  *"get cm cart-settings"*) [ -z "${CM_GONE-}" ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get deploy"*"jsonpath={.metadata.generation}"*) printf '%s' "${COUNTS-7|7|2|2|2|2}" ;;
  *"get deploy"*"configMap.items[0].path"*) printf '%s' "${ITEM-}" ;;
  *"get deploy"*"volumeMounts[*]"*) printf '%s\n' "${SETTINGS_MOUNTS-settings|/app/config.yaml|config.yaml}" ;;
  *"get deploy"*"volumes[*]"*) printf '%s\n' "${SETTINGS_VOLUMES-$(printf 'tmp|\nsettings|cart-settings')}" ;;
  *"get deploy"*"containers[0].name}"*) printf 'app' ;;
  *"get deploy"*"containerPort}"*) printf '8080' ;;
  *"get pods"*"waiting.reason"*) printf '%s\n' "${STUCK-}" ;;
  *"get pods"*"status.phase=Running"*) printf '%s\n' "${RUNNING_PODS-$(printf 'cart-a\ncart-b')}" ;;
  *"get --raw"*) [ "${POD_GET:-ok}" = ok ] || exit 1 ;;
  *" exec "*"test -e /app/"*) [ -z "${HIDDEN-}" ] || exit 1 ;;
  *" exec "*" cat "*) printf '%s\n' "${POD_FILE-log_level: info}" ;;
esac
STUB
}

@test "configmap-mount-shadows-dir passes when the settings are mounted as one file and /app is intact" {
  mount_stub
  check configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  [[ "$output" == *"/app/config.yaml"* ]] || false
  [ "$(call_count kubectl 'exec cart-a -c app -- test -e /app/app')" -eq 1 ]
  [ "$(call_count kubectl 'exec cart-b -c app -- cat /app/config.yaml')" -eq 1 ]
}

@test "configmap-mount-shadows-dir passes when the ConfigMap is mounted at a directory of its own" {
  mount_stub
  SETTINGS_MOUNTS="settings|/etc/cart|" check configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  [ "$(call_count kubectl 'cat /etc/cart/config.yaml')" -eq 2 ]
}

@test "configmap-mount-shadows-dir reads the file where an items entry puts it" {
  mount_stub
  SETTINGS_MOUNTS="settings|/etc/cart|" ITEM=app.yaml check configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  [ "$(call_count kubectl 'cat /etc/cart/app.yaml')" -eq 2 ]
}

@test "configmap-mount-shadows-dir fails while the fault is in: the new pod cannot start" {
  mount_stub
  COUNTS="7|7|2|2|1|1" STUCK="cart-new RunContainerError" SETTINGS_MOUNTS="settings|/app|" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
}

@test "configmap-mount-shadows-dir fails when a pod is still failing although the counts look complete" {
  mount_stub
  STUCK="cart-new CrashLoopBackOff" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-new CrashLoopBackOff"* ]] || false
}

@test "configmap-mount-shadows-dir fails the wrong fix: the mount removed" {
  mount_stub
  SETTINGS_VOLUMES="tmp|" SETTINGS_MOUNTS="" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer mounts the ConfigMap cart-settings"* ]] || false
}

@test "configmap-mount-shadows-dir fails the wrong fix: the ConfigMap deleted" {
  mount_stub
  CM_GONE=1 check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-settings is gone"* ]] || false
}

@test "configmap-mount-shadows-dir fails when the volume is not mounted into the container" {
  mount_stub
  SETTINGS_MOUNTS="tmp|/tmp|" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not mounted into the container"* ]] || false
}

@test "configmap-mount-shadows-dir fails the wrong fix: another command runs while the mount still hides /app" {
  mount_stub
  HIDDEN=1 SETTINGS_MOUNTS="settings|/app|" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"/app/app is missing inside cart-a"* ]] || false
}

@test "configmap-mount-shadows-dir fails the wrong fix: scaled to zero" {
  mount_stub
  REPLICAS=0 check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "configmap-mount-shadows-dir fails when the app runs fewer replicas than it did before" {
  mount_stub
  RECORDED_REPLICAS=3 check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"below the 3 it ran with"* ]] || false
}

@test "configmap-mount-shadows-dir fails when the settings file inside a pod is missing or different" {
  mount_stub
  POD_FILE="" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"/app/config.yaml is missing or different inside cart-a"* ]] || false
  POD_FILE="log_level: debug" check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
}

@test "configmap-mount-shadows-dir fails when a pod does not answer /health" {
  mount_stub
  POD_GET=fail check configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-a does not answer /health"* ]] || false
}

@test "configmap-mount-shadows-dir passes with no record when the rollout is healthy" {
  mount_stub
  NO_RECORD=yes check configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  [[ "$output" == *"has rolled out"* ]] || false
}

@test "configmap-mount-shadows-dir fails with a reason when no pod is running, the workload is gone or kubectl cannot answer" {
  mount_stub
  RUNNING_PODS="" check configmap-mount-shadows-dir
  [[ "$status" -ne 0 && "$output" == *"no pod of shop/cart is running"* ]] || false
  DEPLOY_EXISTS=no check configmap-mount-shadows-dir
  [[ "$status" -ne 0 && "$output" == *"deployment shop/cart not found"* ]] || false
  stub_script kubectl <<'STUB'
exit 1
STUB
  check configmap-mount-shadows-dir
  [[ "$status" -ne 0 && "$output" == *"not found"* ]] || false
}

# ── dns-search-list-overridden ────────────────────────────────────────────────

# RECORDED is the service the fault's record names, UPSTREAM the app's
# UPSTREAM_URL, BODY what "/" answers through the Service, GET=fail makes every
# request fail and GET_FAILS_AT=<n> only the n-th, and CLUSTER=down a cluster
# that does not answer.
dns_search_stub() {
  stub_script kubectl <<'STUB'
case "$*" in
  *"get configmap labfault-dns-search-list-overridden"*"data.upstream-host}"*) printf '%s' "${RECORDED-echo-server.echo-server}" ;;
  *'env[?(@.name=="UPSTREAM_URL")].value}'*) printf '%s' "${UPSTREAM-http://echo-server.echo-server:8080/}" ;;
  *"get svc cart"*"ports[0].port}"*)
    [ "${CLUSTER:-up}" = up ] || exit 1
    printf '%s' "${SVC_PORT-8080}"
    ;;
  *"get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/"*)
    [ "${CLUSTER:-up}" = up ] || exit 1
    [ "${GET:-ok}" = ok ] || exit 1
    echo x >>"$STUB_DIR/raw.calls"
    [ "$(wc -l <"$STUB_DIR/raw.calls" | tr -d ' ')" != "${GET_FAILS_AT:-0}" ] || exit 1
    printf '%s' "${BODY-{\"service\":\"cart\",\"upstreamStatus\":200\}}"
    ;;
  *"rollout status"*) [ "${ROLLED_OUT:-yes}" = yes ] || exit 1 ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"jsonpath={.status.readyReplicas}"*) echo "${READY-2}" ;;
  *"get pods"*) echo "cart-abc   true   <none>   0" ;;
esac
STUB
}

@test "dns-search-list-overridden passes when requests through the Service reach the upstream by its short name" {
  dns_search_stub
  check dns-search-list-overridden
  [ "$status" -eq 0 ]
  [[ "$output" == *"answered 5 requests through its Service"* ]] || false
}

@test "dns-search-list-overridden fails while the fault is in: requests through the Service fail" {
  dns_search_stub
  GET=fail check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"through Service shop/cart still fails"* ]] || false
}

@test "dns-search-list-overridden fails the wrong fix: a restart alone leaves the same requests failing" {
  dns_search_stub
  ROLLED_OUT=yes READY=2 GET=fail check dns-search-list-overridden
  [ "$status" -ne 0 ]
}

@test "dns-search-list-overridden fails when only some requests through the Service succeed" {
  dns_search_stub
  GET_FAILS_AT=4 check dns-search-list-overridden
  [ "$status" -ne 0 ]
}

@test "dns-search-list-overridden passes the upstream addressed by its full name, with or without the trailing dot" {
  dns_search_stub
  for url in http://echo-server.echo-server.svc.cluster.local:8080/ http://echo-server.echo-server.svc.cluster.local.:8080/ http://echo-server.echo-server.svc/; do
    UPSTREAM="$url" check dns-search-list-overridden
    [ "$status" -eq 0 ] || { echo "$url: $output"; return 1; }
  done
}

@test "dns-search-list-overridden fails the wrong fix: the upstream call removed" {
  dns_search_stub
  UPSTREAM="" check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *'UPSTREAM_URL is ""'* ]] || false
}

@test "dns-search-list-overridden fails the wrong fix: the upstream call removed in an app that still answers 200" {
  dns_search_stub
  UPSTREAM="" BODY='{"service":"cart"}' check dns-search-list-overridden
  [ "$status" -ne 0 ]
}

@test "dns-search-list-overridden fails the wrong fix: the upstream addressed by IP" {
  dns_search_stub
  UPSTREAM=http://10.43.207.135:8080/ check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"no longer calls its upstream echo-server.echo-server by name"* ]] || false
}

@test "dns-search-list-overridden fails an app pointed at some other host" {
  dns_search_stub
  UPSTREAM=http://echo-server.other:8080/ check dns-search-list-overridden
  [ "$status" -ne 0 ]
  UPSTREAM=http://echo-server.echo-servers.svc/ check dns-search-list-overridden
  [ "$status" -ne 0 ]
}

@test "dns-search-list-overridden fails an app that answers without calling its upstream" {
  dns_search_stub
  BODY='{"service":"cart"}' check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"answers without calling its upstream"* ]] || false
}

@test "dns-search-list-overridden passes a healthy lab with no record" {
  dns_search_stub
  RECORDED="" UPSTREAM="" BODY='{"service":"cart"}' check dns-search-list-overridden
  [ "$status" -eq 0 ]
}

@test "dns-search-list-overridden fails with a reason when the cluster does not answer" {
  dns_search_stub
  CLUSTER=down check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the port of Service shop/cart"* ]] || false
}

@test "dns-search-list-overridden fails with a reason when the Service has no port" {
  dns_search_stub
  SVC_PORT="" check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the port of Service shop/cart"* ]] || false
}

@test "dns-search-list-overridden fails while the rollout has not completed, or scaled to zero, or gone" {
  dns_search_stub
  ROLLED_OUT=no READY=0 check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  REPLICAS=0 check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"scaled to 0 replicas"* ]] || false
  DEPLOY_EXISTS=no check dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
}

@test "network-blackhole without an ingress passes through the service proxy" {
  policy_stub
  INGRESS_CLASS="" HTTP_CODE=000 check network-blackhole
  [ "$status" -eq 0 ]
  [[ "$output" == *"answers 200 through the API server's service proxy"* ]] || false
  grep -q "get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/health" "$STUB_DIR/raw.calls"
}

@test "network-blackhole without an ingress fails while the deny-all policy is in" {
  policy_stub
  INGRESS_CLASS="" POLICIES='default-deny-ingress|["Ingress"]|' check network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"admits no ingress traffic at all"* ]] || false
  [ ! -e "$STUB_DIR/raw.calls" ]
}

@test "network-blackhole without an ingress fails when the policy is gone but the proxy gets no answer" {
  policy_stub
  INGRESS_CLASS="" PROXY=down check network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"service proxy for shop/cart (/health) returned 000"* ]] || false
  [[ "$output" == *"connection refused"* ]] || false
}

@test "network-blackhole with an ingress still asks the ingress, not the proxy" {
  policy_stub
  HTTP_CODE=502 PROXY=ok check network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"http://cart.lab.test:8081/health returned 502"* ]] || false
  [ ! -e "$STUB_DIR/raw.calls" ]
}

# ── pvc-pending ───────────────────────────────────────────────────────────────

# record_arm answers the reads of a fault's record from RECORD, "key=value"
# lines. NO_RECORD=yes is a lab with none, RECORD_FAIL=yes a cluster that cannot
# say.
record_arm() {
  cat <<'STUB'
case "$*" in
  *"get configmap labfault-"*"--ignore-not-found"*)
    [ "${RECORD_FAIL-}" != yes ] || exit 1
    [ "${NO_RECORD-}" = yes ] || echo configmap/labfault
    exit 0
    ;;
  *"get configmap labfault-"*)
    [ "${NO_RECORD-}" != yes ] || exit 0
    args="$*"
    key="${args##*jsonpath=\{.data.}"
    key="${key%%\}*}"
    printf '%s\n' "$RECORD" | sed -n "s|^$key=||p" | tr -d '\n'
    exit 0
    ;;
  *"get hpa"*) printf '%s\n' "${AUTOSCALERS-}"; exit 0 ;;
esac
STUB
}

# The release as a lab leaves it: WAITING is a pod with no node, MOUNTS the
# container's "name|path" lines, CLAIM the claim behind the volume and PHASE
# the claim's phase; ROLLOUT=stuck is a rollout that does not finish.
pvc_stub() {
  export RECORD="mount-dir=/var/lib/uploads
replicas=2"
  { record_arm; cat <<'STUB'; } | stub_script kubectl
case "$*" in
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"readyReplicas"*) echo "${REPLICAS:-2}" ;;
  *"get deploy"*"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get deploy"*"volumeMounts[*]"*) printf '%s\n' "${MOUNTS-uploads|/var/lib/uploads}" ;;
  *"get deploy"*'volumes[?(@.name=="'*"claimName"*) printf '%s' "${CLAIM-cart-uploads}" ;;
  *"get pods"*"spec.nodeName="*) [ "${PODS_FAIL-}" != yes ] || exit 1; printf '%s' "${WAITING-}" ;;
  *"get pvc"*"status.phase"*) printf '%s' "${PHASE-Bound}" ;;
  *"rollout status"*) [ "${ROLLOUT-}" != stuck ] || exit 1 ;;
esac
STUB
}

@test "pvc-pending passes when the release runs on a bound claim" {
  pvc_stub
  check pvc-pending
  [ "$status" -eq 0 ]
  [[ "$output" == *"claim cart-uploads bound"* ]] || false
}

@test "pvc-pending passes with a claim of another name and a path with a slash at the end" {
  pvc_stub
  CLAIM=cart-data MOUNTS="$(printf 'tmp|/tmp\ndata|/var/lib/uploads/')" check pvc-pending
  [ "$status" -eq 0 ]
}

@test "pvc-pending fails while the fault is in, without naming the cause" {
  pvc_stub
  WAITING=pod/cart-new ROLLOUT=stuck PHASE=Pending check pvc-pending
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-new has no node"* ]] || false
  [[ "$output" != *[Cc]laim* && "$output" != *torage* ]] || false
}

@test "pvc-pending fails each wrong fix: no volume, an emptyDir, an unbound claim" {
  pvc_stub
  MOUNTS="tmp|/tmp" check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"nothing is mounted at /var/lib/uploads"* ]] || false
  CLAIM="" check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"not a PersistentVolumeClaim"* ]] || false
  PHASE=Pending check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"is Pending, not Bound"* ]] || false
  PHASE="" check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"is missing, not Bound"* ]] || false
}

@test "pvc-pending fails when the app is scaled down or the rollout is stuck" {
  pvc_stub
  REPLICAS=0 check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
  REPLICAS=1 check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"below the 2 it ran with"* ]] || false
  ROLLOUT=stuck check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"has not completed"* ]] || false
}

@test "pvc-pending passes a healthy lab with no record" {
  pvc_stub
  NO_RECORD=yes MOUNTS="" CLAIM="" check pvc-pending
  [ "$status" -eq 0 ]
}

@test "pvc-pending fails with a reason when the workload is gone or the cluster cannot answer" {
  pvc_stub
  DEPLOY_EXISTS=no check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"not found"* ]] || false
  RECORD_FAIL=yes check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
  PODS_FAIL=yes check pvc-pending
  [[ "$status" -ne 0 && "$output" == *"could not list the pods"* ]] || false
}

# ── volume-permission-denied ──────────────────────────────────────────────────

# The release as a lab leaves it: ARCHIVER is the archiver's "<name>|<privileged>",
# ARCHIVE_MOUNTS its "name|path" lines, CLAIM the claim behind the volume and
# SEEN what a command in the container prints: its user, whether the restored
# file is there and whether a write worked. ROLLOUT=stuck is a rollout that does
# not finish.
archive_stub() {
  export RECORD="writer=archiver
mount-dir=/var/lib/archive
keep-file=archive-0001.log
replicas=2"
  { record_arm; cat <<'STUB'; } | stub_script kubectl
case "$*" in
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"readyReplicas"*) echo "${REPLICAS:-2}" ;;
  *"get deploy"*"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get deploy"*'containers[?(@.name=="archiver")]}'*"privileged"*)
    [ "${READ_FAIL-}" != yes ] || exit 1
    printf '%s' "${ARCHIVER-archiver|}"
    ;;
  *"get deploy"*'containers[?(@.name=="archiver")].volumeMounts[*]'*) printf '%s\n' "${ARCHIVE_MOUNTS-archive|/var/lib/archive}" ;;
  *"get deploy"*'volumes[?(@.name=="'*"claimName"*) printf '%s' "${CLAIM-cart-archive}" ;;
  *"get pods"*"status.phase=Running"*) printf '%s\n' "${POD-cart-abc}" ;;
  *"get pods"*) echo "cart-abc   false   <none>   0" ;;
  *"exec cart-abc -c archiver -- sh -c"*"sh /var/lib/archive archive-0001.log") printf '%s\n' ${SEEN-uid=10001 kept written} ;;
  *"rollout status"*) [ "${ROLLOUT-}" != stuck ] || exit 1 ;;
esac
STUB
}

@test "volume-permission-denied passes when the archiver writes to its claim as its own user" {
  archive_stub
  check volume-permission-denied
  [ "$status" -eq 0 ]
  [[ "$output" == *"archiver writes to the claim cart-archive"* ]] || false
}

@test "volume-permission-denied passes with a volume of another name and a path with a slash at the end" {
  archive_stub
  ARCHIVE_MOUNTS="$(printf 'tmp|/tmp\ndata|/var/lib/archive/')" SEEN="uid=2000 kept written" check volume-permission-denied
  [ "$status" -eq 0 ]
}

@test "volume-permission-denied fails while the fault is in, without naming the cause" {
  archive_stub
  ROLLOUT=stuck SEEN="uid=10001 kept" check volume-permission-denied
  [ "$status" -ne 0 ]
  [[ "$output" == *"rollout of shop/cart has not completed"* ]] || false
  [[ "$output" != *[Pp]ermission* && "$output" != *root* && "$output" != *[Gg]roup* ]] || false
}

@test "volume-permission-denied fails when the pods are Ready and the archiver still cannot write" {
  archive_stub
  SEEN="uid=10001 kept" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"cannot write to /var/lib/archive"* ]] || false
}

@test "volume-permission-denied fails each wrong fix" {
  archive_stub
  SEEN="uid=0 kept written" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"now runs as root"* ]] || false
  ARCHIVER="archiver|true" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"is privileged"* ]] || false
  CLAIM="" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"not a PersistentVolumeClaim"* ]] || false
  SEEN="uid=10001 written" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"archive-0001.log is gone"* ]] || false
  ARCHIVE_MOUNTS="tmp|/tmp" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"nothing is mounted at /var/lib/archive"* ]] || false
  ARCHIVER="" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"without the container archiver"* ]] || false
}

@test "volume-permission-denied fails when the app is scaled down" {
  archive_stub
  REPLICAS=0 check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
  REPLICAS=1 check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"below the 2 it ran with"* ]] || false
}

@test "volume-permission-denied passes a healthy lab with no record, and fails an unhealthy one" {
  archive_stub
  NO_RECORD=yes ARCHIVER="" check volume-permission-denied
  [ "$status" -eq 0 ]
  NO_RECORD=yes ROLLOUT=stuck check volume-permission-denied
  [ "$status" -ne 0 ]
}

@test "volume-permission-denied fails with a reason when the workload is gone or the cluster cannot answer" {
  archive_stub
  DEPLOY_EXISTS=no check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"not found"* ]] || false
  RECORD_FAIL=yes check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
  RECORD="replicas=2" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
  READ_FAIL=yes check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"could not read deployment shop/cart"* ]] || false
  POD=" " check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"no pod of shop/cart is running"* ]] || false
  SEEN="" check volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"could not run a command"* ]] || false
}

# ── config-change-not-live ────────────────────────────────────────────────────

# REF is the ConfigMap key the Deployment reads the address from, TYPED a value
# written into the Deployment, ENV_FROM the ConfigMaps it reads whole; CM_URL is
# what the ConfigMap holds, POD_A and POD_B what each pod was started with, and
# ANSWER what a request to the app gets (fail, or a body).
move_stub() {
  export RECORD="old-url=http://pricing.shop.svc.cluster.local:8080/
settings=cart-settings
replicas=2"
  { record_arm; cat <<'STUB'; } | stub_script kubectl
new=http://pricing-v2.shop.svc.cluster.local:8080/
case "$*" in
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"readyReplicas"*) echo 2 ;;
  *"get deploy"*"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get deploy"*"configMapKeyRef.name"*) printf '%s' "${REF-cart-settings}" ;;
  *"get deploy"*"configMapKeyRef.key"*) printf 'UPSTREAM_URL' ;;
  *"get deploy"*'"UPSTREAM_URL")].value}'*) printf '%s' "${TYPED-}" ;;
  *"get deploy"*"envFrom[*]"*) printf '%s' "${ENV_FROM-}" ;;
  *"get svc"*"ports[0].port"*) printf '%s' "${SVC_PORT-8080}" ;;
  *"get --raw"*)
    [ "${ANSWER-}" != fail ] || exit 1
    printf '%s' "${ANSWER-{\"upstreamStatus\":200\}}"
    ;;
  *"get cm cart-"*) printf '%s' "${CM_URL-$new}" ;;
  *"get pods"*"status.phase=Running"*) printf '%s\n' "${PODS-$(printf 'cart-a \ncart-b ')}" ;;
  *"exec cart-a "*) printf '%s\n' "${POD_A-$new}" ;;
  *"exec cart-b "*) printf '%s\n' "${POD_B-$new}" ;;
esac
STUB
}
MOVED_FROM=http://pricing.shop.svc.cluster.local:8080/

@test "config-change-not-live passes when every pod runs the address in the settings" {
  move_stub
  check config-change-not-live
  [ "$status" -eq 0 ]
  [ "$(call_count kubectl 'printenv UPSTREAM_URL')" -eq 2 ]
}

@test "config-change-not-live passes with a new ConfigMap read whole" {
  move_stub
  REF="" ENV_FROM="cart-flags cart-settings-v2" check config-change-not-live
  [ "$status" -eq 0 ]
  [[ "$output" == *"cart-settings-v2"* ]] || false
}

@test "config-change-not-live fails while the fault is in, without naming the cause" {
  move_stub
  ANSWER=fail POD_A="$MOVED_FROM" POD_B="$MOVED_FROM" check config-change-not-live
  [ "$status" -ne 0 ]
  [[ "$output" == *"10 of 10 requests"* ]] || false
  [[ "$output" != *ettings* && "$output" != *restart* && "$output" != *ConfigMap* ]] || false
}

@test "config-change-not-live fails when only some of the pods were replaced" {
  move_stub
  POD_B="$MOVED_FROM" check config-change-not-live
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-b runs with UPSTREAM_URL=$MOVED_FROM"* ]] || false
}

@test "config-change-not-live fails each wrong fix: address typed in, put back, or the call dropped" {
  move_stub
  REF="" TYPED=http://pricing-v2:8080/ check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"typed into shop/cart"* ]] || false
  CM_URL="$MOVED_FROM" POD_A="$MOVED_FROM" POD_B="$MOVED_FROM" check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"is retiring"* ]] || false
  REF="" check config-change-not-live
  [ "$status" -eq 0 ] && return 1
  [[ "$output" == *"no longer asks for prices"* ]] || false
  ANSWER='{"status":"ok"}' check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"without calling its upstream"* ]] || false
  CM_URL="" check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"has no UPSTREAM_URL"* ]] || false
  REPLICAS=1 check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"below the 2 it ran with"* ]] || false
  REPLICAS=0 check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
}

@test "config-change-not-live fails the old Service under any of its names" {
  move_stub
  for host in pricing:8080 pricing.shop:8080 pricing.shop.svc pricing.shop.svc.cluster.local; do
    url="http://$host/"
    CM_URL="$url" POD_A="$url" POD_B="$url" check config-change-not-live
    [[ "$status" -ne 0 && "$output" == *"is retiring"* ]] || { echo "$host: $output"; return 1; }
  done
  # the new Service by its short name, and one of the old name in another namespace
  for host in pricing-v2:8080 pricing.billing:8080; do
    url="http://$host/"
    CM_URL="$url" POD_A="$url" POD_B="$url" check config-change-not-live
    [ "$status" -eq 0 ] || { echo "$host: $output"; return 1; }
  done
}

@test "config-change-not-live fails when the old address cannot be read" {
  move_stub
  RECORD="settings=cart-settings" check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
}

@test "a fix passes when the app's autoscaler lowered the replicas, and a scale-down below its minimum fails" {
  for fault in pvc-pending:pvc_stub volume-permission-denied:archive_stub config-change-not-live:move_stub node-taint-not-tolerated:taint_stub; do
    "${fault#*:}"
    export RECORD="${RECORD%replicas=2}replicas=5"
    AUTOSCALERS="$(printf 'other=1\ncart=2')" check "${fault%:*}"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    REPLICAS=1 AUTOSCALERS="cart=2" check "${fault%:*}"
    [[ "$status" -ne 0 && "$output" == *"below the 2"* ]] || { echo "$fault: $output"; return 1; }
    AUTOSCALERS="other=1" check "${fault%:*}"
    [[ "$status" -ne 0 && "$output" == *"below the 5"* ]] || { echo "$fault: $output"; return 1; }
  done
}

@test "config-change-not-live passes a healthy lab with no record" {
  move_stub
  NO_RECORD=yes REF="" check config-change-not-live
  [ "$status" -eq 0 ]
}

@test "config-change-not-live fails with a reason when the lab cannot answer" {
  move_stub
  DEPLOY_EXISTS=no check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"not found"* ]] || false
  RECORD_FAIL=yes check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
  SVC_PORT="" check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"could not read the port"* ]] || false
  PODS=" " check config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"no pod of shop/cart"* ]] || false
}

# ── namespace-stuck-terminating ───────────────────────────────────────────────

# SPACES are the "name=phase" lines of the namespaces, MOCKS the
# "namespace/name=deleted at" lines of the MockServices (MOCKS=gone: their
# definition was deleted), LEFT what remains of the deleted preview's mock.
preview_stub() {
  export RECORD="deleted-namespace=preview-142
live-namespace=preview-150
mocks-namespace=preview-mocks
crd=mockservices.previews.example.com
deleted-mock=pr-142-inventory
live-mock=pr-150-inventory"
  { record_arm; cat <<'STUB'; } | stub_script kubectl
case "$*" in
  "get namespaces "*) printf '%s\n' "${SPACES-$(printf 'shop=Active\npreview-150=Active\npreview-mocks=Active')}" ;;
  *"get mockservices"*)
    [ "${MOCKS-}" != gone ] || exit 1
    printf '%s\n' "${MOCKS-preview-150/inventory=}"
    ;;
  *"get deploy/pr-142-inventory"*) [ "${LEFT-}" != unknown ] || exit 1; printf '%s' "${LEFT-}" ;;
  *"get deploy pr-150-inventory"*) printf '%s' "${LIVE_READY-1}" ;;
  *"get svc pr-150-inventory"*) printf '%s' "${LIVE_SVC-service/pr-150-inventory}" ;;
esac
STUB
}
STUCK_SPACES="$(printf 'shop=Active\npreview-142=Terminating\npreview-150=Active\npreview-mocks=Active')"

@test "namespace-stuck-terminating passes when the preview is gone with its mock" {
  preview_stub
  check namespace-stuck-terminating
  [ "$status" -eq 0 ]
}

@test "namespace-stuck-terminating passes when the preview was made again" {
  preview_stub
  SPACES="$(printf 'preview-142=Active\npreview-150=Active')" MOCKS="$(printf 'preview-142/inventory=\npreview-150/inventory=')" \
    check namespace-stuck-terminating
  [ "$status" -eq 0 ]
}

@test "namespace-stuck-terminating fails while the fault is in, without naming the cause" {
  preview_stub
  SPACES="$STUCK_SPACES" MOCKS="$(printf 'preview-142/inventory=2026-12-23T10:00:00Z\npreview-150/inventory=')" \
    LEFT=deployment.apps/pr-142-inventory check namespace-stuck-terminating
  [ "$status" -ne 0 ]
  [[ "$output" == *"preview-142 is still Terminating"* ]] || false
  [[ "$output" != *inalizer* && "$output" != *MockService* ]] || false
}

@test "namespace-stuck-terminating fails the namespace forced away: its MockService is left behind" {
  preview_stub
  MOCKS="$(printf 'preview-142/inventory=2026-12-23T10:00:00Z\npreview-150/inventory=')" check namespace-stuck-terminating
  [ "$status" -ne 0 ]
  [[ "$output" == *"preview-142/inventory is still in the API server"* ]] || false
  [[ "$output" == *"make the namespace again"* ]] || false
}

@test "namespace-stuck-terminating fails a finalizer removed without its cleanup" {
  preview_stub
  LEFT="$(printf 'deployment.apps/pr-142-inventory\nservice/pr-142-inventory')" check namespace-stuck-terminating
  [ "$status" -ne 0 ]
  [[ "$output" == *"still runs in preview-mocks: deployment.apps/pr-142-inventory service/pr-142-inventory"* ]] || false
}

@test "namespace-stuck-terminating fails a cleanup that broke the preview in use" {
  preview_stub
  MOCKS=gone check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"definition"*"was deleted"* ]] || false
  MOCKS="" check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"preview-150 is in use"* ]] || false
  SPACES="preview-mocks=Active" check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"preview-150 is in use"* ]] || false
  LIVE_READY="" check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"pr-150-inventory"*"is not running"* ]] || false
  LIVE_SVC="" check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"pr-150-inventory"*"is not running"* ]] || false
}

@test "namespace-stuck-terminating passes a lab with no record" {
  preview_stub
  NO_RECORD=yes MOCKS=gone check namespace-stuck-terminating
  [ "$status" -eq 0 ]
}

@test "namespace-stuck-terminating fails with a reason when the cluster cannot answer" {
  preview_stub
  SPACES="" check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"could not list the namespaces"* ]] || false
  RECORD_FAIL=yes check namespace-stuck-terminating
  [ "$status" -ne 0 ]
  LEFT=unknown check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"could not look for the mock"* ]] || false
  RECORD="deleted-namespace=preview-142" check namespace-stuck-terminating
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
}

# ── node-taint-not-tolerated ──────────────────────────────────────────────────

# WAITING is a pod with no node, TAINTS the reserved node's taints, PLACED the
# running pods' "name|node|deleted at" lines, PIN the nodeSelector's value,
# AFFINITY the label keys of a required node affinity, NODE_NAME the template's
# nodeName and TOLERATIONS its "key|operator" lines.
taint_stub() {
  export RECORD="node=node-2
key=dedicated
value=cart
effect=NoSchedule
replicas=2"
  { record_arm; cat <<'STUB'; } | stub_script kubectl
case "$*" in
  *"get deploy"*"jsonpath={.spec.replicas}"*)
    [ "${DEPLOY_EXISTS:-yes}" = yes ] || exit 1
    echo "${REPLICAS:-2}"
    ;;
  *"get deploy"*"readyReplicas"*) echo "${REPLICAS:-2}" ;;
  *"get deploy"*"go-template"*) printf 'app.kubernetes.io/name=cart,' ;;
  *"get deploy"*"spec.nodeName}"*) printf '%s' "${NODE_NAME-}" ;;
  *"get deploy"*"nodeSelector.dedicated}"*) printf '%s' "${PIN-cart}" ;;
  *"get deploy"*"matchExpressions"*) printf '%s' "${AFFINITY-}" ;;
  *"get deploy"*"tolerations[*]"*) printf '%s\n' "${TOLERATIONS-dedicated|Equal}" ;;
  *"get node node-2"*) printf '%s\n' "${TAINTS-dedicated=cart:NoSchedule}" ;;
  *"get pods"*"spec.nodeName="*) [ "${PODS_FAIL-}" != yes ] || exit 1; printf '%s' "${WAITING-}" ;;
  *"get pods"*"status.phase=Running"*) printf '%s\n' "${PLACED-$(printf 'cart-a|node-2|\ncart-b|node-2|\ncart-old|node-1|2026-12-23T10:00:00Z')}" ;;
  *"rollout status"*) [ "${ROLLOUT-}" != stuck ] || exit 1 ;;
esac
STUB
}

@test "node-taint-not-tolerated passes when the scheduler put every pod on the reserved node" {
  taint_stub
  check node-taint-not-tolerated
  [ "$status" -eq 0 ]
  [[ "$output" == *"runs on node-2, which is still reserved"* ]] || false
}

@test "node-taint-not-tolerated passes with node affinity and a toleration for the key alone" {
  taint_stub
  PIN="" AFFINITY=dedicated TOLERATIONS="dedicated|Exists" check node-taint-not-tolerated
  [ "$status" -eq 0 ]
}

@test "node-taint-not-tolerated fails while the fault is in, without naming the cause" {
  taint_stub
  WAITING=pod/cart-new ROLLOUT=stuck TOLERATIONS="dedicated|Equal" check node-taint-not-tolerated
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-new has no node"* ]] || false
  [[ "$output" != *taint* && "$output" != *olerat* ]] || false
}

@test "node-taint-not-tolerated counts only an affinity that selects the reserved node" {
  taint_stub
  PIN="" AFFINITY="kubernetes.io/arch topology.kubernetes.io/zone" check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"nothing in its pod template sends it there"* ]] || false
  PIN="" AFFINITY="kubernetes.io/arch kubernetes.io/hostname" check node-taint-not-tolerated
  [ "$status" -eq 0 ]
}

@test "node-taint-not-tolerated fails when the node is no longer reserved" {
  taint_stub
  # no taint; the same key for another effect; another value
  for taints in "" "dedicated=cart:PreferNoSchedule" "dedicated=batch:NoSchedule"; do
    TAINTS="$taints" check node-taint-not-tolerated
    [[ "$status" -ne 0 && "$output" == *"no longer reserved for cart"* ]] || { echo "$taints: $output"; return 1; }
  done
}

@test "node-taint-not-tolerated fails each wrong fix on the Deployment" {
  taint_stub
  PIN="" PLACED="cart-a|node-1|" check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"cart-a on node-1 is not on node-2"* ]] || false
  PIN="" check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"nothing in its pod template sends it there"* ]] || false
  NODE_NAME=node-2 check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"nodeName"* ]] || false
  TOLERATIONS="$(printf 'dedicated|Equal\n|Exists')" check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"tolerates every taint"* ]] || false
  REPLICAS=0 check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"scaled to 0 replicas"* ]] || false
  REPLICAS=1 check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"below the 2 it ran with"* ]] || false
}

@test "node-taint-not-tolerated passes a healthy lab with no record" {
  taint_stub
  NO_RECORD=yes TAINTS="" PIN="" PLACED="cart-a|node-1|" check node-taint-not-tolerated
  [ "$status" -eq 0 ]
}

@test "node-taint-not-tolerated fails with a reason when the lab cannot answer" {
  taint_stub
  DEPLOY_EXISTS=no check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"not found"* ]] || false
  RECORD_FAIL=yes check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"could not read the state"* ]] || false
  PODS_FAIL=yes check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"could not list the pods"* ]] || false
  PLACED="" check node-taint-not-tolerated
  [[ "$status" -ne 0 && "$output" == *"no pod of shop/cart is running"* ]] || false
}
