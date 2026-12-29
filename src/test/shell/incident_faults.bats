#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# What each fault's inject.sh and resolve.sh do to a lab: the change inject
# makes, that a second inject makes none, that resolve puts back what inject
# recorded, that a failing kubectl fails the script, and that nothing inject
# prints or writes on the learner's objects gives the answer away.

load 'helpers/stub'

setup() {
  stub_setup
  ROOT="$(project_root)"
  export TARGET_NAMESPACE=shop TARGET_WORKLOAD=cart
  export WORKLOAD_NAMESPACE=shop WORKLOAD_NAME=cart
  export MONITORING_NAMESPACE=monitoring FAULT_WAIT_SECONDS=0 FAULT_SAMPLE_SECONDS=0
  export DOMAIN_SUFFIX=lab.test INGRESS_URL_SUFFIX=lab.test
  export LAB_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export PKI_DIR="$BATS_FILE_TMPDIR/pki"
  mkdir -p "$PKI_DIR"
  # helm-release-stuck reads and rolls back a release; no test reaches a real helm.
  stub_command helm
  RELEASE_JSON='{"name":"cart","info":{"first_deployed":"2026-12-01T10:00:00Z","last_deployed":"2026-12-01T10:00:00Z","deleted":"","description":"Install complete","status":"deployed"},"chart":{"metadata":{"name":"cart","version":"0.1.0","description":"A chart"}},"manifest":"kind: Deployment\n","version":2,"namespace":"shop"}'
  HELM_PAYLOAD="$(printf '%s' "$RELEASE_JSON" | gzip -c | base64 | tr -d '\n' | base64 | tr -d '\n')"
  export RELEASE_JSON HELM_PAYLOAD
  stub_command sleep docker k3d kind
  # A developer's own lab settings would change which cluster a fault loads into.
  unset CLUSTER_NAME PROFILE
  # A wrong-architecture binary exits as soon as it starts; emulated_arch
  # prepends an exception for an architecture this Docker runs through an emulator.
  stub_when docker "inspect -f {{.State.Running}}" 0 false
  stub_when docker "logs release-check-" 0 "exec ./app: exec format error"
  # exec-format-error builds the app from source it finds here.
  export APP_SOURCE_DIR="$BATS_FILE_TMPDIR/src-cart"
  mkdir -p "$APP_SOURCE_DIR"
  printf 'FROM scratch\nARG GOARCH=\n' >"$APP_SOURCE_DIR/Dockerfile"
  lab_stub
}

teardown() {
  # Removing the marker ends any load a test started from this machine. A loop
  # in the middle of a request still writes to the stub log, so wait for it to
  # exit before the stub dir goes, or rm races it and fails.
  local pids="" pid f i
  for f in "$LAB_STATE_DIR"/incident-load/*.pid; do
    [ -f "$f" ] && pids="$pids $(cat "$f")"
  done
  rm -rf "$LAB_STATE_DIR"
  for pid in $pids; do
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
      /bin/sleep 0.1
      i=$((i + 1))
    done
  done
  stub_teardown
}

# lab_stub is a kubectl that answers as one small lab. Exported variables set
# its state; a variable left unset is the healthy lab before any fault.
#   FAIL_ON=<args>   the call whose arguments contain this fails
#   RECORD_<key>     a value in the fault's record (dashes as underscores)
lab_stub() {
  stub_script kubectl <<'STUB'
if [ -n "${FAIL_ON:-}" ]; then
  case "$*" in *"$FAIL_ON"*) echo "error: stubbed failure" >&2; exit 1 ;; esac
fi
healthy_selector='{"app.kubernetes.io/name":"cart","tier":"web"}'
healthy_probe='{"httpGet":{"path":"/health","port":"http"}}'
healthy_readiness_probe='{"httpGet":{"path":"/ready","port":"http"}}'
healthy_security='{"fsGroup":65534,"runAsUser":65534}'
healthy_strategy='{"type":"RollingUpdate"}'
healthy_refs="$(printf 'PORT||\nAPI_TOKEN|cart-secret|api-token')"
mesh_ports='[{"name":"http","port":80,"protocol":"TCP","targetPort":8080}]'
case "$*" in
  *"apply -n monitoring -f -"*) cat >>"$STUB_DIR/applied-monitoring.yaml" ;;
  *"apply"*"-f -"*) cat >>"$STUB_DIR/applied.yaml" ;;
  *"create configmap"*) echo "kind: ConfigMap" ;;

  # hpa-not-scaling: CPU_SETTINGS are the containers' "<name>|<request>|<limit>"
  # lines, METRICS_API whether the metrics API is available, HPA_MESSAGE what
  # the autoscaler's ScalingActive condition says and HPAS_LEFT the "<target>
  # <name>" lines of the autoscalers resolve finds; DEPLOY_GONE says the
  # Deployment was deleted
  *"get deploy cart --ignore-not-found -o name"*) [ -n "${DEPLOY_GONE-}" ] || echo deployment.apps/cart ;;
  *"get deploy"*'containers[*]}{.name}{"|"}{.resources.requests.cpu}'*) printf '%s\n' "${CPU_SETTINGS-app|50m|200m}" ;;
  *"get apiservice v1beta1.metrics.k8s.io"*) printf '%s' "${METRICS_API-True}" ;;
  *"get hpa cart "*"go-template"*) printf '%s' "${HPA_MESSAGE-}" ;;
  *"get hpa"*'{.spec.scaleTargetRef.name}{" "}'*) printf '%s\n' "${HPAS_LEFT-cart cart}" ;;

  # volume-permission-denied: DEFAULT_CLASS says a StorageClass is the default;
  # POD_VOLUMES, POD_CONTAINERS and POD_INITS are the names in the pod,
  # POD_SECURITY and STRATEGY_NOW the Deployment's own, POD_PARTS the lines
  # resolve reads the pod's shape from, ARCHIVE_STATE the release's "<fsGroup>|
  # <user>|<claim>|<init containers>" and ARCHIVER_LOG what its container logs
  *"get storageclass"*"is-default-class"*) printf '%s\n' "${DEFAULT_CLASS-true}" ;;
  *"get deploy"*'securityContext.fsGroup}{"|"}'*) printf '%s' "${ARCHIVE_STATE-}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.volumes[*].name}"*) printf '%s' "${POD_VOLUMES-tmp}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.containers[*].name}"*) printf '%s' "${POD_CONTAINERS-cart}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.initContainers[*].name}"*) printf '%s' "${POD_INITS-}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.securityContext}"*) printf '%s' "${POD_SECURITY-$healthy_security}" ;;
  *"get deploy"*"jsonpath={.spec.strategy}"*) printf '%s' "${STRATEGY_NOW-$healthy_strategy}" ;;
  *"get deploy"*"go-template={{with .spec.template.spec}}"*) printf '%s\n' "${POD_PARTS-}" ;;
  *"logs deploy/cart -c archiver"*) printf '%s\n' "${ARCHIVER_LOG-}" ;;

  # pvc-pending: CLASSES_NOW are the cluster's StorageClasses, CLAIM_CLASS the
  # class of the release's claim ("none" for no such claim), CLAIMS_NOW the
  # claims in the namespace; RELEASE_VOLUMES ("name|claim" lines) and
  # RELEASE_MOUNTS ("name|path" lines) are the Deployment's own
  *"get storageclass -o name"*) printf '%s\n' "${CLASSES_NOW-storageclass.storage.k8s.io/local-path}" ;;
  *"get pvc cart-uploads"*"storageClassName"*) [ "${CLAIM_CLASS-none}" = none ] || printf '%s' "$CLAIM_CLASS" ;;
  *"get pvc cart-uploads -o name"*) [ "${CLAIM_CLASS-none}" = none ] || echo persistentvolumeclaim/cart-uploads ;;
  *"get pvc -o"*) [ "${CLAIMS_NOW-}" != unknown ] || exit 1; printf '%s' "${CLAIMS_NOW-}" ;;
  *"get deploy"*"persistentVolumeClaim.claimName"*) printf '%s\n' "${RELEASE_VOLUMES-}" ;;
  *"get deploy"*'volumeMounts[*]}{.name}{"|"}'*) printf '%s\n' "${RELEASE_MOUNTS-}" ;;

  # config-change-not-live: MOVE_TAKEN is what already has one of its names,
  # POD_URL what a running pod was started with, URL_FROM the object the
  # Deployment reads UPSTREAM_URL from, CONFIGS_NOW the ConfigMaps in the
  # namespace, CONFIG_READS the ones the Deployment reads, ENV_FROM those it
  # reads whole, PRICING_SVCS the Services that select the upstream
  *"get deploy/pricing"*) printf '%s' "${MOVE_TAKEN-}" ;;
  *"printenv UPSTREAM_URL"*) printf '%s' "${POD_URL-}" ;;
  *'env[?(@.name=="UPSTREAM_URL")].valueFrom}'*) printf '%s' "${URL_FROM-}" ;;
  *"get cm -o"*) [ "${CONFIGS_NOW-}" != unknown ] || exit 1; printf '%s' "${CONFIGS_NOW-}" ;;
  *"get deploy"*"configMapKeyRef.name"*) printf '%s' "${CONFIG_READS-cart-settings}" ;;
  *"get deploy"*"envFrom[*]"*) printf '%s\n' "${ENV_FROM-}" ;;
  *"get svc -o"*'selector.app=="pricing"'*) printf '%s' "${PRICING_SVCS-pricing-v2}" ;;

  # namespace-stuck-terminating: PREVIEW_TAKEN is what already has one of its
  # names, PREVIEW_PHASE the deleted preview's phase and MOCKS_LEFT the
  # "<namespace> <name>" lines of the MockServices there are
  *"get namespace/preview-142"*) printf '%s' "${PREVIEW_TAKEN-}" ;;
  *"get namespace preview-142"*"status.phase"*) printf '%s' "${PREVIEW_PHASE-}" ;;
  *"get mockservices.previews.example.com -A"*) printf '%s\n' "${MOCKS_LEFT-}" ;;

  # node-taint-not-tolerated: NODE_LINES are "<name>|<Ready>|<unschedulable>|
  # <control plane>|<taint keys>" lines, NODE_LABEL the reserved label's value
  # before the fault, NOW_<field> the placement the Deployment has
  *"get nodes"*"unschedulable"*) printf '%s\n' "${NODE_LINES-$(printf 'node-1|True||true|\nnode-2|True|||')}" ;;
  *"get node node-2 "*"labels.dedicated"*) printf '%s' "${NODE_LABEL-}" ;;
  *"get deploy"*'tolerations[?(@.key=="dedicated")].effect}'*) printf '%s' "${TOLERATED_EFFECT-}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.nodeSelector}"*) printf '%s' "${NOW_nodeSelector-}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.tolerations}"*) printf '%s' "${NOW_tolerations-}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.affinity}"*) printf '%s' "${NOW_affinity-}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.nodeName}"*) printf '%s' "${NOW_nodeName-}" ;;
  *"get configmap"*)
    args="$*"
    key="${args##*jsonpath=\{.data.}"
    key="${key%%\}*}"
    var="RECORD_$(printf '%s' "$key" | tr '-' '_')"
    printf '%s' "${!var:-}"
    ;;

  # stale-upstream-ip: UPSTREAM_EXISTS says the inventory Deployment and Service
  # are already there; UPSTREAM_PODS is its "<pod> <ip>" line before the redeploy
  # (a restart swaps it for a new pod), ALL_POD_IPS every pod IP in the cluster,
  # UPSTREAM_SVCS the Services that select it, VERSION_BODY what the app's
  # /version says and RESOLVE_NOW the app's UPSTREAM_RESOLVE. These sit above
  # the generic "get pods" and "get --raw" arms, which would answer them first.
  *"get deploy inventory"* | *"get svc inventory"*) [ -z "${UPSTREAM_EXISTS-}" ] || echo "deployment.apps/inventory" ;;
  *"rollout restart deploy/inventory"*) : >"$STUB_DIR/upstream-restarted" ;;
  *"get pods -l app=inventory"*)
    if [ -e "$STUB_DIR/upstream-restarted" ]; then
      printf 'inventory-new 10.42.0.7\n'
    else
      printf '%s\n' "${UPSTREAM_PODS-inventory-old 10.42.0.5}"
    fi
    ;;
  *"get pods -A"*) printf '%s' "${ALL_POD_IPS-10.42.0.9 10.42.0.6}" ;;
  *"get svc -o"*"selector.app"*) printf '%s' "${UPSTREAM_SVCS-inventory}" ;;
  *"get --raw"*"/proxy/version"*) printf '%s' "${VERSION_BODY-{\"features\":[\"database\",\"health-database\",\"resolve-once\",\"stream\"]\}}" ;;
  *'env[?(@.name=="UPSTREAM_RESOLVE")].value}'*) printf '%s' "${RESOLVE_NOW-}" ;;

  # envoy-upstream-reset: the mesh scenario's canary Service. MESH_SVC_GONE
  # removes it, MESH_PROTO is the appProtocol its port declares, MESH_PORTS its
  # ports as the API prints them
  *"get svc cart-canary"*)
    [ -z "${MESH_SVC_GONE-}" ] || exit 1
    case "$*" in
      *"appProtocol}"*) printf '%s' "${MESH_PROTO-}" ;;
      *"jsonpath={.spec.ports}"*) printf '%s' "${MESH_PORTS-$mesh_ports}" ;;
      *"ports[0].port}"*) printf '80' ;;
    esac
    ;;
  *"get pods"*"app=cart-canary-client"*) printf 'cart-canary-client-abc' ;;
  # exec-format-error: POD_NODE is the node the workload's pod runs on; the
  # architecture its kubelet reports is NODE1_ARCH, or NODE2_ARCH for node-2;
  # FIRST_NODE_ARCH is the first node in the cluster. PAUSED is "true" for a
  # paused rollout.
  *"get pods"*"items[0].spec.nodeName"*) printf '%s' "${POD_NODE-node-1}" ;;
  *"get node node-2 "*"nodeInfo.architecture"*) printf '%s' "${NODE2_ARCH-amd64}" ;;
  *"get node "*"nodeInfo.architecture"*) printf '%s' "${NODE1_ARCH-arm64}" ;;
  *"get nodes"*"nodeInfo.architecture"*) printf '%s' "${FIRST_NODE_ARCH-${NODE1_ARCH-arm64}}" ;;
  *"get deploy"*"jsonpath={.spec.paused}"*) printf '%s' "${PAUSED-}" ;;
  # postgres-too-many-clients: PG_PRIMARY is the cluster's current primary,
  # PG_ROLE_LIMIT the app role's rolconnlimit and PG_ROLE_USED the connections
  # the role holds (PG_FAIL makes psql fail); DB_URL_NOW, DB_URL_SECRET and
  # POOL_NOW are the app's own settings; DB_SECRET_EXISTS says the app's cart-db
  # Secret is already there
  *"get cluster lab-postgres"*"currentPrimary"*) printf '%s' "${PG_PRIMARY-lab-postgres-1}" ;;
  # liveness-checks-dependency: POD_IPS are the workload's pod addresses
  *"get pods -l"*"status.podIP"*) printf '%s' "${POD_IPS-10.42.0.5 10.42.1.6 }" ;;
  *" exec "*"pg_terminate_backend"*) [ -z "${PG_FAIL-}" ] || exit 1; printf '1\n' ;;
  *" exec "*"pg_roles"*) [ -z "${PG_FAIL-}" ] || exit 1; printf '%s\n' "${PG_ROLE_LIMIT--1}" ;;
  *" exec "*"pg_stat_activity"*) [ -z "${PG_FAIL-}" ] || exit 1; printf '%s\n' "${PG_ROLE_USED-40}" ;;
  *" exec "*"ALTER ROLE"*) [ -z "${PG_ALTER_FAIL-}" ] || exit 1; printf 'ALTER ROLE\n' ;;
  *"get secret lab-postgres-app"*"username"*) printf '%s' "${PG_ROLE-appuser}" ;;
  *"get secret lab-postgres-app"*) printf 'x' ;;
  *"get secret cart-db"*) [ -n "${DB_SECRET_EXISTS-}" ] || exit 1 ;;
  *'env[?(@.name=="DATABASE_URL")].valueFrom.secretKeyRef.name}'*) printf '%s' "${DB_URL_SECRET-}" ;;
  *'env[?(@.name=="DATABASE_URL")].value}'*) printf '%s' "${DB_URL_NOW-}" ;;
  *'env[?(@.name=="DB_POOL_SIZE")].value}'*) printf '%s' "${POOL_NOW-}" ;;

  # stale bookkeeping: DEPLOY_ANNOTATIONS and RS_ANNOTATIONS are the
  # annotation keys, one per line, on the Deployment and on each ReplicaSet
  *"get deploy"*'range $k, $v := .metadata.annotations'*) printf '%s' "${DEPLOY_ANNOTATIONS-}" ;;
  *"get rs -o name"*) printf 'replicaset.apps/cart-old\nreplicaset.apps/other-old\n' ;;
  *"get replicaset.apps/cart-old"*"ownerReferences"*) printf 'cart' ;;
  *"get replicaset.apps/other-old"*"ownerReferences"*) printf 'other' ;;
  *"get replicaset.apps/"*'range $k, $v := .metadata.annotations'*) printf '%s' "${RS_ANNOTATIONS-}" ;;

  # tls-cert-renewal-failed: the workload's ingress, the working lab CA issuer
  # and its key pair (made once per file in PKI_DIR), and what already exists.
  # CERT_READY and BROKEN_ISSUER_READY are the Ready status of the Certificate
  # and of the issuer that cannot sign; CERT_ISSUER is the issuer the
  # Certificate names.
  *"get ingress"*"rules[0].host"*) printf '%s' "${INGRESS_HOST-cart.lab.test}" ;;
  *"get ingress"*"jsonpath={.spec.tls}"*) printf '%s' "${INGRESS_TLS-}" ;;
  *"get ingress"*'router\.entrypoints'*) printf '%s' "${INGRESS_ENTRYPOINTS-}" ;;
  *"get clusterissuer lab-ca-issuer"*) printf '%s' "${LAB_CA_SECRET-lab-ca-secret}" ;;
  *"get secret lab-ca-secret"*'tls\.crt'* | *"get secret lab-ca-secret"*'tls\.key'*)
    [ -f "$PKI_DIR/ca.crt" ] || openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=lab-ca \
      -keyout "$PKI_DIR/ca.key" -out "$PKI_DIR/ca.crt" >/dev/null 2>&1
    case "$*" in
      *'tls\.crt'*) base64 <"$PKI_DIR/ca.crt" | tr -d '\n' ;;
      *) base64 <"$PKI_DIR/ca.key" | tr -d '\n' ;;
    esac
    ;;
  *"get clusterissuer internal-ca-issuer -o name"*) [ -z "${EXISTING_ISSUER-}" ] || echo clusterissuer/internal-ca-issuer ;;
  *"get -n cert-manager secret internal-ca-secret -o name"*) [ -z "${EXISTING_CA_SECRET-}" ] || echo secret/internal-ca-secret ;;
  *"get -n shop certificate cart-tls -o name"*) [ -z "${EXISTING_CERT-}" ] || echo certificate.cert-manager.io/cart-tls ;;
  *"get -n shop secret cart-tls-secret -o name"*) [ -z "${EXISTING_SECRET-}" ] || echo secret/cart-tls-secret ;;
  *"get clusterissuer internal-ca-issuer"*"Ready"*) printf '%s' "${BROKEN_ISSUER_READY-False}" ;;
  *"get certificate cart-tls"*"issuerRef.name"*) printf '%s' "${CERT_ISSUER-internal-ca-issuer}" ;;
  *"get certificate cart-tls"*"Ready"*) printf '%s' "${CERT_READY-False}" ;;

  # helm-release-stuck: HELM_DEPLOYED and HELM_HIGHEST are the revisions on the
  # release's Secrets, HELM_PENDING the names of the pending ones, and
  # HELM_PAYLOAD the release as Helm stores it
  *"get secret -l owner=helm,name=cart,status in"*) printf '%s' "${HELM_PENDING-}" ;;
  *"get secret -l owner=helm,name=cart,status=deployed"*) printf '%s\n' "${HELM_DEPLOYED-2}" ;;
  *"get secret -l owner=helm,name=cart -o"*) printf '%s\n' "${HELM_HIGHEST-2}" ;;
  *"get secret sh.helm.release.v1.cart."*"metadata.uid"*) printf 'uid-2' ;;
  *"get secret sh.helm.release.v1.cart."*"jsonpath={.data.release}"*) printf '%s' "$HELM_PAYLOAD" ;;

  # service-selector-broken
  *"get svc"*"jsonpath={.spec.selector}"*) printf '%s' "${SELECTOR-$healthy_selector}" ;;
  *"get svc"*'selector.app\.kubernetes\.io/name}'*) printf '%s' "${SVC_LABEL-cart}" ;;
  *"get deploy"*'labels.app\.kubernetes\.io/name}'*) printf '%s' "${POD_LABEL-cart}" ;;
  *"get deploy"*"jsonpath={.spec.selector.matchLabels}"*) printf '%s' "${MATCH_LABELS-}" ;;

  # crashloop-bad-config
  *"get deploy"*'env[?(@.name=="PORT")].value}'*) printf '%s' "${PORT_NOW-}" ;;
  *"get deploy"*"ports[0].containerPort}"*) printf '%s' "${CONTAINER_PORT-8080}" ;;
  *"get deploy"*"jsonpath={.metadata.generation}"*) printf '7' ;;
  *"get deploy"*"jsonpath={.status.observedGeneration}"*) printf '7' ;;
  *"get deploy"*'deployment\.kubernetes\.io/revision}'*) printf '5' ;;
  *"get rs"*"ownerReferences"*) printf 'cart-old cart 4\ncart-new cart 5\nother-old other 4\n' ;;

  # bad-deploy-rollout
  *"get deploy"*"containers[0].image}"*) printf '%s' "${IMAGE-registry.lab:5000/shop/cart:v1.4.0}" ;;
  *"get deploy"*"containers[0].name}"*) printf 'app' ;;
  *"get pods"*"containerStatuses[0].ready"*) [ -z "${SERVING-}" ] || printf '%s\n' "$SERVING" ;;

  # oom-kill
  *"top pod"*)
    # TOP_SEQ: successive CPU readings, the last one repeating.
    if [ -n "${TOP_SEQ-}" ]; then
      echo x >>"$STUB_DIR/top.calls"
      i="$(wc -l <"$STUB_DIR/top.calls" | tr -d ' ')"
      cpu="$(printf '%s\n' $TOP_SEQ | sed -n "${i}p")"
      [ -n "$cpu" ] || cpu="$(printf '%s\n' $TOP_SEQ | tail -1)"
      echo "cart-abc $cpu 20Mi"
    else
      echo "cart-abc ${TOP_CPU-5m} ${WORKING_SET-20Mi}"
    fi
    ;;
  # TRAFFIC_PHASE: the phase of the traffic generator's pod
  *"get pods"*"app=traffic-k6"*) printf '%s' "${TRAFFIC_PHASE-Running}" ;;
  # OOM_PODS: pods that show an OOMKill from the second look on, i.e. after
  # inject has noted the ones already in that state
  *"get pods"*"lastState.terminated.reason"*)
    echo x >>"$STUB_DIR/oom.calls"
    if [ -n "${OOM_PODS-}" ] && [ "$(wc -l <"$STUB_DIR/oom.calls")" -gt 1 ]; then printf '%s\n' "$OOM_PODS"; fi
    ;;
  *"get deploy"*"resources.limits.memory}"*) printf '%s' "${MEM_LIMIT-}" ;;
  *"get deploy"*"resources.requests.memory}"*) printf '%s' "${MEM_REQUEST-}" ;;

  # network-blackhole: "<policyTypes>|<ingress rules>" of the policy, if any
  *"get networkpolicy default-deny-ingress -o jsonpath"*)
    [ -n "${BLACKHOLE_POLICY-}" ] || exit 1
    printf '%s' "$BLACKHOLE_POLICY"
    ;;
  *"get networkpolicy default-deny-ingress"*) [ -n "${BLACKHOLE_POLICY-}" ] || exit 1 ;;

  # pending-unschedulable
  *"get deploy"*"resources.requests.cpu}"*) printf '%s' "${CPU_REQUEST-50m}" ;;
  *"get deploy"*"resources.limits.cpu}"*) printf '%s' "${CPU_LIMIT-200m}" ;;
  *"get deploy"*"jsonpath={.spec.replicas}"*) printf '%s' "${REPLICAS-1}" ;;
  *"get deploy"*'go-template={{with index (index .spec.template.spec.containers 0).ports 0}}'*) printf '%s' "${PORT_SPEC-http 8080}" ;;
  *"get deploy"*"go-template"*) printf '%s' "${SELECTOR_KEYS-app.kubernetes.io/name=cart,}" ;;
  *"get hpa"*) [ -z "${HPA_TARGET-}" ] || printf '%s\n' "$HPA_TARGET" ;;
  *"get nodes"*"allocatable.cpu"*) printf '%s' "${NODE_ALLOCATABLE-4 3800m }" ;;
  *"get pods"*"spec.nodeName="*) [ -z "${UNSCHEDULED_PODS-}" ] || printf '%s\n' "$UNSCHEDULED_PODS" ;;

  # liveness-probe-kill
  *"get deploy"*"livenessProbe.httpGet.path}"*) printf '%s' "${LIVENESS_PATH-/health}" ;;
  *"get deploy"*"livenessProbe.httpGet.port}"*) printf 'http' ;;
  *"get deploy"*"livenessProbe.httpGet.scheme}"*) printf 'HTTP' ;;
  *"get deploy"*"livenessProbe}"*) printf '%s' "${LIVENESS_PROBE-$healthy_probe}" ;;
  *"get deploy"*'ports[?(@.name=="http")].containerPort}'*) printf '8080' ;;
  *"get pods"*"status.phase=Running"*) printf '%s' "${RUNNING_PODS-cart-abc}" ;;
  *"get --raw"*"pods/cart-old:"*"/proxy/ready"*) printf '{"status":"ready"}' ;;
  *"get --raw"*"/proxy/ready"*)
    [ "${POD_GET:-ok}" = ok ] || exit 1
    printf '%s' "${READY_BODY-{\"status\":\"ready\",\"upstream\":\"ok\",\"database\":\"configured\"\}}"
    ;;
  # ROOT_GET=fail fails only requests to "/" (postgres-too-many-clients).
  *"get --raw"*"/proxy/") [ "${POD_GET:-ok}" = ok ] && [ "${ROOT_GET:-ok}" = ok ] || exit 1 ;;
  # liveness-checks-dependency: VERSION_BODY is what a pod's /version answers
  *"get --raw"*"/proxy/version"*)
    [ "${POD_GET:-ok}" = ok ] || exit 1
    printf '%s' "${VERSION_BODY-{\"app\":\"cart\",\"features\":[\"database\",\"health-database\",\"resolve-once\",\"stream\"]\}}"
    ;;
  *"get --raw"*) [ "${POD_GET:-ok}" = ok ] || exit 1 ;;
  *"get svc cart"*"ports[0].port}"*) printf '8080' ;;

  # probe-misconfigured
  *"get deploy"*"readinessProbe.httpGet.path}"*) printf '%s' "${READINESS_PATH-/ready}" ;;
  *"get deploy"*"readinessProbe.httpGet.port}"*) printf 'http' ;;
  *"get deploy"*"readinessProbe.httpGet.scheme}"*) printf 'HTTP' ;;
  *"get deploy"*"readinessProbe}"*) printf '%s' "${READINESS_PROBE-$healthy_readiness_probe}" ;;

  # missing-secret-key: ENV_REFS is "<env>|<secret>|<key>" per variable
  *"get deploy"*"secretKeyRef.key}"*) printf '%s\n' "${ENV_REFS-$healthy_refs}" ;;
  *"get secret"*"go-template"*) printf '%s\n' "${SECRET_KEYS-api-token}" ;;
  *"get secret"*"jsonpath={.data."*) printf 'dG9rZW4=' ;;

  # dns-egress-blocked: EGRESS_POLICY is the policy's egress rules, if any
  *"get networkpolicy default-deny-egress -o jsonpath"*)
    [ -n "${EGRESS_POLICY-}" ] || exit 1
    printf '%s' "$EGRESS_POLICY"
    ;;
  *"get networkpolicy default-deny-egress"*) [ -n "${EGRESS_POLICY-}" ] || exit 1 ;;
  *"get deploy"*'env[?(@.name=="UPSTREAM_URL")].value}'*) printf '%s' "${UPSTREAM_NOW-}" ;;

  # webhook-cert-expired: VWC_SERVICE is the Service the pod-policy webhook
  # calls, if there is one; the serving certificate is kept as tls.crt
  *"get validatingwebhookconfiguration pod-policy"*)
    [ -n "${VWC_SERVICE-}" ] || exit 1
    printf '%s' "$VWC_SERVICE"
    ;;
  *"get namespace pod-policy -o jsonpath"*) printf '%s' "${POLICY_NS_PHASE-}" ;;
  *"get namespace pod-policy"*) [ -n "${POLICY_NS_PHASE-}" ] && [ -z "${POLICY_NS_GONE-}" ] || exit 1 ;;
  *"create secret tls"*)
    for arg in "$@"; do
      case "$arg" in --cert=*) cp "${arg#--cert=}" "$STUB_DIR/tls.crt" ;; esac
    done
    case "$*" in *"--dry-run=client"*) printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\ntype: kubernetes.io/tls\n' ;; esac
    ;;
  *"create -f -"*) cat >>"$STUB_DIR/created.yaml" ;;

  # rbac-forbidden-serviceaccount: RB_SUBJECT is the ServiceAccount the
  # pod-reporter RoleBinding names, if there is one; OPS_CRBS the ClusterRoleBindings
  # and OPS_RBS the app's RoleBindings that name an account in ops; REPORTER_LOG
  # what the reporter logged last
  *"get rolebinding pod-reporter"*) printf '%s' "${RB_SUBJECT-}" ;;
  *"get rolebinding -o go-template"*) printf '%s' "${OPS_RBS-}" ;;
  *"get namespace ops -o jsonpath"*) printf '%s' "${OPS_NS_PHASE-}" ;;
  *"get namespace ops"*) [ -n "${OPS_NS_PHASE-}" ] && [ -z "${OPS_NS_GONE-}" ] || exit 1 ;;
  *"get clusterrolebinding"*"go-template"*) printf '%s' "${OPS_CRBS-}" ;;
  *"logs deploy/pod-reporter"*) printf '%s' "${REPORTER_LOG-}" ;;
  *"get pods -l app.kubernetes.io/name=pod-reporter"*) printf '%s' "${REPORTER_RESTARTS-1}" ;;


  # stray-pod-behind-service
  *"get pod cart-debug"*) if [ -n "${STRAY_POD-}" ]; then echo "pod/cart-debug"; else exit 1; fi ;;
  *"get deploy"*'containers[0].image}'*) printf '%s' "${IMAGE-registry.lab:5000/shop/cart:v1.4.0}" ;;

  # noisy-neighbor
  *"get pods"*"custom-columns=NAME"*) [ -z "${VICTIM_PODS-set}" ] || echo "${VICTIM_PODS-cart-abc node-1 Running}" ;;
  *"get nodes"*) echo "node/node-1" ;;
  *"get node "*) printf '%s' "${NODE_CPU-4}" ;;
  *"get ns"*"jsonpath={.status.phase}"*) printf '%s' "${NS_PHASE-}" ;;
  *"get ns"*) [ -z "${NS_PHASE-}" ] && exit 1 ;;

  # PARTICIPANTS says the lab has given out a participant kubeconfig
  "get namespace lab-participants") [ -n "${PARTICIPANTS-}" ] || exit 1 ;;
  *"create rolebinding lab-participants"*) echo "kind: RoleBinding" ;;

  # liveness-checks-dependency: MAINT_POLICY says the maintenance policy is in
  # the database's namespace; HEALTH_ENV_NOW is the app's HEALTH_CHECK_DATABASE
  *"-n postgres get networkpolicy db-maintenance-window"*) [ -n "${MAINT_POLICY-}" ] || exit 1 ;;
  *'env[?(@.name=="HEALTH_CHECK_DATABASE")].value}'*) printf '%s' "${HEALTH_ENV_NOW-}" ;;
  # configmap-mount-shadows-dir: SETTINGS_IN_USE is the volume that reads the
  # settings ConfigMap, EXISTING_SETTINGS says the ConfigMap is already there,
  # APP_DIR_LS is what the pod lists in /app and WAITING the pods and their
  # waiting reasons; SETTINGS_VOLUMES ("name|configmap" lines), SETTINGS_CONTAINERS
  # and SETTINGS_MOUNTS (the first container's mounted volume names) are the
  # Deployment's own
  *"get deploy"*"volumeMounts[*]"*) printf '%s\n' "${SETTINGS_MOUNTS-}" ;;
  *"get deploy"*"volumes[*]"*) printf '%s\n' "${SETTINGS_VOLUMES-}" ;;
  *"get deploy"*"containers[*]"*) printf '%s\n' "${SETTINGS_CONTAINERS-app}" ;;
  *"get deploy"*'volumes[?(@.configMap.name=='*) printf '%s' "${SETTINGS_IN_USE-}" ;;
  *"get cm cart-settings -o name"*) [ -z "${EXISTING_SETTINGS-}" ] || echo configmap/cart-settings ;;
  *" exec "*"ls -A /app"*) printf '%s' "${APP_DIR_LS-app}" ;;
  *"get pods"*"waiting.reason"*) printf '%s' "${WAITING-}" ;;
  # dns-search-list-overridden: DNS_POLICY_NOW and DNS_CONFIG_NOW are the
  # Deployment's dnsPolicy and dnsConfig; KUBE_DNS_IP is the cluster DNS
  # Service's address, "none" for a lab without it
  *"get deploy"*"jsonpath={.spec.template.spec.dnsPolicy}"*) printf '%s' "${DNS_POLICY_NOW-ClusterFirst}" ;;
  *"get deploy"*"jsonpath={.spec.template.spec.dnsConfig}"*) printf '%s' "${DNS_CONFIG_NOW-}" ;;
  *"get svc kube-dns"*) [ "${KUBE_DNS_IP-10.43.0.10}" = none ] || printf '%s' "${KUBE_DNS_IP-10.43.0.10}" ;;
esac
exit 0
STUB
}

inject() {
  run bash "$ROOT/incidents/$1/inject.sh"
}

resolve() {
  run bash "$ROOT/incidents/$1/resolve.sh"
}

# Each fault with the kubectl call that makes its change.
faults() {
  cat <<'EOF'
service-selector-broken|patch svc cart
crashloop-bad-config|set env deploy/cart
bad-deploy-rollout|set image deploy/cart
oom-kill|set resources deploy/cart
network-blackhole|rollout restart deploy/cart
noisy-neighbor|apply -f -
pending-unschedulable|patch deploy cart --type=strategic
liveness-probe-kill|patch deploy cart --type=json
probe-misconfigured|readinessProbe/httpGet/path
missing-secret-key|patch secret cart-secret --type=json
cpu-throttling|set resources deploy/cart --limits=cpu=
hpa-not-scaling|-n shop patch deploy cart --type=json
dns-egress-blocked|apply -n shop -f -
postgres-too-many-clients|set env deploy/cart --from=secret/cart-db
webhook-cert-expired|-n shop rollout restart deploy/cart
tls-cert-renewal-failed|-n shop create secret tls cart-tls-secret
rbac-forbidden-serviceaccount|-n shop patch rolebinding pod-reporter --type=json
stray-pod-behind-service|run cart-debug
envoy-upstream-reset|-n shop patch svc cart-canary --type=json
helm-release-stuck|-n shop create -f -
exec-format-error|set image deploy/cart
liveness-checks-dependency|apply -n postgres -f -
stale-upstream-ip|-n shop apply -f -
configmap-mount-shadows-dir|-n shop patch deploy cart --type=strategic
dns-search-list-overridden|/spec/template/spec/dnsPolicy
pvc-pending|-n shop patch deploy cart --type=strategic
volume-permission-denied|-n shop patch deploy cart --type=strategic
config-change-not-live|-n shop patch configmap cart-settings --type=merge
namespace-stuck-terminating|delete namespace preview-142 --wait=false
node-taint-not-tolerated|taint node node-2 dedicated=cart:NoSchedule
EOF
}

# Faults that arm a PrometheusRule.
paged_faults() {
  faults | grep -v -e '^helm-release-stuck'
}

# Faults that keep a record of what resolve must undo.
recording_faults() {
  faults | grep -v -e '^noisy-neighbor'
}

# Faults that change the workload's own namespace. noisy-neighbor runs in a
# namespace of its own instead.
in_namespace_faults() {
  faults | grep -v -e '^noisy-neighbor'
}

# line_of <args> - the position in the call log of the first matching call.
line_of() {
  calls_for kubectl | grep -n -- "$1" | head -1 | cut -d: -f1
}

# ── Every fault ───────────────────────────────────────────────────────────────

@test "inject makes its change on a healthy lab" {
  while IFS='|' read -r fault change; do
    reset_calls
    inject "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    assert_called kubectl "$change" || { echo "$fault"; return 1; }
  done < <(faults)
}

@test "inject output names neither the fault nor the lab's own marker" {
  while IFS='|' read -r fault _; do
    inject "$fault"
    case "$output" in
      *labfault* | *"$fault"*) echo "$fault gives itself away: $output"; return 1 ;;
    esac
  done < <(faults)
}

@test "stray-pod-behind-service: inject output does not name the mechanism" {
  inject stray-pod-behind-service
  [ "$status" -eq 0 ]
  [[ "$output" == *"Injecting the fault into shop..."* ]] || false
  [[ "$output" != *"diagnostic pod"* ]] || false
}

@test "inject writes no annotation, label or labfault name on the workload's objects" {
  while IFS='|' read -r fault _; do
    reset_calls
    inject "$fault"
    refute_called kubectl "annotate" || { echo "$fault"; return 1; }
    refute_called kubectl " label " || { echo "$fault"; return 1; }
    if calls_for kubectl | grep -e '-n shop' | grep -q labfault; then
      echo "$fault writes labfault into the workload's namespace:"
      calls_for kubectl | grep -e '-n shop' | grep labfault
      return 1
    fi
  done < <(faults)
}

@test "nothing inject applies in the workload's namespace is named or labelled for the lab" {
  while IFS='|' read -r fault _; do
    : >"$STUB_DIR/applied.yaml"
    inject "$fault"
    if grep -q -e labfault -e "$fault" "$STUB_DIR/applied.yaml"; then
      echo "$fault applies an object that names itself:"
      grep -n -e labfault -e "$fault" "$STUB_DIR/applied.yaml"
      return 1
    fi
  done < <(in_namespace_faults)
}

@test "inject fails when the call that makes its change fails" {
  while IFS='|' read -r fault change; do
    FAIL_ON="$change" inject "$fault"
    [ "$status" -ne 0 ] || { echo "$fault reported success over a failed change"; return 1; }
  done < <(faults)
}

@test "inject carries on without paging when the alert rule cannot be installed" {
  while IFS='|' read -r fault change; do
    reset_calls
    FAIL_ON="apply -n monitoring" inject "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    [[ "$output" == *"alert rule"* ]] || false
    assert_called kubectl "$change"
  done < <(paged_faults)
}

@test "inject records what resolve needs before it changes anything" {
  while IFS='|' read -r fault change; do
    reset_calls
    inject "$fault"
    saved="$(line_of "create configmap labfault-$fault")"
    changed="$(line_of "$change")"
    [ -n "$saved" ] || { echo "$fault recorded nothing"; return 1; }
    [ "$saved" -lt "$changed" ] || { echo "$fault changed the lab before recording"; return 1; }
    assert_called kubectl "-n kube-system create configmap labfault-$fault"
  done < <(recording_faults)
}

@test "inject fails without changing anything when the record cannot be saved" {
  while IFS='|' read -r fault change; do
    reset_calls
    FAIL_ON="create configmap" inject "$fault"
    [ "$status" -ne 0 ] || { echo "$fault injected with no record"; return 1; }
    refute_called kubectl "$change"
  done < <(recording_faults)
}

@test "resolve forgets the record and disarms the page" {
  while IFS='|' read -r fault _; do
    reset_calls
    resolve "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    assert_called kubectl "delete prometheusrule labfault-$fault labfault-silent -n monitoring"
  done < <(paged_faults)
  while IFS='|' read -r fault _; do
    reset_calls
    resolve "$fault"
    assert_called kubectl "-n kube-system delete configmap labfault-$fault --ignore-not-found"
  done < <(recording_faults)
}

@test "a silent inject arms its page under a neutral rule and group name" {
  while IFS='|' read -r fault _; do
    : >"$STUB_DIR/applied-monitoring.yaml"
    FAULT_SILENT=1 inject "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    rule="$STUB_DIR/applied-monitoring.yaml"
    if grep -v '^ *#' "$rule" | grep -q "$fault"; then
      echo "$fault names itself in its rule:"
      grep -n "$fault" "$rule"
      return 1
    fi
    [ "$(grep -c -e 'name: labfault-silent$' "$rule")" -eq 2 ] || { echo "$fault: rule and group not renamed"; return 1; }
    grep -q 'alert: LabFault' "$rule" || { echo "$fault lost its alert"; return 1; }
  done < <(paged_faults)
}

@test "an inject that is not silent keeps the rule named after the fault" {
  while IFS='|' read -r fault _; do
    : >"$STUB_DIR/applied-monitoring.yaml"
    inject "$fault"
    [ "$(grep -c -e "name: labfault-$fault\$" "$STUB_DIR/applied-monitoring.yaml")" -eq 2 ] || { echo "$fault"; return 1; }
  done < <(paged_faults)
}

@test "inject and resolve act on the bound workload, never on the default app" {
  while IFS='|' read -r fault _; do
    reset_calls
    inject "$fault"
    resolve "$fault"
    if grep -q 'go-api' "$STUB_LOG" "$STUB_DIR/applied.yaml" 2>/dev/null; then
      echo "$fault names go-api although bound to shop/cart:"
      grep 'go-api' "$STUB_LOG" "$STUB_DIR/applied.yaml"
      return 1
    fi
  done < <(faults)
}

# ── service-selector-broken ───────────────────────────────────────────────────

@test "service-selector-broken: inject points the Service at a renamed label and records the whole selector" {
  inject service-selector-broken
  [ "$status" -eq 0 ]
  assert_called kubectl 'patch svc cart -p {"spec":{"selector":{"app.kubernetes.io/name":"cart-v2"}}}'
  assert_called kubectl '--from-literal=original-selector={"app.kubernetes.io/name":"cart","tier":"web"}'
}

@test "service-selector-broken: a second inject changes nothing" {
  SVC_LABEL=cart-v2 inject service-selector-broken
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "service-selector-broken: the selector inject writes is one the check rejects" {
  inject service-selector-broken
  written="$(calls_for kubectl | sed -n 's/.*patch svc cart -p {"spec":{"selector":\(.*\)}}$/\1/p')"
  [ -n "$written" ]
  stub_script curl <<'STUB'
printf '200'
STUB
  export CHECK_SELECTOR="$written"
  stub_script kubectl <<'STUB'
case "$*" in
  *"jsonpath={.spec.selector}"*) printf '%s' "$CHECK_SELECTOR" ;;
  *"jsonpath={.spec.template.metadata.labels}"*) printf '%s' '{"app.kubernetes.io/name":"cart","tier":"web"}' ;;
esac
STUB
  run bash "$ROOT/incidents/service-selector-broken/checks/resolved.sh"
  [ "$status" -ne 0 ]
}

@test "service-selector-broken: resolve replaces the selector with the recorded one" {
  RECORD_original_selector='{"app.kubernetes.io/name":"cart","tier":"web"}' SVC_LABEL=cart-v2 \
    resolve service-selector-broken
  [ "$status" -eq 0 ]
  assert_called kubectl 'patch svc cart --type=json'
  assert_called kubectl '"op":"replace","path":"/spec/selector","value":{"app.kubernetes.io/name":"cart","tier":"web"}}'
}

@test "service-selector-broken: resolve with no record on a healthy Service changes nothing" {
  resolve service-selector-broken
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nothing to resolve"* ]] || false
  refute_called kubectl "patch"
}

@test "service-selector-broken: resolve after a fix made on the Deployment's labels leaves the Service alone" {
  RECORD_original_selector='{"app.kubernetes.io/name":"cart","tier":"web"}' SVC_LABEL=cart-v2 POD_LABEL=cart-v2 \
    resolve service-selector-broken
  [ "$status" -eq 0 ]
  refute_called kubectl "patch"
  assert_called kubectl "delete configmap labfault-service-selector-broken"
  assert_called kubectl "delete prometheusrule labfault-service-selector-broken"
}

@test "service-selector-broken: resolve with no record on a broken Service restores from the Deployment" {
  SVC_LABEL=cart-v2 MATCH_LABELS='{"app.kubernetes.io/name":"cart"}' resolve service-selector-broken
  [ "$status" -eq 0 ]
  assert_called kubectl '"value":{"app.kubernetes.io/name":"cart"}}]'
}

@test "service-selector-broken: resolve fails with the command to run when nothing says what to restore" {
  SVC_LABEL=cart-v2 resolve service-selector-broken
  [ "$status" -ne 0 ]
  [[ "$output" == *"restore it by hand"* ]] || false
  refute_called kubectl "patch"
}

# ── stray-pod-behind-service ─────────────────────────────────────────────────

@test "stray-pod-behind-service: inject creates a labelled debug pod and records its name" {
  inject stray-pod-behind-service
  [ "$status" -eq 0 ]
  assert_called kubectl "run cart-debug"
  assert_called kubectl "--labels=app.kubernetes.io/name=cart"
  assert_called kubectl "--env=UPSTREAM_URL=http://no-such-upstream.invalid:8080"
  assert_called kubectl "--from-literal=pod=cart-debug"
}

@test "stray-pod-behind-service: inject names the pod's port as the Deployment does, so a Service with a named targetPort routes to it" {
  inject stray-pod-behind-service
  [ "$status" -eq 0 ]
  assert_called kubectl '"ports":.{"name":"http","containerPort":8080}'
  assert_called kubectl "--override-type=strategic"
}

@test "stray-pod-behind-service: inject keeps an unnamed port unnamed" {
  PORT_SPEC=" 9090" inject stray-pod-behind-service
  [ "$status" -eq 0 ]
  assert_called kubectl '"ports":.{"containerPort":9090}'
}

@test "stray-pod-behind-service: inject stops when the Deployment declares no port" {
  PORT_SPEC="" inject stray-pod-behind-service
  [ "$status" -ne 0 ]
  refute_called kubectl " run cart-debug"
}

@test "stray-pod-behind-service: a second inject changes nothing" {
  STRAY_POD=yes RECORD_pod=cart-debug inject stray-pod-behind-service
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl " run cart-debug"
  refute_called kubectl "create configmap"
}

@test "stray-pod-behind-service: resolve deletes the recorded pod and disarms the alert" {
  RECORD_pod=cart-debug resolve stray-pod-behind-service
  [ "$status" -eq 0 ]
  assert_called kubectl "delete pod cart-debug --ignore-not-found"
  assert_called kubectl "delete prometheusrule labfault-stray-pod-behind-service"
  assert_called kubectl "delete configmap labfault-stray-pod-behind-service"
}

@test "stray-pod-behind-service: resolve with no record removes the fixed debug pod" {
  resolve stray-pod-behind-service
  [ "$status" -eq 0 ]
  assert_called kubectl "delete pod cart-debug --ignore-not-found"
}

# ── crashloop-bad-config ──────────────────────────────────────────────────────

@test "crashloop-bad-config: inject sets the bad port and records that there was none" {
  inject crashloop-bad-config
  [ "$status" -eq 0 ]
  assert_called kubectl "set env deploy/cart -c app PORT=80800"
  assert_called kubectl "--from-literal=original-port=none"
}

@test "crashloop-bad-config: inject records the port the workload set itself" {
  PORT_NOW=9090 inject crashloop-bad-config
  assert_called kubectl "--from-literal=original-port=9090"
}

@test "crashloop-bad-config: inject retires this Deployment's older ReplicaSets only" {
  inject crashloop-bad-config
  assert_called kubectl "scale rs cart-old --replicas=0"
  refute_called kubectl "scale rs cart-new"
  refute_called kubectl "scale rs other-old"
}

@test "crashloop-bad-config: a second inject changes nothing" {
  PORT_NOW=80800 inject crashloop-bad-config
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "create configmap"
}

@test "crashloop-bad-config: resolve restores the port in every recorded case" {
  # recorded port | port now | the call resolve must make ("" for none)
  while IFS='|' read -r recorded now want; do
    reset_calls
    RECORD_original_port="$recorded" PORT_NOW="$now" resolve crashloop-bad-config
    [ "$status" -eq 0 ] || { echo "recorded=$recorded now=$now: $output"; return 1; }
    if [ -n "$want" ]; then
      assert_called kubectl "$want" || { echo "recorded=$recorded now=$now"; return 1; }
    else
      refute_called kubectl "set env" || { echo "recorded=$recorded now=$now"; return 1; }
    fi
  done <<'EOF'
9090|80800|set env deploy/cart -c app PORT=9090
none|80800|set env deploy/cart -c app PORT-
none|7070|set env deploy/cart -c app PORT-
|80800|set env deploy/cart -c app PORT=8080
9090|9090|
none||
||
EOF
}

# ── bad-deploy-rollout ────────────────────────────────────────────────────────

@test "bad-deploy-rollout: inject swaps the tag and keeps the registry port" {
  inject bad-deploy-rollout
  [ "$status" -eq 0 ]
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v99.9.9"
  assert_called kubectl "--from-literal=original-image=registry.lab:5000/shop/cart:v1.4.0"
}

@test "bad-deploy-rollout: inject tags an image that had no tag" {
  IMAGE=registry.lab:5000/shop/cart inject bad-deploy-rollout
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v99.9.9"
}

@test "bad-deploy-rollout: a second inject changes nothing" {
  IMAGE=registry.lab:5000/shop/cart:v99.9.9 inject bad-deploy-rollout
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set image"
  refute_called kubectl "create configmap"
}

@test "bad-deploy-rollout: resolve restores the recorded image" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 IMAGE=registry.lab:5000/shop/cart:v99.9.9 \
    resolve bad-deploy-rollout
  [ "$status" -eq 0 ]
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v1.4.0"
}

@test "bad-deploy-rollout: resolve with no record recovers the image from the pod still serving" {
  IMAGE=registry.lab:5000/shop/cart:v99.9.9 \
    SERVING="$(printf 'false registry.lab:5000/shop/cart:v99.9.9\ntrue registry.lab:5000/shop/cart:v1.3.0')" \
    resolve bad-deploy-rollout
  [ "$status" -eq 0 ]
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v1.3.0"
}

@test "bad-deploy-rollout: resolve with nothing to recover from says how to roll back" {
  IMAGE=registry.lab:5000/shop/cart:v99.9.9 resolve bad-deploy-rollout
  [[ "$output" == *"rollout undo deploy/cart"* ]] || false
  refute_called kubectl "set image"
}

@test "bad-deploy-rollout: resolve on a healthy lab changes no image" {
  resolve bad-deploy-rollout
  [ "$status" -eq 0 ]
  refute_called kubectl "set image"
}

@test "bad-deploy-rollout: resolve after a hand fix leaves the release the learner shipped" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 IMAGE=registry.lab:5000/shop/cart:v1.5.0 \
    resolve bad-deploy-rollout
  [ "$status" -eq 0 ]
  refute_called kubectl "set image"
  assert_called kubectl "delete configmap labfault-bad-deploy-rollout"
}

# ── exec-format-error ─────────────────────────────────────────────────────────

# emulated_arch <arch> - the stubbed Docker starts binaries built for <arch>.
emulated_arch() {
  local rules="$STUB_DIR/spec/docker/rules"
  { printf 'inspect -f {{.State.Running}} release-check-%s-\t0\ttrue\n' "$1"; cat "$rules"; } >"$rules.new"
  mv "$rules.new" "$rules"
}

@test "exec-format-error: inject moves on to an architecture this Docker cannot emulate" {
  emulated_arch amd64
  NODE1_ARCH=arm64 inject exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  assert_called docker "build --build-arg GOARCH=amd64"
  assert_called docker "build --build-arg GOARCH=riscv64"
  assert_called docker "rm -f release-check-amd64-"
  assert_called kubectl "set image deploy/cart"
}

@test "exec-format-error: inject passes over a build that stops for any reason but an exec format error" {
  # The amd64 build runs under emulation and exits on its own: not the fault.
  local rules="$STUB_DIR/spec/docker/rules"
  { printf 'logs release-check-amd64-\t0\tpanic: no config\n'; cat "$rules"; } >"$rules.new"
  mv "$rules.new" "$rules"
  NODE1_ARCH=arm64 inject exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  assert_called docker "build --build-arg GOARCH=riscv64"
}

@test "exec-format-error: inject stops and leaves the lab as it was when every architecture is emulated" {
  for arch in amd64 riscv64 ppc64le s390x loong64; do emulated_arch "$arch"; done
  NODE1_ARCH=arm64 inject exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"emulation"* ]] || false
  refute_called kubectl "set image"
  assert_called kubectl "delete configmap labfault-exec-format-error"
}

@test "exec-format-error: inject builds for the other architecture when the nodes are arm64" {
  NODE1_ARCH=arm64 inject exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  assert_called docker "build --build-arg GOARCH=amd64"
  refute_called docker "GOARCH=arm64"
}

@test "exec-format-error: inject builds for the other architecture when the nodes are amd64" {
  NODE1_ARCH=amd64 inject exec-format-error
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  assert_called docker "build --build-arg GOARCH=arm64"
  refute_called docker "GOARCH=amd64"
}

@test "exec-format-error: inject judges a mixed cluster by the node the workload runs on" {
  POD_NODE=node-2 NODE2_ARCH=amd64 FIRST_NODE_ARCH=arm64 NODE1_ARCH=arm64 inject exec-format-error
  [ "$status" -eq 0 ]
  assert_called docker "GOARCH=arm64"
  reset_calls
  POD_NODE=node-2 NODE2_ARCH=arm64 FIRST_NODE_ARCH=amd64 NODE1_ARCH=amd64 inject exec-format-error
  assert_called docker "GOARCH=amd64"
}

@test "exec-format-error: inject falls back to the first node when the workload has no running pod" {
  POD_NODE="" FIRST_NODE_ARCH=amd64 inject exec-format-error
  [ "$status" -eq 0 ]
  assert_called docker "GOARCH=arm64"
}

@test "exec-format-error: inject refuses an architecture it cannot flip, before changing anything" {
  for arch in "" riscv64; do
    reset_calls
    NODE1_ARCH="$arch" FIRST_NODE_ARCH="$arch" inject exec-format-error
    [ "$status" -ne 0 ] || { echo "injected on '$arch'"; return 1; }
    [[ "$output" == *"cannot tell which CPU architecture"* ]] || false
    refute_called docker
    refute_called kubectl "set image"
    refute_called kubectl "create configmap"
  done
}

@test "exec-format-error: inject builds the app source under the next release tag and loads it into k3d" {
  inject exec-format-error
  [ "$status" -eq 0 ]
  assert_called docker "-t registry.lab:5000/shop/cart:v1.8.4 $APP_SOURCE_DIR"
  assert_called k3d "image import registry.lab:5000/shop/cart:v1.8.4 -c snowops"
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v1.8.4"
}

@test "exec-format-error: inject loads the image into kind on a kind lab" {
  PROFILE=kind CLUSTER_NAME=drill inject exec-format-error
  [ "$status" -eq 0 ]
  assert_called kind "load docker-image registry.lab:5000/shop/cart:v1.8.4 --name drill"
  refute_called k3d
}

@test "exec-format-error: inject loads the image before the Deployment points at it" {
  inject exec-format-error
  built="$(calls_for docker | grep -n 'build' | head -1 | cut -d: -f1)"
  [ -n "$built" ]
  [ "$(grep -n -e '^k3d' -e '^docker' -e 'set image deploy/cart' "$STUB_LOG" | tail -1 | grep -c 'set image')" -eq 1 ]
  [ "$(grep -n '^k3d' "$STUB_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n 'set image deploy/cart' "$STUB_LOG" | head -1 | cut -d: -f1)" ]
}

@test "exec-format-error: inject refuses a runtime that cannot load a local image, before changing anything" {
  PROFILE=incluster inject exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"incluster runtime"* ]] || false
  refute_called docker
  refute_called kubectl "set image"
  refute_called kubectl "create configmap"
}

@test "exec-format-error: inject says so when the app source is not there" {
  APP_SOURCE_DIR="$BATS_TEST_TMPDIR/missing" inject exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"no buildable cart source found at $BATS_TEST_TMPDIR/missing"* ]] || false
  refute_called docker
  refute_called kubectl "set image"
  refute_called kubectl "create configmap"
}

@test "exec-format-error: inject refuses a Dockerfile that cannot cross-compile" {
  printf 'FROM scratch\n' >"$APP_SOURCE_DIR/Dockerfile"
  inject exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"no buildable cart source"* ]] || false
  refute_called docker
}

@test "exec-format-error: inject records the image, the replica count and the release before it changes anything" {
  REPLICAS=3 inject exec-format-error
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-image=registry.lab:5000/shop/cart:v1.4.0"
  assert_called kubectl "--from-literal=replicas=3"
  assert_called kubectl "--from-literal=faulty-image=registry.lab:5000/shop/cart:v1.8.4"
  [ "$(line_of 'create configmap labfault-exec-format-error')" -lt "$(line_of 'set image')" ]
}

@test "exec-format-error: the release tag and the output do not name the architecture or the fault" {
  stub_stdout docker "step 5: RUN GOARCH=amd64 go build"
  for arch in arm64 amd64; do
    reset_calls
    NODE1_ARCH="$arch" inject exec-format-error
    [ "$status" -eq 0 ]
    image="$(calls_for kubectl | grep 'set image' | sed 's/.* app=//')"
    for text in "$image" "$output"; do
      case "$text" in
        *amd* | *arm* | *arch* | *GOARCH* | *fault* | *format*) echo "gives the answer away: $text"; return 1 ;;
      esac
    done
  done
}

@test "exec-format-error: a second inject changes nothing" {
  IMAGE=registry.lab:5000/shop/cart:v1.8.4 inject exec-format-error
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called docker
  refute_called k3d
  refute_called kubectl "set image"
  refute_called kubectl "create configmap"
}

@test "exec-format-error: a failed build changes nothing and drops the record and the rule" {
  stub_when docker build 1
  inject exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"building the release image failed"* ]] || false
  refute_called k3d
  refute_called kubectl "set image"
  assert_called kubectl "-n kube-system delete configmap labfault-exec-format-error"
  assert_called kubectl "delete prometheusrule labfault-exec-format-error"
}

@test "exec-format-error: a failed image load changes nothing and drops the record and the rule" {
  stub_when k3d "image import" 1
  inject exec-format-error
  [ "$status" -ne 0 ]
  [[ "$output" == *"loading the release image into the cluster failed"* ]] || false
  refute_called kubectl "set image"
  assert_called kubectl "-n kube-system delete configmap labfault-exec-format-error"
}

@test "exec-format-error: resolve sets the recorded image back and does not roll back" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 IMAGE=registry.lab:5000/shop/cart:v1.8.4 \
    resolve exec-format-error
  [ "$status" -eq 0 ]
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v1.4.0"
  refute_called kubectl "rollout undo"
  assert_called kubectl "-n kube-system delete configmap labfault-exec-format-error"
}

@test "exec-format-error: resolve raises replicas that a hand fix lowered, and keeps higher ones" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 RECORD_replicas=3 REPLICAS=0 \
    IMAGE=registry.lab:5000/shop/cart:v1.8.4 resolve exec-format-error
  [ "$status" -eq 0 ]
  assert_called kubectl "scale deploy/cart --replicas=3"
  reset_calls
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 RECORD_replicas=2 REPLICAS=4 \
    IMAGE=registry.lab:5000/shop/cart:v1.8.4 resolve exec-format-error
  refute_called kubectl "scale"
}

@test "exec-format-error: resolve resumes a paused rollout" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 PAUSED=true \
    IMAGE=registry.lab:5000/shop/cart:v1.8.4 resolve exec-format-error
  [ "$status" -eq 0 ]
  assert_called kubectl "rollout resume deploy/cart"
  resumed="$(line_of 'rollout resume')"
  [ "$(line_of 'set image')" -lt "$resumed" ]
}

@test "exec-format-error: resolve leaves a running rollout alone" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 IMAGE=registry.lab:5000/shop/cart:v1.8.4 \
    resolve exec-format-error
  refute_called kubectl "rollout resume"
}

@test "exec-format-error: resolve with no record recovers the image from the pod still serving" {
  IMAGE=registry.lab:5000/shop/cart:v1.8.4 \
    SERVING="$(printf 'false registry.lab:5000/shop/cart:v1.8.4\ntrue registry.lab:5000/shop/cart:v1.3.0')" \
    resolve exec-format-error
  [ "$status" -eq 0 ]
  assert_called kubectl "set image deploy/cart app=registry.lab:5000/shop/cart:v1.3.0"
}

@test "exec-format-error: resolve with nothing to recover from says how to roll back" {
  IMAGE=registry.lab:5000/shop/cart:v1.8.4 resolve exec-format-error
  [ "$status" -eq 0 ]
  [[ "$output" == *"rollout undo deploy/cart"* ]] || false
  refute_called kubectl "set image"
}

@test "exec-format-error: resolve on a healthy lab changes no image" {
  resolve exec-format-error
  [ "$status" -eq 0 ]
  refute_called kubectl "set image"
}

@test "exec-format-error: resolve after a hand fix leaves the release the learner shipped" {
  RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 IMAGE=registry.lab:5000/shop/cart:v1.5.0 \
    resolve exec-format-error
  [ "$status" -eq 0 ]
  refute_called kubectl "set image"
  assert_called kubectl "-n kube-system delete configmap labfault-exec-format-error"
}

@test "exec-format-error: resolve does not fail the learner when a step cannot be done" {
  for step in "set image" "rollout resume" "scale deploy"; do
    RECORD_original_image=registry.lab:5000/shop/cart:v1.4.0 RECORD_replicas=3 REPLICAS=0 PAUSED=true \
      IMAGE=registry.lab:5000/shop/cart:v1.8.4 FAIL_ON="$step" resolve exec-format-error
    [ "$status" -eq 0 ] || { echo "$step: $output"; return 1; }
  done
}

# ── oom-kill ──────────────────────────────────────────────────────────────────

@test "oom-kill: inject sizes the limit from the working set and records the originals" {
  MEM_LIMIT=256Mi MEM_REQUEST=128Mi inject oom-kill
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --limits=memory=60Mi --requests=memory=30Mi"
  assert_called kubectl "--from-literal=original-limit=256Mi --from-literal=original-request=128Mi"
}

@test "oom-kill: inject records an unset or zero memory setting as none" {
  MEM_LIMIT=0 inject oom-kill
  assert_called kubectl "--from-literal=original-limit=none --from-literal=original-request=none"
}

@test "oom-kill: inject sizes from the request when there are no metrics" {
  WORKING_SET="" MEM_REQUEST=128Mi inject oom-kill
  assert_called kubectl "set resources deploy/cart --limits=memory=32Mi --requests=memory=16Mi"
}

@test "oom-kill: a cold reading from a just-rolled pod does not size a limit it cannot start under" {
  WORKING_SET=2Mi inject oom-kill
  assert_called kubectl "set resources deploy/cart --limits=memory=12Mi --requests=memory=6Mi"
}

@test "oom-kill: normal output does not reveal sizing details" {
  inject oom-kill
  [ "$status" -eq 0 ]
  case "$output" in
    *[Mm]emory* | *[Ll]imit* | *[Ww]orking\ [Ss]et*)
      echo "normal output gives away the resource fault: $output"
      return 1
      ;;
  esac
}

@test "oom-kill: verbose output includes sizing details" {
  run env FAULT_WAIT_SECONDS=0 bash "$ROOT/incidents/oom-kill/inject.sh" --verbose
  [ "$status" -eq 0 ]
  [[ "$output" == *"working set"* ]] || false
}

# fake_clock makes `date +%s` advance 10 seconds on every call, so a wait on
# the wall clock runs out without the test waiting. The load runs beside the
# wait and reads the clock too, so each new time replaces the file whole:
# written in place, the other one can read it empty.
fake_clock() {
  stub_script date <<'STUB'
n="$(cat "$STUB_DIR/clock" 2>/dev/null || echo 1000)"
echo $((n + 10)) >"$STUB_DIR/clock.$$"
mv -f "$STUB_DIR/clock.$$" "$STUB_DIR/clock"
echo "$n"
STUB
}

@test "oom-kill: normal output hides retry sizing details" {
  fake_clock
  run env FAULT_WAIT_SECONDS=30 bash "$ROOT/incidents/oom-kill/inject.sh"
  [ "$status" -ne 0 ]
  case "$output" in
    *[Mm]emory* | *[Ll]imit* | *[Ww]orking\ [Ss]et*)
      echo "retry output gives away the resource fault: $output"
      return 1
      ;;
  esac
}

@test "oom-kill: a fault that never bites is rolled back before the deadline" {
  fake_clock
  MEM_LIMIT=256Mi MEM_REQUEST=128Mi run env FAULT_WAIT_SECONDS=120 bash "$ROOT/incidents/oom-kill/inject.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"The lab is back as it was"* ]] || false
  assert_called kubectl "delete configmap labfault-oom-kill"
  assert_called kubectl "delete job traffic-k6"
}

@test "oom-kill: a limit that has not bitten after a round is halved" {
  fake_clock
  run env FAULT_WAIT_SECONDS=200 FAULT_ROUND_SECONDS=30 bash "$ROOT/incidents/oom-kill/inject.sh"
  assert_called kubectl "set resources deploy/cart --limits=memory=60Mi"
  assert_called kubectl "set resources deploy/cart --limits=memory=30Mi"
  assert_called kubectl "--from-literal=fault-limit=30Mi"
}

@test "oom-kill: no rollout wait runs past the deadline" {
  fake_clock
  run env FAULT_WAIT_SECONDS=200 FAULT_ROUND_SECONDS=30 bash "$ROOT/incidents/oom-kill/inject.sh"
  ! grep -E 'rollout status deploy/cart --timeout=(9[1-9]|[1-9][0-9]{2,})s' "$STUB_LOG" || false
  assert_called kubectl "rollout status deploy/cart --timeout=90s"
  assert_called kubectl "rollout status deploy/cart --timeout=60s"
}

@test "oom-kill: a new OOMKilled pod ends the wait" {
  fake_clock
  OOM_PODS="cart-new=OOMKilled:137" run env FAULT_WAIT_SECONDS=120 bash "$ROOT/incidents/oom-kill/inject.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Done."* ]] || false
  refute_called kubectl "delete configmap labfault-oom-kill"
}

@test "oom-kill: a pod killed with exit code 137 and no OOMKilled reason ends the wait" {
  fake_clock
  OOM_PODS="cart-new=Error:137" run env FAULT_WAIT_SECONDS=120 bash "$ROOT/incidents/oom-kill/inject.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Done."* ]] || false
}

@test "oom-kill: a pod that exited with another code does not end the wait" {
  fake_clock
  OOM_PODS="cart-new=Error:1" run env FAULT_WAIT_SECONDS=120 bash "$ROOT/incidents/oom-kill/inject.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"The lab is back as it was"* ]] || false
}

@test "oom-kill: a second inject changes nothing, even after the limit was tightened" {
  RECORD_original_limit=256Mi RECORD_fault_limit=15Mi MEM_LIMIT=15Mi inject oom-kill
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set resources"
}

@test "oom-kill: a record left by a hand fix does not stop a new inject" {
  RECORD_original_limit=256Mi RECORD_fault_limit=15Mi MEM_LIMIT=512Mi inject oom-kill
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --limits=memory=60Mi"
}

@test "oom-kill: resolve restores the recorded limit and request" {
  RECORD_original_limit=256Mi RECORD_original_request=128Mi resolve oom-kill
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --limits=memory=256Mi"
  assert_called kubectl "set resources deploy/cart --requests=memory=128Mi"
}

@test "oom-kill: resolve removes settings the workload never had instead of writing zero" {
  RECORD_original_limit=none RECORD_original_request=none resolve oom-kill
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/resources/limits/memory"'
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/resources/requests/memory"'
  refute_called kubectl "set resources"
}

@test "oom-kill: resolve with no record leaves the workload's own memory settings alone" {
  MEM_LIMIT=256Mi MEM_REQUEST=128Mi resolve oom-kill
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record of the original memory settings"* ]] || false
  refute_called kubectl "set resources"
  refute_called kubectl "patch"
}

@test "oom-kill: resolve waits for its rollout only as long as it is told" {
  RECORD_original_limit=256Mi RECORD_original_request=128Mi run env ROLLOUT_TIMEOUT_SECONDS=45 bash "$ROOT/incidents/oom-kill/resolve.sh"
  assert_called kubectl "rollout status deploy/cart --timeout=45s"
}

@test "oom-kill: resolve stops the traffic inject started" {
  resolve oom-kill
  assert_called kubectl "delete job traffic-k6"
}

# wait_for_call <kubectl-arg-substring> - the load runs in the background, so
# give its first request a moment to reach the stub.
wait_for_call() {
  local i=0
  while [ "$i" -lt 50 ]; do
    grep -q -- "$1" "$STUB_LOG" && return 0
    /bin/sleep 0.1
    i=$((i + 1))
  done
  echo "no call containing: $1" >&2
  return 1
}

# inject_without_generator injects oom-kill on a lab whose k6 pod cannot run,
# with one request loop; fd 3 is closed so bats does not wait on the loop.
inject_without_generator() {
  TRAFFIC_PHASE=Pending FAULT_LOAD_WORKERS=1 run bash "$ROOT/incidents/oom-kill/inject.sh" 3>&-
}

@test "oom-kill: inject with a working generator sends no requests from this machine" {
  inject oom-kill
  [ "$status" -eq 0 ]
  [[ "$output" != *"from this machine"* ]] || false
  [ ! -e "$LAB_STATE_DIR/incident-load/oom-kill.run" ]
  refute_called kubectl "get --raw"
}

@test "oom-kill: inject sends the requests itself when the generator pod cannot run" {
  inject_without_generator
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Sending the requests from this machine"* ]] || false
  assert_called kubectl "delete job traffic-k6"
  [ -s "$LAB_STATE_DIR/incident-load/oom-kill.run" ]
  wait_for_call "get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/"
}

@test "oom-kill: inject sends the requests itself when the generator cannot be applied" {
  FAIL_ON="create configmap traffic-profile" FAULT_LOAD_WORKERS=1 run bash "$ROOT/incidents/oom-kill/inject.sh" 3>&-
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Sending the requests from this machine"* ]] || false
  wait_for_call "get --raw /api/v1/namespaces/shop/services/cart:8080/proxy/"
}

@test "oom-kill: the requests sent from this machine still end in an OOMKill wait that can succeed" {
  fake_clock
  OOM_PODS="cart-new=OOMKilled:137" TRAFFIC_PHASE=Pending FAULT_WAIT_SECONDS=120 FAULT_LOAD_WORKERS=1 \
    run bash "$ROOT/incidents/oom-kill/inject.sh" 3>&-
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Done."* ]] || false
}

@test "oom-kill: a fault that never bites stops the requests it sent" {
  fake_clock
  TRAFFIC_PHASE=Pending FAULT_WAIT_SECONDS=120 FAULT_LOAD_WORKERS=1 \
    run bash "$ROOT/incidents/oom-kill/inject.sh" 3>&-
  [ "$status" -ne 0 ]
  [[ "$output" == *"The lab is back as it was"* ]] || false
  [ ! -e "$LAB_STATE_DIR/incident-load/oom-kill.run" ]
}

@test "oom-kill: resolve stops the requests sent from this machine, and nothing is left running" {
  inject_without_generator
  [ "$status" -eq 0 ]
  wait_for_call "get --raw"
  pid="$(cat "$LAB_STATE_DIR/incident-load/oom-kill.pid")"
  kill -0 "$pid"
  resolve oom-kill
  [ "$status" -eq 0 ]
  [ ! -e "$LAB_STATE_DIR/incident-load/oom-kill.run" ]
  [ ! -e "$LAB_STATE_DIR/incident-load/oom-kill.pid" ]
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do /bin/sleep 0.1; i=$((i + 1)); done
  ! kill -0 "$pid" 2>/dev/null
}

@test "oom-kill: resolve with no load running is not an error" {
  resolve oom-kill
  [ "$status" -eq 0 ]
}

@test "oom-kill: a second inject replaces the requests instead of doubling them" {
  inject_without_generator
  first="$(cat "$LAB_STATE_DIR/incident-load/oom-kill.run")"
  RECORD_original_limit=256Mi RECORD_fault_limit=15Mi MEM_LIMIT=512Mi inject_without_generator
  [ "$status" -eq 0 ]
  [ "$(cat "$LAB_STATE_DIR/incident-load/oom-kill.run")" != "$first" ]
}

# ── Stale bookkeeping from earlier drills ─────────────────────────────────────

# `kubectl rollout undo` copies an old ReplicaSet's annotations back onto the
# Deployment, so marks from any earlier fault can reappear while no fault is
# active. Every resolve removes all of them, and only them.
@test "resolve removes every labfault annotation from the Deployment and its ReplicaSets" {
  export DEPLOY_ANNOTATIONS="$(printf 'labfault-other-fault\nlabfault-oom-kill-original-limit\nowner-team\n')"
  export RS_ANNOTATIONS="$(printf 'labfault-other-fault\ndeployment.kubernetes.io/revision\n')"
  while IFS='|' read -r fault _; do
    [ "$fault" != noisy-neighbor ] || continue
    reset_calls
    resolve "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    assert_called kubectl "annotate deploy cart labfault-other-fault- labfault-oom-kill-original-limit-" || { echo "$fault"; return 1; }
    assert_called kubectl "annotate replicaset.apps/cart-old labfault-other-fault-" || { echo "$fault"; return 1; }
    refute_called kubectl "owner-team-" || { echo "$fault"; return 1; }
    refute_called kubectl "revision-" || { echo "$fault"; return 1; }
    refute_called kubectl "annotate replicaset.apps/other-old" || { echo "$fault"; return 1; }
  done < <(faults)
}

@test "resolve on a Deployment with no labfault annotations annotates nothing" {
  export DEPLOY_ANNOTATIONS="owner-team"
  export RS_ANNOTATIONS="deployment.kubernetes.io/revision"
  resolve oom-kill
  [ "$status" -eq 0 ]
  refute_called kubectl "annotate"
}

# ── network-blackhole ─────────────────────────────────────────────────────────

deny_all='["Ingress"]|'
opened='["Ingress"]|[{"from":[{"namespaceSelector":{}}]}]'

@test "network-blackhole: inject applies an unlabelled deny-all under the documented name and turns connections over" {
  inject network-blackhole
  [ "$status" -eq 0 ]
  grep -q 'kind: NetworkPolicy' "$STUB_DIR/applied.yaml"
  grep -q 'name: default-deny-ingress' "$STUB_DIR/applied.yaml"
  grep -q 'namespace: shop' "$STUB_DIR/applied.yaml"
  ! grep -q 'labels:' "$STUB_DIR/applied.yaml"
  ! grep -q 'TARGET_' "$STUB_DIR/applied.yaml"
  assert_called kubectl "--from-literal=policy=default-deny-ingress"
  assert_called kubectl "-n shop rollout restart deploy/cart"
}

# The lab's traffic generator calls the workload's Service directly, so its
# requests never reach the ingress: the page has to fire on what k6 sees too.
@test "network-blackhole: the page fires on the load generator's failures as well as the ingress's" {
  inject network-blackhole
  [ "$status" -eq 0 ]
  rule="$STUB_DIR/applied-monitoring.yaml"
  grep -q 'alert: LabFaultIngressErrors' "$rule"
  grep -qF 'traefik_service_requests_total{service=~"shop-cart-.*",code=~"5.."}' "$rule"
  grep -qF 'k6_http_reqs_total{url=~"https?://cart\\..*",expected_response="false"}' "$rule"
  ! grep -q 'TARGET_' "$rule"
}

@test "network-blackhole: a second inject changes nothing" {
  BLACKHOLE_POLICY="$deny_all" inject network-blackhole
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "rollout restart"
}

@test "network-blackhole: inject refuses to overwrite a policy of that name it did not create" {
  BLACKHOLE_POLICY="$opened" inject network-blackhole
  [ "$status" -ne 0 ]
  [[ "$output" == *"already exists in shop"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "rollout restart"
}

@test "network-blackhole: inject re-arms over its own policy after the learner opened it" {
  BLACKHOLE_POLICY="$opened" RECORD_policy=default-deny-ingress inject network-blackhole
  [ "$status" -eq 0 ]
  grep -q 'name: default-deny-ingress' "$STUB_DIR/applied.yaml"
}

@test "network-blackhole: resolve removes the policy it recorded, and is safe to run twice" {
  BLACKHOLE_POLICY="$deny_all" RECORD_policy=default-deny-ingress resolve network-blackhole
  [ "$status" -eq 0 ]
  assert_called kubectl "delete networkpolicy default-deny-ingress -n shop --ignore-not-found"
  resolve network-blackhole
  [ "$status" -eq 0 ]
}

@test "network-blackhole: resolve leaves a policy of that name it has no record of creating" {
  BLACKHOLE_POLICY="$deny_all" resolve network-blackhole
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving it in place"* ]] || false
  [[ "$output" == *"kubectl -n shop delete networkpolicy default-deny-ingress"* ]] || false
  refute_called kubectl "delete networkpolicy default-deny-ingress"
}

@test "network-blackhole: resolve also removes the policy under the name older labs carry" {
  resolve network-blackhole
  assert_called kubectl "delete networkpolicy labfault-network-blackhole -n shop --ignore-not-found"
}

# ── Participants of a team server ─────────────────────────────────────────────

# Each fault worked on outside the app's namespace, where, and with what role.
participant_grants() {
  cat <<'EOF'
noisy-neighbor|labfault-batch|lab-participant-app
rbac-forbidden-serviceaccount|ops|lab-participant-app
webhook-cert-expired|pod-policy|lab-participant-app
postgres-too-many-clients|postgres|lab-participant-database
EOF
}

# inject_target <fault> - inject with the namespace the engine passes.
inject_target() {
  if [ "$1" = noisy-neighbor ]; then
    TARGET_NAMESPACE=labfault-batch TARGET_WORKLOAD=report-batch inject "$1"
  else
    inject "$1"
  fi
}

@test "a fault fixed outside the app's namespace gives participants access there" {
  while IFS='|' read -r fault namespace role; do
    reset_calls
    PARTICIPANTS=yes inject_target "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    assert_called kubectl "-n $namespace create rolebinding lab-participants --clusterrole=$role --group=system:serviceaccounts:lab-participants" ||
      { echo "$fault"; return 1; }
    assert_called kubectl "-n $namespace apply -f -" || { echo "$fault"; return 1; }
  done < <(participant_grants)
}

@test "a lab with no participants gets no grant" {
  while IFS='|' read -r fault _; do
    inject_target "$fault"
    refute_called kubectl "rolebinding lab-participants" || { echo "$fault"; return 1; }
  done < <(participant_grants)
}

@test "a grant that fails does not fail the inject or name the fault" {
  while IFS='|' read -r fault namespace _; do
    PARTICIPANTS=yes FAIL_ON="-n $namespace apply -f -" inject_target "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    [[ "$output" == *"Note: participants could not be given access"* ]] || { echo "$fault: $output"; return 1; }
    [[ "$output" != *labfault* ]] || { echo "$fault: $output"; return 1; }
  done < <(participant_grants)
}

@test "postgres-too-many-clients: resolve takes the participants' access to the database away" {
  PARTICIPANTS=yes resolve postgres-too-many-clients
  assert_success
  assert_called kubectl "-n postgres delete rolebinding lab-participants --ignore-not-found"
}

# ── noisy-neighbor ────────────────────────────────────────────────────────────

neighbor() {
  export TARGET_NAMESPACE=labfault-batch TARGET_WORKLOAD=report-batch
}

@test "noisy-neighbor: inject pins one burner per core to the victim's node" {
  neighbor
  inject noisy-neighbor
  [ "$status" -eq 0 ]
  grep -q 'values: \["node-1"\]' "$STUB_DIR/applied.yaml"
  grep -q 'replicas: 4' "$STUB_DIR/applied.yaml"
  grep -q 'namespace: labfault-batch' "$STUB_DIR/applied.yaml"
  ! grep -q 'BURNER_\|TARGET_' "$STUB_DIR/applied.yaml"
}

@test "noisy-neighbor: inject caps the burners at six and never runs fewer than two" {
  neighbor
  NODE_CPU=16 inject noisy-neighbor
  grep -q 'replicas: 6' "$STUB_DIR/applied.yaml"
  : >"$STUB_DIR/applied.yaml"
  NODE_CPU=1000m inject noisy-neighbor
  grep -q 'replicas: 2' "$STUB_DIR/applied.yaml"
}

@test "noisy-neighbor: inject refuses when the victim app is not running" {
  neighbor
  VICTIM_PODS="" inject noisy-neighbor
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app deploy cart"* ]] || false
  refute_called kubectl "apply"
}

@test "noisy-neighbor: resolve deletes the batch namespace without waiting" {
  neighbor
  resolve noisy-neighbor
  [ "$status" -eq 0 ]
  assert_called kubectl "delete namespace labfault-batch --ignore-not-found --wait=false"
}

# ── pending-unschedulable ─────────────────────────────────────────────────────

@test "pending-unschedulable: inject asks for a core more than the largest node and records the originals" {
  inject pending-unschedulable
  [ "$status" -eq 0 ]
  assert_called kubectl '"replicas":4,"template":'
  assert_called kubectl '"name":"app","resources":{"requests":{"cpu":"5"},"limits":{"cpu":"5"}}}'
  assert_called kubectl "--from-literal=original-replicas=1 --from-literal=original-request=50m --from-literal=original-limit=200m --from-literal=fault-request=5 --from-literal=launch-replicas=4"
}

@test "pending-unschedulable: inject scales and resizes in one change" {
  REPLICAS=3 inject pending-unschedulable
  [ "$status" -eq 0 ]
  refute_called kubectl "scale deploy"
  refute_called kubectl "set resources"
  assert_call_count kubectl 1 "patch"
}

@test "pending-unschedulable: inject adds two replicas to a workload already at the launch size" {
  REPLICAS=4 inject pending-unschedulable
  [ "$status" -eq 0 ]
  assert_called kubectl '"replicas":6,'
}

@test "pending-unschedulable: inject sets no limit on a workload that had none" {
  CPU_LIMIT="" inject pending-unschedulable
  assert_called kubectl '"resources":{"requests":{"cpu":"5"}}}'
  assert_called kubectl "--from-literal=original-limit=none"
}

@test "pending-unschedulable: inject sizes the request from the largest node" {
  NODE_ALLOCATABLE="2 16 7500m " inject pending-unschedulable
  assert_called kubectl '"requests":{"cpu":"17"}'
}

@test "pending-unschedulable: inject refuses a workload an autoscaler scales" {
  HPA_TARGET=cart inject pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"HorizontalPodAutoscaler manages shop/cart"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "pending-unschedulable: inject fails with a reason when the nodes cannot be read" {
  NODE_ALLOCATABLE="" inject pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read the nodes' allocatable CPU"* ]] || false
  refute_called kubectl "patch"
}

@test "pending-unschedulable: inject refuses when the cluster answers but the workload is missing" {
  REPLICAS="" inject pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"deployment shop/cart not found"* ]] || false
  refute_called kubectl "patch"
}

@test "pending-unschedulable: inject refuses a workload that already asks for more CPU than any node has" {
  CPU_REQUEST=4500m inject pending-unschedulable
  [ "$status" -ne 0 ]
  [[ "$output" == *"already requests 4500m CPU"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "pending-unschedulable: a second inject changes nothing" {
  RECORD_fault_request=5 CPU_REQUEST=5 inject pending-unschedulable
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "pending-unschedulable: resolve puts back the request, limit and replica count" {
  RECORD_original_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    RECORD_fault_request=5 RECORD_launch_replicas=4 CPU_REQUEST=5 CPU_LIMIT=5 REPLICAS=4 \
    resolve pending-unschedulable
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --requests=cpu=50m --limits=cpu=200m"
  assert_called kubectl "scale deploy/cart --replicas=1"
}

@test "pending-unschedulable: resolve removes CPU settings the workload never had" {
  RECORD_original_replicas=1 RECORD_original_request=none RECORD_original_limit=none \
    RECORD_fault_request=5 RECORD_launch_replicas=4 CPU_REQUEST=5 CPU_LIMIT="" REPLICAS=4 \
    resolve pending-unschedulable
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/resources/requests/cpu"'
  refute_called kubectl "set resources"
}

@test "pending-unschedulable: resolve after a hand fix keeps the learner's request and scale" {
  RECORD_original_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    RECORD_fault_request=5 RECORD_launch_replicas=4 CPU_REQUEST=100m CPU_LIMIT=500m REPLICAS=4 \
    resolve pending-unschedulable
  [ "$status" -eq 0 ]
  [[ "$output" == *"already fixed"* ]] || false
  refute_called kubectl "set resources"
  refute_called kubectl "scale deploy"
  assert_called kubectl "delete configmap labfault-pending-unschedulable"
}

@test "pending-unschedulable: resolve after a half fix puts back only the limit the fault raised" {
  RECORD_original_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    RECORD_fault_request=5 RECORD_launch_replicas=4 CPU_REQUEST=100m CPU_LIMIT=5 REPLICAS=4 \
    resolve pending-unschedulable
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --limits=cpu=200m"
  refute_called kubectl "--requests"
  refute_called kubectl "scale deploy"
}

@test "pending-unschedulable: resolve after a half fix that still does not schedule puts back the originals" {
  RECORD_original_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    RECORD_fault_request=5 RECORD_launch_replicas=4 CPU_REQUEST=4500m CPU_LIMIT=5 REPLICAS=4 \
    UNSCHEDULED_PODS=pod/cart-new-1 resolve pending-unschedulable
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --requests=cpu=50m --limits=cpu=200m"
  assert_called kubectl "scale deploy/cart --replicas=1"
}

@test "pending-unschedulable: resolve with no record changes nothing and says how to fix it" {
  CPU_REQUEST=5 resolve pending-unschedulable
  [ "$status" -eq 0 ]
  [[ "$output" == *"set resources deploy/cart --requests=cpu=<value>"* ]] || false
  refute_called kubectl "set resources"
  refute_called kubectl "scale deploy"
}

# ── liveness-probe-kill ───────────────────────────────────────────────────────

@test "liveness-probe-kill: inject renames the probe path and records the original probe" {
  inject liveness-probe-kill
  [ "$status" -eq 0 ]
  assert_called kubectl '"path":"/spec/template/spec/containers/0/livenessProbe/httpGet/path","value":"/healthz"'
  assert_called kubectl "--from-literal=original-path=/health"
  assert_called kubectl '--from-literal=original-probe={"httpGet":{"path":"/health","port":"http"}}'
}

@test "liveness-probe-kill: inject starts traffic at the workload's Service" {
  inject liveness-probe-kill
  assert_called kubectl "delete job traffic-k6"
  grep -q 'http://cart.shop.svc.cluster.local:8080/' "$STUB_DIR/applied.yaml"
}

@test "liveness-probe-kill: inject refuses a workload with no HTTP liveness probe" {
  LIVENESS_PATH="" inject liveness-probe-kill
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no HTTP liveness probe"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "liveness-probe-kill: a second inject changes nothing" {
  LIVENESS_PATH=/healthz inject liveness-probe-kill
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "liveness-probe-kill: resolve puts back the recorded path while the probe fails" {
  RECORD_original_path=/health LIVENESS_PATH=/healthz POD_GET=fail resolve liveness-probe-kill
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/path","value":"/health"'
}

@test "liveness-probe-kill: resolve after a half fix to a path that still fails puts back the original" {
  RECORD_original_path=/health LIVENESS_PATH=/healthy POD_GET=fail resolve liveness-probe-kill
  [ "$status" -eq 0 ]
  assert_called kubectl '"value":"/health"'
}

@test "liveness-probe-kill: resolve leaves a path the learner chose that the app answers" {
  RECORD_original_path=/health LIVENESS_PATH=/ready resolve liveness-probe-kill
  [ "$status" -eq 0 ]
  [[ "$output" == *"already fixed"* ]] || false
  refute_called kubectl "patch"
  assert_called kubectl "delete configmap labfault-liveness-probe-kill"
}

@test "liveness-probe-kill: resolve puts back a probe the learner deleted" {
  RECORD_original_path=/health RECORD_original_probe='{"httpGet":{"path":"/health","port":"http"}}' \
    LIVENESS_PROBE="" LIVENESS_PATH="" resolve liveness-probe-kill
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"add","path":"/spec/template/spec/containers/0/livenessProbe","value":{"httpGet":{"path":"/health","port":"http"}}'
}

@test "liveness-probe-kill: resolve with no record changes nothing and says how to fix it" {
  LIVENESS_PATH=/healthz POD_GET=fail resolve liveness-probe-kill
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record of the original probe path"* ]] || false
  refute_called kubectl "patch"
}

@test "liveness-probe-kill: resolve stops the traffic inject started" {
  resolve liveness-probe-kill
  assert_called kubectl "delete job traffic-k6"
}

# ── probe-misconfigured ───────────────────────────────────────────────────────

@test "probe-misconfigured: inject renames the probe path and records the original probe" {
  inject probe-misconfigured
  [ "$status" -eq 0 ]
  assert_called kubectl '"path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/healthz"'
  assert_called kubectl "--from-literal=original-path=/ready"
  assert_called kubectl '--from-literal=original-probe={"httpGet":{"path":"/ready","port":"http"}}'
}

@test "probe-misconfigured: inject retires this Deployment's older ReplicaSets only" {
  inject probe-misconfigured
  assert_called kubectl "scale rs cart-old --replicas=0"
  refute_called kubectl "scale rs cart-new"
  refute_called kubectl "scale rs other-old"
}

@test "probe-misconfigured: inject refuses a workload with no HTTP readiness probe" {
  READINESS_PATH="" inject probe-misconfigured
  [ "$status" -ne 0 ]
  [[ "$output" == *"has no HTTP readiness probe"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "probe-misconfigured: a second inject changes nothing" {
  READINESS_PATH=/healthz inject probe-misconfigured
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "probe-misconfigured: resolve puts back the recorded path while the probe fails" {
  RECORD_original_path=/ready READINESS_PATH=/healthz POD_GET=fail resolve probe-misconfigured
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/ready"'
}

@test "probe-misconfigured: resolve after a half fix to a path that still fails puts back the original" {
  RECORD_original_path=/ready READINESS_PATH=/readyz POD_GET=fail resolve probe-misconfigured
  [ "$status" -eq 0 ]
  assert_called kubectl '"value":"/ready"'
}

@test "probe-misconfigured: resolve leaves a path the learner chose that the app answers" {
  RECORD_original_path=/ready READINESS_PATH=/health resolve probe-misconfigured
  [ "$status" -eq 0 ]
  [[ "$output" == *"already fixed"* ]] || false
  refute_called kubectl "patch"
  assert_called kubectl "delete configmap labfault-probe-misconfigured"
}

@test "probe-misconfigured: resolve puts back a probe the learner deleted" {
  RECORD_original_path=/ready RECORD_original_probe='{"httpGet":{"path":"/ready","port":"http"}}' \
    READINESS_PROBE="" READINESS_PATH="" resolve probe-misconfigured
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"add","path":"/spec/template/spec/containers/0/readinessProbe","value":{"httpGet":{"path":"/ready","port":"http"}}'
}

@test "probe-misconfigured: resolve with no record changes nothing and says how to fix it" {
  READINESS_PATH=/healthz POD_GET=fail resolve probe-misconfigured
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record of the original probe path"* ]] || false
  refute_called kubectl "patch"
}

# ── missing-secret-key ────────────────────────────────────────────────────────

@test "missing-secret-key: inject renames the key the workload reads and replaces its pods" {
  inject missing-secret-key
  [ "$status" -eq 0 ]
  assert_called kubectl '-n shop patch secret cart-secret --type=json -p'
  assert_called kubectl '{"op":"add","path":"/data/API_TOKEN","value":"dG9rZW4="},{"op":"remove","path":"/data/api-token"}'
  assert_called kubectl "--from-literal=env=API_TOKEN --from-literal=secret=cart-secret --from-literal=original-key=api-token --from-literal=new-key=API_TOKEN"
  patched="$(line_of "patch secret cart-secret")"
  deleted="$(line_of "delete pod -l app.kubernetes.io/name=cart --wait=false")"
  [ -n "$deleted" ]
  [ "$patched" -lt "$deleted" ]
}

@test "missing-secret-key: inject gives an already variable-style key a new name" {
  ENV_REFS="TOKEN|cart-secret|TOKEN" SECRET_KEYS=TOKEN inject missing-secret-key
  assert_called kubectl '"path":"/data/TOKEN_V2"'
}

@test "missing-secret-key: inject refuses a workload that reads no Secret key" {
  ENV_REFS="PORT||" inject missing-secret-key
  [ "$status" -ne 0 ]
  [[ "$output" == *"reads no environment variable from a Secret key"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "delete pod"
}

@test "missing-secret-key: a second inject changes nothing" {
  RECORD_new_key=API_TOKEN SECRET_KEYS=API_TOKEN inject missing-secret-key
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "delete pod"
}

record_rotation() {
  export RECORD_env=API_TOKEN RECORD_secret=cart-secret RECORD_original_key=api-token RECORD_new_key=API_TOKEN
}

@test "missing-secret-key: resolve renames the key back and restores the reference" {
  record_rotation
  SECRET_KEYS=API_TOKEN resolve missing-secret-key
  [ "$status" -eq 0 ]
  assert_called kubectl '{"op":"add","path":"/data/api-token","value":"dG9rZW4="},{"op":"remove","path":"/data/API_TOKEN"}'
  assert_called kubectl '"secretKeyRef":{"name":"cart-secret","key":"api-token","optional":null}'
}

@test "missing-secret-key: resolve after the reference was pointed at the new key leaves both alone" {
  record_rotation
  ENV_REFS="API_TOKEN|cart-secret|API_TOKEN" SECRET_KEYS=API_TOKEN resolve missing-secret-key
  [ "$status" -eq 0 ]
  [[ "$output" == *"already fixed"* ]] || false
  refute_called kubectl "patch"
  assert_called kubectl "delete configmap labfault-missing-secret-key"
}

@test "missing-secret-key: resolve after the key was put back leaves the Secret alone" {
  record_rotation
  SECRET_KEYS="$(printf 'api-token\nAPI_TOKEN')" resolve missing-secret-key
  [ "$status" -eq 0 ]
  [[ "$output" == *"already fixed"* ]] || false
  refute_called kubectl "patch"
}

@test "missing-secret-key: resolve puts back a variable the learner removed" {
  record_rotation
  ENV_REFS="PORT||" SECRET_KEYS=API_TOKEN resolve missing-secret-key
  [ "$status" -eq 0 ]
  assert_called kubectl '"env":[{"name":"API_TOKEN","value":null,"valueFrom":{"secretKeyRef":{"name":"cart-secret","key":"api-token"'
}

@test "missing-secret-key: resolve with no key to restore from says to re-apply the chart" {
  record_rotation
  SECRET_KEYS=other resolve missing-secret-key
  [ "$status" -eq 0 ]
  [[ "$output" == *"labctl app deploy cart"* ]] || false
  refute_called kubectl "patch secret"
}

@test "missing-secret-key: resolve with no record changes nothing and says how to look" {
  SECRET_KEYS=API_TOKEN resolve missing-secret-key
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record of the rotated Secret key"* ]] || false
  refute_called kubectl "patch"
}

# ── hpa-not-scaling ───────────────────────────────────────────────────────────

@test "hpa-not-scaling: inject removes the CPU request and limit in one release and adds the autoscaler after it" {
  TOP_CPU=40m REPLICAS=2 inject hpa-not-scaling
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  assert_call_count kubectl 1 "patch deploy cart"
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/resources/requests/cpu"},{"op":"remove","path":"/spec/template/spec/containers/0/resources/limits/cpu"'
  assert_called kubectl "--from-literal=original-request=50m --from-literal=original-limit=200m"
  assert_called kubectl "--from-literal=min-replicas=2"
  assert_called kubectl "--from-literal=original-limit=200m --from-literal=demand-millicores=40"
  [ "$(line_of "demand-millicores=40")" -lt "$(line_of "patch deploy cart")" ]
  [ "$(line_of "patch deploy cart")" -lt "$(line_of "-n shop apply -f -")" ]
  grep -q '^kind: HorizontalPodAutoscaler' "$STUB_DIR/applied.yaml"
  grep -q '^  minReplicas: 2$' "$STUB_DIR/applied.yaml"
  grep -q '^  maxReplicas: 6$' "$STUB_DIR/applied.yaml"
}

@test "hpa-not-scaling: inject aims the autoscaler at half of what a pod uses under the load it starts" {
  # CPU under load | container settings | target
  while IFS=';' read -r top settings want; do
    : >"$STUB_DIR/applied.yaml"
    TOP_CPU="$top" CPU_SETTINGS="$settings" inject hpa-not-scaling
    [ "$status" -eq 0 ] || { echo "$top: $output"; return 1; }
    grep -q "averageUtilization: $want\$" "$STUB_DIR/applied.yaml" || { echo "$top $settings"; cat "$STUB_DIR/applied.yaml"; return 1; }
  done <<'TABLE'
40m;app|50m|200m;40
40m;app||200m;10
190m;app|50m|200m;80
TABLE
  assert_called kubectl "create configmap traffic-profile"
}

@test "hpa-not-scaling: inject removes only the setting the workload has" {
  CPU_SETTINGS="app|50m|" inject hpa-not-scaling
  [ "$status" -eq 0 ]
  assert_called kubectl "resources/requests/cpu"
  refute_called kubectl "resources/limits/cpu"
  assert_called kubectl "--from-literal=original-limit=none"
}

@test "hpa-not-scaling: inject refuses a lab the fault cannot run on, and changes nothing" {
  # variable=value | what the message says
  while IFS=';' read -r state want; do
    reset_calls
    export "${state?}"
    inject hpa-not-scaling
    unset "${state%%=*}"
    [ "$status" -ne 0 ] || { echo "$state was accepted"; return 1; }
    [[ "$output" == *"$want"* ]] || { echo "$state: $output"; return 1; }
    refute_called kubectl "patch deploy"
    refute_called kubectl "create configmap"
  done <<'TABLE'
METRICS_API=False;no working metrics API
METRICS_API=;no working metrics API
HPA_TARGET=cart;already has a HorizontalPodAutoscaler
CPU_SETTINGS=app||;container app of shop/cart sets no CPU request
CPU_SETTINGS=;deployment shop/cart not found
TABLE
  CPU_SETTINGS="$(printf 'app|50m|200m\nproxy||')" inject hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"container proxy of shop/cart sets no CPU request"* ]] || false
}

@test "hpa-not-scaling: inject undoes itself when the load is too small to scale on" {
  RECORD_autoscaler="" TOP_CPU=2m inject hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"too little for an autoscaler"* ]] || false
  refute_called kubectl "patch deploy"
  assert_called kubectl "delete configmap labfault-hpa-not-scaling"
}

@test "hpa-not-scaling: inject returns once the autoscaler says the request is missing" {
  FAULT_WAIT_SECONDS=2 HPA_MESSAGE="failed to get cpu utilization: missing request for cpu in container app of Pod cart-abc" \
    inject hpa-not-scaling
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "hpa-not-scaling: inject undoes itself when the symptom never shows" {
  FAULT_WAIT_SECONDS=1 HPA_MESSAGE="the HPA was able to successfully calculate a replica count" inject hpa-not-scaling
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not show the symptom"* ]] || false
  assert_called kubectl "delete configmap labfault-hpa-not-scaling"
}

@test "hpa-not-scaling: a second inject changes nothing" {
  RECORD_autoscaler=cart CPU_SETTINGS="app||" inject hpa-not-scaling
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "apply"
  refute_called kubectl "create configmap"
}

@test "hpa-not-scaling: inject keeps an earlier run's record when that run cannot be undone" {
  # The request is there, so the earlier run is half undone. Recording again
  # would save its numbers as the originals.
  RECORD_autoscaler=cart RECORD_min_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    CPU_SETTINGS="app|2|2" CPU_REQUEST=2 CPU_LIMIT=2 FAIL_ON="set resources" inject hpa-not-scaling
  [ "$status" -ne 0 ] || { echo "injected over the record: $output"; return 1; }
  [[ "$output" == *"could not be undone"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"hpa-not-scaling"* ]] || false
  refute_called kubectl "create configmap"
  refute_called kubectl "patch deploy"
}

@test "hpa-not-scaling: inject says so when its own undo fails" {
  RECORD_autoscaler="" inject_with_failing_undo
  [ "$status" -ne 0 ]
  [[ "$output" == *"The undo did not finish"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"hpa-not-scaling"* ]] || false
}

# A load too small to scale on makes inject run its resolve.sh, which fails here.
inject_with_failing_undo() {
  cp -R "$ROOT/incidents" "$BATS_TEST_TMPDIR/incidents"
  mkdir -p "$BATS_TEST_TMPDIR/src/services"
  cp -R "$ROOT/src/services/traffic" "$BATS_TEST_TMPDIR/src/services/traffic"
  printf '#!/usr/bin/env bash\nexit 1\n' >"$BATS_TEST_TMPDIR/incidents/hpa-not-scaling/resolve.sh"
  TOP_CPU=2m run bash "$BATS_TEST_TMPDIR/incidents/hpa-not-scaling/inject.sh"
}

@test "hpa-not-scaling: resolve keeps the record and says so when it cannot restore the lab" {
  export RECORD_autoscaler=cart RECORD_min_replicas=1 RECORD_original_request=50m REPLICAS=3 CPU_REQUEST=2 CPU_LIMIT=2
  # the call that fails | recorded limit
  while IFS='|' read -r broken limit; do
    export RECORD_original_limit="$limit"
    reset_calls
    FAIL_ON="$broken" resolve hpa-not-scaling
    [ "$status" -ne 0 ] || { echo "$broken: reported success: $output"; return 1; }
    [[ "$output" != *"Resolved."* ]] || { echo "$broken: $output"; return 1; }
    [[ "$output" == *"labctl incident resolve hpa-not-scaling"* ]] || { echo "$broken: $output"; return 1; }
    refute_called kubectl "delete configmap labfault-hpa-not-scaling"
    # The next run still has the record and finishes.
    resolve hpa-not-scaling
    [ "$status" -eq 0 ] || { echo "$broken, second run: $output"; return 1; }
    assert_called kubectl "delete configmap labfault-hpa-not-scaling"
  done <<'TABLE'
get deploy cart --ignore-not-found|200m
set resources deploy/cart|200m
patch deploy cart|none
delete hpa cart|200m
scale deploy/cart|200m
TABLE
}

@test "hpa-not-scaling: resolve finishes when the Deployment is gone" {
  RECORD_autoscaler=cart RECORD_min_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    DEPLOY_GONE=yes CPU_REQUEST="" CPU_LIMIT="" REPLICAS="" resolve hpa-not-scaling
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute_called kubectl "set resources"
  refute_called kubectl "scale deploy/cart"
  assert_called kubectl "-n shop delete hpa cart --ignore-not-found"
  assert_called kubectl "delete configmap labfault-hpa-not-scaling"
}

@test "hpa-not-scaling: resolve restores each recorded setting while the check fails" {
  export RECORD_autoscaler=cart RECORD_min_replicas=1
  # recorded request | recorded limit | request now | limit now | the call ("" for none)
  while IFS='|' read -r request limit now_request now_limit want; do
    reset_calls
    RECORD_original_request="$request" RECORD_original_limit="$limit" CPU_REQUEST="$now_request" CPU_LIMIT="$now_limit" \
      resolve hpa-not-scaling
    [ "$status" -eq 0 ] || { echo "$request/$limit: $output"; return 1; }
    if [ -n "$want" ]; then
      assert_called kubectl "$want" || { echo "$request/$limit from $now_request/$now_limit"; return 1; }
    else
      refute_called kubectl "set resources"
      refute_called kubectl "patch deploy"
    fi
  done <<'TABLE'
50m|200m|||set resources deploy/cart -c app --limits=cpu=200m --requests=cpu=50m
50m|none|||set resources deploy/cart -c app --requests=cpu=50m
50m|200m|2|2|set resources deploy/cart -c app --limits=cpu=200m --requests=cpu=50m
50m|none|50m|200m|"op":"remove","path":"/spec/template/spec/containers/0/resources/limits/cpu"
50m|200m|50m|200m|
TABLE
}

@test "hpa-not-scaling: resolve removes every autoscaler of the workload, and scales back to the recorded count" {
  RECORD_autoscaler=cart RECORD_min_replicas=1 REPLICAS=3 HPAS_LEFT="$(printf 'cart cart\ncart by-hand\nother other')" \
    resolve hpa-not-scaling
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete hpa cart --ignore-not-found"
  assert_called kubectl "-n shop delete hpa by-hand --ignore-not-found"
  refute_called kubectl "delete hpa other"
  assert_called kubectl "-n shop scale deploy/cart --replicas=1"
  assert_called kubectl "delete job traffic-k6"
}

@test "hpa-not-scaling: resolve keeps the numbers of a fix the check accepts" {
  cp -R "$ROOT/incidents" "$BATS_TEST_TMPDIR/incidents"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BATS_TEST_TMPDIR/incidents/hpa-not-scaling/checks/resolved.sh"
  RECORD_autoscaler=cart RECORD_min_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    CPU_REQUEST=60m CPU_LIMIT="" run bash "$BATS_TEST_TMPDIR/incidents/hpa-not-scaling/resolve.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already fixed"* ]] || false
  refute_called kubectl "set resources"
  assert_called kubectl "-n shop delete hpa cart --ignore-not-found"
}

@test "hpa-not-scaling: resolve puts the CPU settings back after a fix that needed none of them" {
  # A CPU target in millicores works without a request. The autoscaler goes with
  # the drill, so what the fault removed from the workload must come back.
  cp -R "$ROOT/incidents" "$BATS_TEST_TMPDIR/incidents"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BATS_TEST_TMPDIR/incidents/hpa-not-scaling/checks/resolved.sh"
  RECORD_autoscaler=cart RECORD_min_replicas=1 RECORD_original_request=50m RECORD_original_limit=200m \
    CPU_REQUEST="" CPU_LIMIT="" run bash "$BATS_TEST_TMPDIR/incidents/hpa-not-scaling/resolve.sh"
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart -c app --limits=cpu=200m --requests=cpu=50m"
}

@test "hpa-not-scaling: resolve with no record leaves the workload and its autoscaler alone and says how to go back" {
  resolve hpa-not-scaling
  [ "$status" -eq 0 ]
  [[ "$output" == *"rollout undo deploy/cart"* ]] || false
  refute_called kubectl "delete hpa"
  refute_called kubectl "set resources"
  refute_called kubectl "scale "
}

# ── cpu-throttling ────────────────────────────────────────────────────────────

@test "cpu-throttling: inject sets the limit to a third of the measured demand and records it" {
  TOP_CPU=45m inject cpu-throttling
  [ "$status" -eq 0 ]
  assert_called kubectl "set resources deploy/cart --limits=cpu=15m --requests=cpu=15m"
  assert_called kubectl "--from-literal=original-request=50m --from-literal=original-limit=200m --from-literal=demand-millicores=45 --from-literal=fault-limit=15m"
}

@test "cpu-throttling: inject measures under the steady load it starts" {
  TOP_CPU=45m inject cpu-throttling
  measured="$(line_of "top pod -n shop -l app.kubernetes.io/name=cart")"
  changed="$(line_of "set resources deploy/cart")"
  traffic="$(line_of "delete job traffic-k6")"
  [ -n "$traffic" ] && [ -n "$measured" ]
  [ "$traffic" -lt "$measured" ]
  [ "$measured" -lt "$changed" ]
}

@test "cpu-throttling: inject samples until the reading has changed three times under the load" {
  TOP_SEQ="1m 1m 8m 8m 28m 28m 36m 36m 40m" inject cpu-throttling
  [ "$status" -eq 0 ]
  assert_call_count kubectl 7 "top pod"
  assert_called kubectl "--from-literal=demand-millicores=36"
  assert_called kubectl "--limits=cpu=12m"
}

@test "cpu-throttling: inject stops sampling after 25 tries when the reading never moves" {
  TOP_CPU=30m inject cpu-throttling
  assert_call_count kubectl 26 "top pod"
}

@test "cpu-throttling: inject keeps a request already below the new limit" {
  TOP_CPU=60m CPU_REQUEST=5m inject cpu-throttling
  assert_called kubectl "set resources deploy/cart --limits=cpu=20m --requests=cpu=5m"
}

@test "cpu-throttling: inject never sets a limit below what the kernel enforces" {
  TOP_CPU=12m inject cpu-throttling
  assert_called kubectl "--limits=cpu=10m"
}

@test "cpu-throttling: inject sizes for go-api at 60 rps when there are no metrics" {
  TOP_CPU="" inject cpu-throttling
  assert_called kubectl "--from-literal=demand-millicores=40"
  assert_called kubectl "--limits=cpu=13m"
}

@test "cpu-throttling: a second inject changes nothing" {
  RECORD_fault_limit=15m CPU_LIMIT=15m inject cpu-throttling
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set resources"
  refute_called kubectl "delete job traffic-k6"
}

throttle_record() {
  export RECORD_original_request=50m RECORD_original_limit=200m RECORD_demand_millicores=45 RECORD_fault_limit=15m
}

@test "cpu-throttling: resolve puts back the original CPU settings while the limit is too low" {
  throttle_record
  while read -r limit; do
    reset_calls
    CPU_LIMIT="$limit" resolve cpu-throttling
    [ "$status" -eq 0 ] || { echo "limit=$limit: $output"; return 1; }
    assert_called kubectl "set resources deploy/cart --limits=cpu=200m --requests=cpu=50m" || { echo "limit=$limit"; return 1; }
  done <<'LIMITS'
15m
40m
LIMITS
}

@test "cpu-throttling: resolve after a hand fix keeps the learner's limit" {
  throttle_record
  while read -r limit; do
    reset_calls
    CPU_LIMIT="$limit" resolve cpu-throttling
    [[ "$output" == *"already fixed"* ]] || { echo "limit=$limit: $output"; return 1; }
    refute_called kubectl "set resources" || { echo "limit=$limit"; return 1; }
  done <<'LIMITS'
100m
1
LIMITS
  CPU_LIMIT="" resolve cpu-throttling
  [[ "$output" == *"already fixed"* ]] || false
}

@test "cpu-throttling: resolve removes CPU settings the workload never had" {
  throttle_record
  RECORD_original_request=none RECORD_original_limit=none CPU_LIMIT=15m resolve cpu-throttling
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/resources/limits/cpu"'
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/resources/requests/cpu"'
  refute_called kubectl "set resources"
}

@test "cpu-throttling: resolve with no record changes nothing and says how to fix it" {
  CPU_LIMIT=15m resolve cpu-throttling
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record of the original CPU settings"* ]] || false
  refute_called kubectl "set resources"
}

@test "cpu-throttling: resolve stops the traffic inject started" {
  resolve cpu-throttling
  assert_called kubectl "delete job traffic-k6"
}

# ── dns-egress-blocked ────────────────────────────────────────────────────────

no_dns='[{"ports":[{"port":8080,"protocol":"TCP"}],"to":[{"namespaceSelector":{}}]}]'
with_dns='[{"ports":[{"port":8080,"protocol":"TCP"}]},{"ports":[{"port":53,"protocol":"UDP"}]}]'
upstream=http://echo-server.echo-server.svc.cluster.local:8080/

@test "dns-egress-blocked: inject denies egress but the upstream's port, and points the app at it" {
  inject dns-egress-blocked
  [ "$status" -eq 0 ]
  grep -q 'name: default-deny-egress' "$STUB_DIR/applied.yaml"
  grep -q 'namespace: shop' "$STUB_DIR/applied.yaml"
  grep -q 'kubernetes.io/metadata.name: echo-server' "$STUB_DIR/applied.yaml"
  grep -q 'port: 8080' "$STUB_DIR/applied.yaml"
  ! grep -q -e 'port: 53' -e 'labels:' -e 'UPSTREAM_' -e 'TARGET_' "$STUB_DIR/applied.yaml"
  assert_called kubectl "set env deploy/cart UPSTREAM_URL=$upstream"
  assert_called kubectl "--from-literal=policy=default-deny-egress --from-literal=original-upstream=none --from-literal=upstream=$upstream"
}

@test "dns-egress-blocked: inject keeps an upstream the app already calls and turns its pods over" {
  UPSTREAM_NOW=http://payments.shop.svc:9000/ inject dns-egress-blocked
  [ "$status" -eq 0 ]
  refute_called kubectl "set env"
  assert_called kubectl "-n shop rollout restart deploy/cart"
  assert_called kubectl "--from-literal=original-upstream=http://payments.shop.svc:9000/ --from-literal=upstream=http://payments.shop.svc:9000/"
}

@test "dns-egress-blocked: inject undoes itself when the app does not report an upstream" {
  RECORD_policy=default-deny-egress RECORD_original_upstream=none READY_BODY='{"status":"ready"}' inject dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not call an upstream"* ]] || false
  [[ "$output" == *"labctl app build cart && labctl app deploy cart"* ]] || false
  assert_called kubectl "delete networkpolicy default-deny-egress -n shop --ignore-not-found"
  assert_called kubectl "delete configmap labfault-dns-egress-blocked"
}

@test "dns-egress-blocked: inject asks a new pod, not one still terminating after the rollout" {
  RUNNING_PODS="cart-old 2026-10-29T10:29:20Z
cart-abc " inject dns-egress-blocked
  [ "$status" -eq 0 ]
  [[ "$output" != *"predates UPSTREAM_URL"* ]] || false
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/cart-abc:8080/proxy/ready"
}

@test "dns-egress-blocked: a second inject changes nothing" {
  EGRESS_POLICY="$no_dns" inject dns-egress-blocked
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply -n shop"
  refute_called kubectl "set env"
}

@test "dns-egress-blocked: inject refuses to overwrite a working policy of that name it did not create" {
  EGRESS_POLICY="$with_dns" inject dns-egress-blocked
  [ "$status" -ne 0 ]
  [[ "$output" == *"already exists in shop"* ]] || false
  refute_called kubectl "apply -n shop"
}

@test "dns-egress-blocked: resolve removes the recorded policy and the upstream it set" {
  RECORD_policy=default-deny-egress RECORD_original_upstream=none resolve dns-egress-blocked
  [ "$status" -eq 0 ]
  assert_called kubectl "delete networkpolicy default-deny-egress -n shop --ignore-not-found"
  assert_called kubectl "delete networkpolicy allow-dns -n shop --ignore-not-found"
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL-"
}

@test "dns-egress-blocked: resolve puts back the upstream the app had" {
  RECORD_policy=default-deny-egress RECORD_original_upstream=http://payments.shop.svc:9000/ resolve dns-egress-blocked
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL=http://payments.shop.svc:9000/"
}

@test "dns-egress-blocked: resolve leaves a policy of that name it has no record of creating" {
  EGRESS_POLICY="$no_dns" resolve dns-egress-blocked
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving it in place"* ]] || false
  refute_called kubectl "delete networkpolicy"
  refute_called kubectl "set env"
}

@test "dns-egress-blocked: resolve stops the traffic inject started" {
  resolve dns-egress-blocked
  assert_called kubectl "delete job traffic-k6"
}

# ── postgres-too-many-clients ────────────────────────────────────────────────

@test "postgres-too-many-clients: inject puts the app on the database with a small pool first, as it ran before the change" {
  inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop create secret generic cart-db --from-literal=DATABASE_URL=postgres://appuser:x@lab-postgres-rw.postgres.svc.cluster.local:5432/x"
  assert_called kubectl "-n shop set env deploy/cart --from=secret/cart-db --keys=DATABASE_URL"
  assert_called kubectl "-n shop set env deploy/cart DB_POOL_SIZE=5"
  [ "$(line_of "DB_POOL_SIZE=5")" -lt "$(line_of "scale deploy/cart --replicas=0")" ]
}

@test "postgres-too-many-clients: inject limits the app's role to a per-service quota, after recording what it was" {
  PG_ROLE=appuser PG_ROLE_LIMIT=-1 inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl 'ALTER ROLE "appuser" CONNECTION LIMIT 40'
  assert_called kubectl "--from-literal=role=appuser"
  assert_called kubectl "--from-literal=original-role-limit=-1"
  assert_called kubectl "--from-literal=role-limit=40"
  [ "$(line_of "create configmap")" -lt "$(line_of "ALTER ROLE")" ]
  [ "$(line_of "ALTER ROLE")" -lt "$(line_of "scale deploy/cart --replicas=0")" ]
}

@test "postgres-too-many-clients: inject records a limit the role already had, so resolve can put it back" {
  PG_ROLE_LIMIT=25 inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-role-limit=25"
  assert_called kubectl 'CONNECTION LIMIT 40'
}

@test "postgres-too-many-clients: inject sizes the quota to the replicas and the pool above it, so the first pod takes every connection" {
  while IFS='|' read -r replicas want_limit want_pool want_replicas; do
    reset_calls
    REPLICAS="$replicas" inject postgres-too-many-clients
    [ "$status" -eq 0 ] || { echo "$replicas replicas: $output"; return 1; }
    assert_called kubectl "CONNECTION LIMIT $want_limit" || { echo "$replicas replicas"; return 1; }
    assert_called kubectl "set env deploy/cart DB_POOL_SIZE=$want_pool" || { echo "$replicas replicas"; return 1; }
    assert_called kubectl "scale deploy/cart --replicas=$want_replicas" || { echo "$replicas replicas"; return 1; }
    # One pod's pool is more than the quota, so it leaves nothing for the rest.
    [ "$want_pool" -gt "$want_limit" ] || { echo "$replicas replicas: pool $want_pool fits the quota $want_limit"; return 1; }
    # The pool before the change fit the quota.
    [ $((5 * want_replicas)) -le "$want_limit" ] || { echo "$replicas replicas: the baseline does not fit"; return 1; }
  done <<'TABLE'
1|40|50|2
2|40|50|2
3|60|75|3
4|80|100|4
TABLE
}

@test "postgres-too-many-clients: inject undoes itself when the app does not finish rolling out onto the database" {
  FAIL_ON="rollout status" inject postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not finish rolling out"* ]] || false
  [[ "$output" != *"predates DATABASE_URL"* ]] || false
  refute_called kubectl "DB_POOL_SIZE=50"
}

@test "postgres-too-many-clients: inject starts the other pods only once the first holds every connection the role may open" {
  # 40 of 40: the wait ends at once.
  PG_ROLE_USED=40 inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_call_count kubectl 1 "pg_stat_activity"
  # 39 leaves one free, so inject keeps waiting for the first pod.
  reset_calls
  PG_ROLE_USED=39 inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  [ "$(call_count kubectl "pg_stat_activity")" -gt 1 ] || { echo "moved on with a connection still free"; return 1; }
}

@test "postgres-too-many-clients: inject restarts the pods one at a time under the quota and the bigger pool" {
  inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  zero="$(line_of "-n shop scale deploy/cart --replicas=0")"
  big="$(line_of "DB_POOL_SIZE=50")"
  one="$(line_of "-n shop scale deploy/cart --replicas=1")"
  two="$(line_of "-n shop scale deploy/cart --replicas=2")"
  [ -n "$zero" ] && [ "$zero" -lt "$big" ] && [ "$big" -lt "$one" ] && [ "$one" -lt "$two" ]
  # No retry: the quota is certain, so the later pods are scaled in once.
  assert_call_count kubectl 1 "scale deploy/cart --replicas=2"
}

@test "postgres-too-many-clients: inject records the app's settings, the replicas and the pool before it changes anything" {
  POOL_NOW=7 DB_URL_SECRET=old-db REPLICAS=3 DB_SECRET_EXISTS=yes inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=secret=cart-db"
  assert_called kubectl "--from-literal=secret-existed=yes"
  assert_called kubectl "--from-literal=original-database-secret=old-db"
  assert_called kubectl "--from-literal=original-database-url=none"
  assert_called kubectl "--from-literal=original-pool=7"
  assert_called kubectl "--from-literal=original-replicas=3"
  assert_called kubectl "--from-literal=pool=75"
  [ "$(line_of "create configmap")" -lt "$(line_of "set env deploy/cart")" ]
}

@test "postgres-too-many-clients: inject leaves a Secret that was already there as it is" {
  DB_SECRET_EXISTS=yes inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  refute_called kubectl "create secret generic cart-db"
  assert_called kubectl "set env deploy/cart --from=secret/cart-db"
}

@test "postgres-too-many-clients: inject refuses an image without database mode, and undoes itself" {
  READY_BODY='{"status":"ready"}' inject postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"predates DATABASE_URL"* ]] || false
  [[ "$output" == *"labctl app build cart"* ]] || false
  refute_called kubectl "--replicas=0"
  assert_called kubectl "delete configmap labfault-postgres-too-many-clients"
}

@test "postgres-too-many-clients: inject stops before changing anything when there is no database" {
  PG_PRIMARY="" inject postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl platform up data/postgres"* ]] || false
  refute_called kubectl "create configmap"
  refute_called kubectl "set env"
}

@test "postgres-too-many-clients: inject stops before changing anything when the role's limit cannot be read" {
  PG_FAIL=1 inject postgres-too-many-clients
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the connection limit of role appuser"* ]] || false
  refute_called kubectl "create configmap"
  refute_called kubectl "set env"
  refute_called kubectl "ALTER ROLE"
}

@test "postgres-too-many-clients: a second inject changes nothing" {
  RECORD_pool=75 POOL_NOW=75 inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "ALTER ROLE"
  refute_called kubectl "set env"
  refute_called kubectl "scale"
  refute_called kubectl "create configmap"
}

@test "postgres-too-many-clients: injecting again after a fix keeps what the first inject recorded" {
  RECORD_pool=75 RECORD_original_replicas=1 RECORD_original_pool=none RECORD_secret_existed=no \
    RECORD_original_role_limit=-1 PG_ROLE_LIMIT=40 POOL_NOW=20 REPLICAS=2 inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-role-limit=-1"
  refute_called kubectl "original-role-limit=40"
  assert_called kubectl "--from-literal=original-replicas=1"
  assert_called kubectl "--from-literal=original-pool=none"
  assert_called kubectl "--from-literal=secret-existed=no"
  refute_called kubectl "original-pool=20"
}

@test "postgres-too-many-clients: inject does not touch the Postgres cluster resource" {
  inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  refute_called kubectl "patch cluster"
  refute_called kubectl "-n postgres delete"
  refute_called kubectl "-n postgres apply"
}

@test "postgres-too-many-clients: inject says nothing about the pool or the limit" {
  inject postgres-too-many-clients
  [ "$status" -eq 0 ]
  case "$output" in
    *pool* | *Pool* | *limit* | *quota* | *connections* | *clients*) echo "gives the cause away: $output"; return 1 ;;
  esac
}

@test "postgres-too-many-clients: resolve takes the app off the database it was put on, and puts the replicas back" {
  RECORD_secret=cart-db RECORD_secret_existed=no RECORD_original_database_url=none \
    RECORD_original_pool=none RECORD_original_replicas=1 resolve postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart DATABASE_URL-"
  assert_called kubectl "-n shop set env deploy/cart DB_POOL_SIZE-"
  assert_called kubectl "-n shop scale deploy/cart --replicas=1"
  assert_called kubectl "-n shop delete secret cart-db --ignore-not-found"
}

@test "postgres-too-many-clients: resolve puts back the settings the app had, and keeps a Secret that was already there" {
  RECORD_secret=cart-db RECORD_secret_existed=yes RECORD_original_database_url=none \
    RECORD_original_database_secret=old-db RECORD_original_pool=7 RECORD_original_replicas=3 \
    resolve postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart --from=secret/old-db --keys=DATABASE_URL"
  assert_called kubectl "-n shop set env deploy/cart DB_POOL_SIZE=7"
  assert_called kubectl "-n shop scale deploy/cart --replicas=3"
  refute_called kubectl "delete secret"
}

@test "postgres-too-many-clients: resolve puts back a plain DATABASE_URL the app had" {
  RECORD_secret=cart-db RECORD_secret_existed=yes RECORD_original_database_url=postgres://a@db/x \
    RECORD_original_pool=none RECORD_original_replicas=2 resolve postgres-too-many-clients
  assert_called kubectl "-n shop set env deploy/cart DATABASE_URL=postgres://a@db/x"
}

@test "postgres-too-many-clients: resolve puts the role's connection limit back as recorded" {
  RECORD_secret=cart-db RECORD_secret_existed=no RECORD_original_database_url=none \
    RECORD_original_pool=none RECORD_original_replicas=1 \
    RECORD_role=appuser RECORD_original_role_limit=25 resolve postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl 'ALTER ROLE "appuser" CONNECTION LIMIT 25'
}

@test "postgres-too-many-clients: resolve restores no limit as -1" {
  RECORD_secret=cart-db RECORD_secret_existed=no RECORD_original_database_url=none \
    RECORD_original_pool=none RECORD_original_replicas=1 \
    RECORD_role=appuser RECORD_original_role_limit=-1 resolve postgres-too-many-clients
  assert_called kubectl 'ALTER ROLE "appuser" CONNECTION LIMIT -1'
}

@test "postgres-too-many-clients: resolve still restores the app's settings when the limit cannot be put back, and says how" {
  PG_ALTER_FAIL=1 RECORD_secret=cart-db RECORD_secret_existed=no RECORD_original_database_url=none \
    RECORD_original_pool=none RECORD_original_replicas=1 \
    RECORD_role=appuser RECORD_original_role_limit=-1 resolve postgres-too-many-clients
  [ "$status" -eq 0 ]
  [[ "$output" == *'ALTER ROLE "appuser" CONNECTION LIMIT -1'* ]] || false
  assert_called kubectl "-n shop set env deploy/cart DB_POOL_SIZE-"
  assert_called kubectl "-n shop scale deploy/cart --replicas=1"
}

@test "postgres-too-many-clients: resolve does not touch the Postgres cluster resource" {
  RECORD_secret=cart-db RECORD_secret_existed=no RECORD_original_database_url=none \
    RECORD_original_pool=none RECORD_original_replicas=1 \
    RECORD_role=appuser RECORD_original_role_limit=-1 resolve postgres-too-many-clients
  refute_called kubectl "patch cluster"
  refute_called kubectl "-n postgres delete"
  refute_called kubectl "-n postgres apply"
}

@test "postgres-too-many-clients: resolve with no record leaves the app alone and says how to take it off the database" {
  resolve postgres-too-many-clients
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record"* ]] || false
  [[ "$output" == *"kubectl -n shop set env deploy/cart DATABASE_URL- DB_POOL_SIZE-"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "scale"
  refute_called kubectl "delete secret"
  refute_called kubectl "ALTER ROLE"
  assert_called kubectl "delete prometheusrule labfault-postgres-too-many-clients"
}

@test "postgres-too-many-clients: resolve carries on whatever fails along the way" {
  FAIL_ON="set env" RECORD_secret=cart-db RECORD_secret_existed=no RECORD_original_database_url=none \
    RECORD_original_pool=none RECORD_original_replicas=1 resolve postgres-too-many-clients
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop scale deploy/cart --replicas=1"
  assert_called kubectl "delete secret cart-db"
  assert_called kubectl "-n kube-system delete configmap labfault-postgres-too-many-clients"
}

@test "postgres-too-many-clients: resolve stops the traffic inject started" {
  resolve postgres-too-many-clients
  assert_called kubectl "delete job traffic-k6"
}

# ── webhook-cert-expired ──────────────────────────────────────────────────────

@test "webhook-cert-expired: inject points a fail-closed webhook at the workload's namespace only" {
  inject webhook-cert-expired
  [ "$status" -eq 0 ]
  config="$(awk '/^kind: ValidatingWebhookConfiguration/,0' "$STUB_DIR/applied.yaml")"
  [[ "$config" == *"failurePolicy: Fail"* ]] || false
  [[ "$config" == *"kubernetes.io/metadata.name: shop"* ]] || false
  [[ "$config" == *'resources: ["pods"]'* ]] || false
  [[ "$config" == *"caBundle: LS0t"* ]] || false
  [[ "$config" != *'${'* ]] || false
}

@test "webhook-cert-expired: inject asks for a label the workload's pods already carry, and records it" {
  inject webhook-cert-expired
  grep -q 'value: "app.kubernetes.io/name"' "$STUB_DIR/applied.yaml"
  assert_called kubectl "labfault-webhook-cert-expired --from-literal=webhook=pod-policy --from-literal=namespace=pod-policy --from-literal=label=app.kubernetes.io/name"
}

@test "webhook-cert-expired: inject falls back to the selector's first key when it has no app.kubernetes.io/name" {
  SELECTOR_KEYS='app=cart,tier=web,' inject webhook-cert-expired
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=label=app"
  grep -q 'value: "app"' "$STUB_DIR/applied.yaml"
}

@test "webhook-cert-expired: inject waits for the webhook to answer with its certificate before the release" {
  FAULT_WAIT_SECONDS=4 inject webhook-cert-expired
  [ "$status" -eq 0 ]
  probe="$(line_of "-n shop run cart-admission --image=registry.k8s.io/pause:3.10 --restart=Never --dry-run=server")"
  release="$(line_of "-n shop rollout restart deploy/cart")"
  [ -n "$probe" ] && [ "$probe" -lt "$release" ]
}

@test "webhook-cert-expired: inject serves a certificate for the Service that ran out, signed by a CA that did not" {
  inject webhook-cert-expired
  [ "$status" -eq 0 ]
  awk '/caBundle:/ { print $2 }' "$STUB_DIR/applied.yaml" | openssl base64 -d -A >"$STUB_DIR/ca.crt"
  openssl x509 -in "$STUB_DIR/ca.crt" -noout -checkend 86400
  run openssl x509 -in "$STUB_DIR/tls.crt" -noout -checkend 0
  [ "$status" -ne 0 ]
  openssl x509 -in "$STUB_DIR/tls.crt" -noout -text | grep -q 'DNS:pod-policy-webhook.pod-policy.svc'
  run openssl verify -CAfile "$STUB_DIR/ca.crt" "$STUB_DIR/tls.crt"
  [ "$status" -ne 0 ]
  [[ "$output" == *"expired"* ]] || false
}

# day_number <"Mon DD HH:MM:SS YYYY GMT" | "YYYY MM DD"> - days since a fixed
# origin, so two dates can be subtracted.
day_number() {
  printf '%s\n' "$1" | awk '{
    if ($1 ~ /^[0-9]+$/) { y = $1 + 0; m = $2 + 0; d = $3 + 0 }
    else { m = (index("JanFebMarAprMayJunJulAugSepOctNovDec", $1) + 2) / 3; d = $2 + 0; y = $4 + 0 }
    y -= (m <= 2); era = int(y / 400); yoe = y - era * 400
    doy = int((153 * ((m + 9) % 12) + 2) / 5) + d - 1
    print era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
  }'
}

@test "webhook-cert-expired: the certificate ran out a day ago, after 90 days" {
  inject webhook-cert-expired
  [ "$status" -eq 0 ]
  end="$(day_number "$(openssl x509 -in "$STUB_DIR/tls.crt" -noout -enddate | cut -d= -f2)")"
  start="$(day_number "$(openssl x509 -in "$STUB_DIR/tls.crt" -noout -startdate | cut -d= -f2)")"
  today="$(day_number "$(date -u '+%Y %m %d')")"
  [ "$((today - end))" -eq 1 ] || { echo "ended $((today - end)) days ago"; return 1; }
  [ "$((end - start))" -eq 90 ] || { echo "valid for $((end - start)) days"; return 1; }
}

@test "webhook-cert-expired: inject changes nothing when openssl cannot issue the certificate" {
  stub_script openssl <<'STUB'
echo "unable to load config" >&2
exit 1
STUB
  inject webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not issue the webhook's certificate"* ]] || false
  refute_called kubectl "create configmap"
  refute_called kubectl "apply"
}

@test "webhook-cert-expired: a second inject changes nothing" {
  VWC_SERVICE=pod-policy-webhook RECORD_webhook=pod-policy inject webhook-cert-expired
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "rollout restart"
}

@test "webhook-cert-expired: inject refuses a pod-policy webhook it did not create" {
  VWC_SERVICE=pod-policy-webhook inject webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"already exists and would be overwritten"* ]] || false
  refute_called kubectl "apply"
}

@test "webhook-cert-expired: inject refuses a pod-policy namespace that is not the lab's" {
  POLICY_NS_PHASE=Active inject webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"namespace named pod-policy already exists"* ]] || false
  refute_called kubectl "apply"
}

# resolve deletes the namespace without waiting: an inject right after it
# would apply the backend into a namespace that then takes it away.
@test "webhook-cert-expired: inject waits for the last run's namespace to finish deleting" {
  POLICY_NS_PHASE=Terminating POLICY_NS_GONE=1 inject webhook-cert-expired
  [ "$status" -eq 0 ]
  [[ "$output" == *"Waiting for the previous run to finish cleaning up"* ]] || false
  assert_called kubectl "-n shop rollout restart deploy/cart"
}

@test "webhook-cert-expired: inject stops when the last run's namespace never finishes deleting" {
  POLICY_NS_PHASE=Terminating inject webhook-cert-expired
  [ "$status" -ne 0 ]
  [[ "$output" == *"still being deleted"* ]] || false
  refute_called kubectl "apply"
}

@test "webhook-cert-expired: inject re-arms after the learner deleted the webhook" {
  POLICY_NS_PHASE=Active RECORD_webhook=pod-policy RECORD_namespace=pod-policy inject webhook-cert-expired
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop rollout restart deploy/cart"
}

@test "webhook-cert-expired: resolve removes the webhook before its backend, fixed or not" {
  RECORD_webhook=pod-policy RECORD_namespace=pod-policy resolve webhook-cert-expired
  [ "$status" -eq 0 ]
  config="$(line_of "delete validatingwebhookconfiguration pod-policy --ignore-not-found")"
  backend="$(line_of "delete namespace pod-policy --ignore-not-found --wait=false")"
  [ -n "$config" ] && [ -n "$backend" ] || { calls_for kubectl; return 1; }
  [ "$config" -lt "$backend" ]
  assert_called kubectl "-n shop rollout status deploy/cart"
}

@test "webhook-cert-expired: resolve leaves a pod-policy webhook it has no record of creating" {
  VWC_SERVICE=pod-policy-webhook resolve webhook-cert-expired
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving it in place"* ]] || false
  refute_called kubectl "delete validatingwebhookconfiguration"
  refute_called kubectl "delete namespace"
}

# ── tls-cert-renewal-failed ───────────────────────────────────────────────────

# called_with <fixed string> - succeed when a kubectl call contained the text.
called_with() {
  calls_for kubectl | grep -qF -- "$1" || { echo "no kubectl call contained: $1"; calls_for kubectl; return 1; }
}

# The record a prior inject leaves.
tls_record() {
  export RECORD_certificate=cart-tls RECORD_secret=cart-tls-secret RECORD_issuer=internal-ca-issuer
  export RECORD_host=cart.lab.test RECORD_orig_entrypoints=web RECORD_ca_secret=internal-ca-secret
}

@test "tls-cert-renewal-failed: inject points a Certificate for the ingress host at an issuer whose CA Secret does not exist" {
  inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  applied="$(cat "$STUB_DIR/applied.yaml")"
  [[ "$applied" == *"kind: ClusterIssuer"*"name: internal-ca-issuer"*"secretName: internal-ca-secret"* ]] || false
  cert="$(awk '/^kind: Certificate/,0' "$STUB_DIR/applied.yaml")"
  [[ "$cert" == *"name: cart-tls"* ]] || false
  [[ "$cert" == *"namespace: shop"* ]] || false
  [[ "$cert" == *"secretName: cart-tls-secret"* ]] || false
  [[ "$cert" == *"- cart.lab.test"* ]] || false
  [[ "$cert" == *"name: internal-ca-issuer"* ]] || false
  [[ "$applied" != *'${'* ]] || false
}

@test "tls-cert-renewal-failed: inject serves the host from the Secret over TLS, on the secure entrypoint" {
  inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  called_with '-n shop patch ingress cart --type=merge'
  called_with '"tls":[{"hosts":["cart.lab.test"],"secretName":"cart-tls-secret"}]'
  called_with '"traefik.ingress.kubernetes.io/router.entrypoints":"web,websecure"'
}

@test "tls-cert-renewal-failed: the Secret reads as one cert-manager issued from the working issuer, with no last-applied copy of its key" {
  inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  secret="$(cat "$STUB_DIR/created.yaml")"
  [[ "$secret" == *"kind: Secret"* ]] || false
  [[ "$secret" == *"cert-manager.io/issuer-name: lab-ca-issuer"* ]] || false
  [[ "$secret" == *"cert-manager.io/issuer-kind: ClusterIssuer"* ]] || false
  [[ "$secret" == *"cert-manager.io/certificate-name: cart-tls"* ]] || false
  [[ "$secret" == *"cert-manager.io/alt-names: cart.lab.test"* ]] || false
  [[ "$(cat "$STUB_DIR/applied.yaml")" != *"kind: Secret"* ]] || false
}

@test "tls-cert-renewal-failed: inject records the certificate, the issuer and what the ingress held before" {
  INGRESS_TLS='[{"hosts":["cart.lab.test"],"secretName":"old-tls"}]' INGRESS_ENTRYPOINTS=web inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  called_with "labfault-tls-cert-renewal-failed --from-literal=certificate=cart-tls --from-literal=secret=cart-tls-secret --from-literal=issuer=internal-ca-issuer --from-literal=ca-secret=internal-ca-secret --from-literal=host=cart.lab.test"
  called_with '--from-literal=orig-tls=[{"hosts":["cart.lab.test"],"secretName":"old-tls"}]'
  called_with "--from-literal=orig-entrypoints=web"
}

@test "tls-cert-renewal-failed: inject serves a certificate for the host, signed by the lab CA, that ran out a day ago after 90 days" {
  inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  run openssl x509 -in "$STUB_DIR/tls.crt" -noout -checkend 0
  [ "$status" -ne 0 ]
  openssl x509 -in "$STUB_DIR/tls.crt" -noout -text | grep -q 'DNS:cart.lab.test'
  openssl x509 -in "$STUB_DIR/tls.crt" -noout -issuer | grep -q 'lab-ca'
  run openssl verify -CAfile "$PKI_DIR/ca.crt" "$STUB_DIR/tls.crt"
  [[ "$output" == *"expired"* ]] || false
  end="$(day_number "$(openssl x509 -in "$STUB_DIR/tls.crt" -noout -enddate | cut -d= -f2)")"
  start="$(day_number "$(openssl x509 -in "$STUB_DIR/tls.crt" -noout -startdate | cut -d= -f2)")"
  today="$(day_number "$(date -u '+%Y %m %d')")"
  [ "$((today - end))" -eq 1 ] || { echo "ended $((today - end)) days ago"; return 1; }
  [ "$((end - start))" -eq 90 ] || { echo "valid for $((end - start)) days"; return 1; }
}

@test "tls-cert-renewal-failed: the page watches the Certificate of the bound workload and is armed before the change" {
  inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  rule="$STUB_DIR/applied-monitoring.yaml"
  grep -q 'certmanager_certificate_ready_status{namespace="shop", name="cart-tls", condition="False"}' "$rule" || false
  grep -q 'alert: LabFaultCertificateNotReady' "$rule" || false
  [ "$(line_of "apply -n monitoring")" -lt "$(line_of "create secret tls")" ]
}

@test "tls-cert-renewal-failed: the fault names the alert its rule fires" {
  grep -q '^expectAlert: LabFaultCertificateNotReady$' "$ROOT/incidents/tls-cert-renewal-failed/fault.yaml" || false
  grep -q 'alert: LabFaultCertificateNotReady' "$ROOT/incidents/tls-cert-renewal-failed/alerts/rule.yaml" || false
}

@test "tls-cert-renewal-failed: cert-manager is scraped through a ServiceMonitor Prometheus selects, installed after the metrics stack" {
  values="$ROOT/platform/security/tls/cert-manager/values.yaml"
  grep -A8 '^prometheus:' "$values" | grep -q 'enabled: true' || false
  grep -A10 '^prometheus:' "$values" | grep -q 'honorLabels: true' || false
  grep -A12 '^prometheus:' "$values" | grep -q 'release: prometheus' || false
  fault="$ROOT/incidents/tls-cert-renewal-failed/fault.yaml"
  metrics="$(grep -n -- '- monitoring/metrics' "$fault" | head -1 | cut -d: -f1)"
  tls="$(grep -n -- '- security/tls' "$fault" | head -1 | cut -d: -f1)"
  [ -n "$metrics" ] && [ -n "$tls" ] && [ "$metrics" -lt "$tls" ]
}

@test "tls-cert-renewal-failed: a second inject changes nothing" {
  tls_record
  inject tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "patch"
  refute_called kubectl "create secret"
}

@test "tls-cert-renewal-failed: inject refuses an issuer, CA Secret, Certificate or Secret of those names it did not create" {
  for var in EXISTING_ISSUER EXISTING_CA_SECRET EXISTING_CERT EXISTING_SECRET; do
    reset_calls
    run env "$var=1" bash "$ROOT/incidents/tls-cert-renewal-failed/inject.sh"
    [ "$status" -ne 0 ] || { echo "$var: injected"; return 1; }
    [[ "$output" == *"would be overwritten"* ]] || { echo "$var: $output"; return 1; }
    refute_called kubectl "apply"
  done
}

@test "tls-cert-renewal-failed: inject says what to install when the lab has no working issuer" {
  LAB_CA_SECRET= inject tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl platform up security/tls"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "create configmap"
}

@test "tls-cert-renewal-failed: inject says what to deploy when the ingress has no host" {
  INGRESS_HOST= inject tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app deploy cart"* ]] || false
  refute_called kubectl "apply"
}

@test "tls-cert-renewal-failed: inject changes nothing when openssl cannot issue the certificate" {
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=lab-ca \
    -keyout "$PKI_DIR/ca.key" -out "$PKI_DIR/ca.crt" >/dev/null 2>&1
  stub_script openssl <<'STUB'
echo "unable to load config" >&2
exit 1
STUB
  inject tls-cert-renewal-failed
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not issue the certificate"* ]] || false
  refute_called kubectl "create configmap"
  refute_called kubectl "apply"
}

@test "tls-cert-renewal-failed: resolve puts the ingress back, then removes the certificate, its Secret and the broken issuer" {
  tls_record
  RECORD_orig_tls='[{"hosts":["cart.lab.test"],"secretName":"old-tls"}]' resolve tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  called_with '-n shop patch ingress cart --type=merge -p {"spec":{"tls":[{"hosts":["cart.lab.test"],"secretName":"old-tls"}]}}'
  called_with '"traefik.ingress.kubernetes.io/router.entrypoints":"web"'
  patched="$(line_of "patch ingress cart")"
  deleted="$(line_of "delete certificate cart-tls --ignore-not-found")"
  [ "$patched" -lt "$deleted" ]
  assert_called kubectl "-n shop delete secret cart-tls-secret --ignore-not-found"
  assert_called kubectl "delete clusterissuer internal-ca-issuer --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-tls-cert-renewal-failed"
}

@test "tls-cert-renewal-failed: resolve removes the TLS section and the entrypoint the fault added when the ingress had none" {
  tls_record
  RECORD_orig_entrypoints= resolve tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  called_with '"spec":{"tls":null}'
  called_with '"traefik.ingress.kubernetes.io/router.entrypoints":null'
}

@test "tls-cert-renewal-failed: resolve after a hand fix removes what inject made, so the drill can run again" {
  for state in "CERT_READY=True CERT_ISSUER=lab-ca-issuer" \
    "CERT_READY=True CERT_ISSUER=internal-ca-issuer BROKEN_ISSUER_READY=True" \
    "CERT_READY=False CERT_ISSUER=lab-ca-issuer" \
    "CERT_READY=True CERT_ISSUER=internal-ca-issuer BROKEN_ISSUER_READY=False"; do
    reset_calls
    tls_record
    # shellcheck disable=SC2086  # the words are variable assignments
    run env $state bash "$ROOT/incidents/tls-cert-renewal-failed/resolve.sh"
    [ "$status" -eq 0 ] || { echo "$state: $output"; return 1; }
    for call in "-n shop patch ingress cart" \
      "-n shop delete certificate cart-tls --ignore-not-found" \
      "-n shop delete secret cart-tls-secret --ignore-not-found" \
      "delete clusterissuer internal-ca-issuer --ignore-not-found" \
      "-n cert-manager delete secret internal-ca-secret --ignore-not-found" \
      "-n kube-system delete configmap labfault-tls-cert-renewal-failed"; do
      assert_called kubectl "$call" || { echo "$state"; return 1; }
    done
  done
}

@test "tls-cert-renewal-failed: resolve does not fail when a delete fails" {
  tls_record
  FAIL_ON="delete certificate" resolve tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  assert_called kubectl "delete clusterissuer internal-ca-issuer --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-tls-cert-renewal-failed"
}

@test "tls-cert-renewal-failed: resolve with no record changes nothing and says what to look for" {
  resolve tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  assert_called kubectl "delete prometheusrule labfault-tls-cert-renewal-failed labfault-silent -n monitoring"
  [[ "$output" == *"nothing to restore"* ]] || false
  [[ "$output" == *"internal-ca-issuer"* ]] || false
  refute_called kubectl "delete certificate"
  refute_called kubectl "delete clusterissuer"
  refute_called kubectl "patch"
}

@test "tls-cert-renewal-failed: resolve when everything is already gone still succeeds and clears the record" {
  tls_record
  resolve tls-cert-renewal-failed
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete certificate cart-tls --ignore-not-found"
  assert_called kubectl "-n shop delete secret cart-tls-secret --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-tls-cert-renewal-failed --ignore-not-found"
}

# ── rbac-forbidden-serviceaccount ─────────────────────────────────────────────

@test "rbac-forbidden-serviceaccount: inject runs the reporter as its own account under a Role that grants it" {
  : >"$STUB_DIR/applied.yaml"
  inject rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  applied="$STUB_DIR/applied.yaml"
  grep -q 'serviceAccountName: pod-reporter' "$applied"
  grep -q 'namespace: shop' "$applied"
  grep -q 'APP_NAMESPACE' "$applied"
  grep -q 'name: ops' "$applied"
  grep -q 'resources: \["pods"\]' "$applied"
  grep -q 'verbs: \["list"\]' "$applied"
  if grep -q '\${' "$applied"; then false; fi
}

@test "rbac-forbidden-serviceaccount: inject pins the reporter's image to the lab's kubectl version" {
  : >"$STUB_DIR/applied.yaml"
  inject rbac-forbidden-serviceaccount
  version="$(sed -n 's/^KUBECTL_VERSION=//p' "$ROOT/config/versions.env" | head -1)"
  grep -q "image: alpine/k8s:$version\$" "$STUB_DIR/applied.yaml"
}

@test "rbac-forbidden-serviceaccount: inject breaks the grant by naming the default account in the binding" {
  inject rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  patch="$(calls_for kubectl | grep -F "patch rolebinding pod-reporter")"
  [[ "$patch" == *'"name":"default","namespace":"ops"'* ]] || false
  [[ "$patch" != *'"name":"pod-reporter"'* ]] || false
}

@test "rbac-forbidden-serviceaccount: inject records what resolve needs before it creates anything" {
  inject rbac-forbidden-serviceaccount
  record="$(calls_for kubectl | grep -F "create configmap labfault-rbac-forbidden-serviceaccount")"
  [[ "$record" == *"--from-literal=namespace=ops"* ]] || false
  [[ "$record" == *"--from-literal=appnamespace=shop"* ]] || false
  [[ "$record" == *"--from-literal=rolebinding=pod-reporter"* ]] || false
  saved="$(line_of "create configmap labfault-rbac-forbidden-serviceaccount")"
  created="$(calls_for kubectl | grep -n -- "apply -f -" | sed -n 2p | cut -d: -f1)"
  [ "$saved" -lt "$created" ]
}

@test "rbac-forbidden-serviceaccount: inject waits for the reporter to report before it breaks the grant" {
  FAULT_WAIT_SECONDS=4 REPORTER_LOG="10:00:00 shop: 2 pods" inject rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  logged="$(line_of "logs deploy/pod-reporter")"
  patched="$(line_of "patch rolebinding pod-reporter")"
  [ -n "$logged" ] && [ "$logged" -lt "$patched" ]
}

@test "rbac-forbidden-serviceaccount: a second inject changes nothing" {
  RECORD_namespace=ops RB_SUBJECT=default inject rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "rbac-forbidden-serviceaccount: inject breaks the grant again after the learner fixed the subject" {
  RECORD_namespace=ops OPS_NS_PHASE=Active RB_SUBJECT=pod-reporter inject rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop patch rolebinding pod-reporter --type=json"
}

@test "rbac-forbidden-serviceaccount: inject refuses a pod-reporter RoleBinding it did not create" {
  RB_SUBJECT=pod-reporter inject rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"would be overwritten"* ]] || false
  refute_called kubectl "apply"
}

@test "rbac-forbidden-serviceaccount: inject refuses an ops namespace that is not the lab's" {
  OPS_NS_PHASE=Active inject rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"namespace named ops already exists"* ]] || false
  refute_called kubectl "apply"
}

@test "rbac-forbidden-serviceaccount: inject waits for the last run's namespace to finish deleting" {
  OPS_NS_PHASE=Terminating OPS_NS_GONE=1 inject rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  [[ "$output" == *"Waiting for the previous run to finish cleaning up"* ]] || false
  assert_called kubectl "patch rolebinding pod-reporter"
}

@test "rbac-forbidden-serviceaccount: inject stops when the last run's namespace never finishes deleting" {
  OPS_NS_PHASE=Terminating inject rbac-forbidden-serviceaccount
  [ "$status" -ne 0 ]
  [[ "$output" == *"still being deleted"* ]] || false
  refute_called kubectl "apply"
}

@test "rbac-forbidden-serviceaccount: inject says what to set when the lab pins no kubectl version" {
  tmp="$BATS_TEST_TMPDIR/lab"
  mkdir -p "$tmp/incidents" "$tmp/config"
  cp -R "$ROOT/incidents/_lib" "$tmp/incidents/_lib"
  cp -R "$ROOT/incidents/rbac-forbidden-serviceaccount" "$tmp/incidents/rbac-forbidden-serviceaccount"
  : >"$tmp/config/versions.env"
  run bash "$tmp/incidents/rbac-forbidden-serviceaccount/inject.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"REPORTER_IMAGE"* ]] || false
  refute_called kubectl "apply"
}

@test "rbac-forbidden-serviceaccount: resolve removes the reporter, its Role and its binding, fixed or not" {
  RECORD_namespace=ops RECORD_appnamespace=shop RECORD_role=pod-reporter RECORD_rolebinding=pod-reporter \
    resolve rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete rolebinding pod-reporter --ignore-not-found"
  assert_called kubectl "-n shop delete role pod-reporter --ignore-not-found"
  assert_called kubectl "delete namespace ops --ignore-not-found --wait=false"
}

@test "rbac-forbidden-serviceaccount: resolve removes a cluster-wide binding the learner made for the reporter's accounts" {
  RECORD_namespace=ops RECORD_appnamespace=shop RECORD_role=pod-reporter RECORD_rolebinding=pod-reporter \
    OPS_CRBS="$(printf 'reporter-admin\ndefault-admin\n')" resolve rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  assert_called kubectl "delete clusterrolebinding reporter-admin --ignore-not-found"
  assert_called kubectl "delete clusterrolebinding default-admin --ignore-not-found"
}

@test "rbac-forbidden-serviceaccount: resolve removes a binding the learner made in the app's namespace for the reporter's accounts" {
  RECORD_namespace=ops RECORD_appnamespace=shop RECORD_role=pod-reporter RECORD_rolebinding=pod-reporter \
    OPS_RBS="$(printf 'reporter-reads\nreporter-view\n')" resolve rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete rolebinding reporter-reads --ignore-not-found"
  assert_called kubectl "-n shop delete rolebinding reporter-view --ignore-not-found"
}

@test "rbac-forbidden-serviceaccount: resolve after the learner fixed the binding still tidies up" {
  RECORD_namespace=ops RECORD_appnamespace=shop RECORD_role=pod-reporter RECORD_rolebinding=pod-reporter \
    RB_SUBJECT=pod-reporter resolve rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  assert_called kubectl "delete namespace ops"
  assert_called kubectl "-n kube-system delete configmap labfault-rbac-forbidden-serviceaccount"
}

@test "rbac-forbidden-serviceaccount: resolve with no record leaves a pod-reporter binding it did not create" {
  RB_SUBJECT=pod-reporter resolve rbac-forbidden-serviceaccount
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving it in place"* ]] || false
  refute_called kubectl "delete rolebinding"
  refute_called kubectl "delete namespace"
}

# ── envoy-upstream-reset ──────────────────────────────────────────────────────

@test "envoy-upstream-reset: inject declares grpc on the canary Service's first port and records the ports first" {
  inject envoy-upstream-reset
  [ "$status" -eq 0 ]
  called_with '-n shop patch svc cart-canary --type=json -p [{"op":"add","path":"/spec/ports/0/appProtocol","value":"grpc"}]'
  called_with '--from-literal=original-ports=[{"name":"http","port":80,"protocol":"TCP","targetPort":8080}]'
}

@test "envoy-upstream-reset: inject stops with the scenario to run when the canary Service is missing" {
  MESH_SVC_GONE=1 inject envoy-upstream-reset
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl scenario up mesh-traffic-management"* ]] || false
  refute_called kubectl "patch svc"
  refute_called kubectl "create configmap"
}

@test "envoy-upstream-reset: a second inject changes nothing and keeps the first record" {
  MESH_PROTO=grpc inject envoy-upstream-reset
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch svc"
  refute_called kubectl "create configmap"
  refute_called kubectl "apply"
}

@test "envoy-upstream-reset: inject waits for a request from the load client to fail" {
  FAULT_WAIT_SECONDS=3 inject envoy-upstream-reset
  [ "$status" -eq 0 ]
  assert_called kubectl "exec cart-canary-client-abc -c k6 -- wget"
  refute_called kubectl "-c istio-proxy"
}

@test "envoy-upstream-reset: resolve puts the recorded ports back" {
  RECORD_original_ports='[{"name":"http","port":80,"protocol":"TCP","targetPort":8080}]' MESH_PROTO=grpc resolve envoy-upstream-reset
  [ "$status" -eq 0 ]
  called_with '-n shop patch svc cart-canary --type=json -p [{"op":"replace","path":"/spec/ports","value":[{"name":"http","port":80,"protocol":"TCP","targetPort":8080}]}]'
}

@test "envoy-upstream-reset: resolve with no record removes the declared protocol" {
  MESH_PROTO=grpc resolve envoy-upstream-reset
  [ "$status" -eq 0 ]
  called_with '-n shop patch svc cart-canary --type=json -p [{"op":"remove","path":"/spec/ports/0/appProtocol"}]'
}

@test "envoy-upstream-reset: resolve after a hand fix leaves the learner's Service alone and tidies up" {
  RECORD_original_ports='[{"name":"http","port":80}]' MESH_PROTO=http resolve envoy-upstream-reset
  [ "$status" -eq 0 ]
  refute_called kubectl "patch svc"
  assert_called kubectl "-n kube-system delete configmap labfault-envoy-upstream-reset"
  assert_called kubectl "delete prometheusrule labfault-envoy-upstream-reset labfault-silent -n monitoring"
}

@test "envoy-upstream-reset: resolve tolerates a Service that was deleted" {
  RECORD_original_ports='[{"name":"http","port":80}]' MESH_SVC_GONE=1 resolve envoy-upstream-reset
  [ "$status" -eq 0 ]
  refute_called kubectl "patch svc"
  assert_called kubectl "-n kube-system delete configmap labfault-envoy-upstream-reset"
}

@test "envoy-upstream-reset: resolve succeeds and says what to do when the restore fails" {
  MESH_PROTO=grpc FAIL_ON="patch svc" resolve envoy-upstream-reset
  [ "$status" -eq 0 ]
  [[ "$output" == *"by hand"* ]] || false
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

# helm_history_stub makes helm print HELM_HISTORY for `history`, and record
# every other call.
helm_history_stub() {
  stub_script helm <<'STUB'
case "$*" in
  *history*) printf '%s' "${HELM_HISTORY-}" ;;
esac
STUB
}

# applied_release prints the release payload of the Secret inject applied,
# decoded back to JSON the way Helm reads it.
applied_release() {
  awk '$1 == "release:" { print $2 }' "$STUB_DIR/created.yaml" | tail -1 |
    base64 -d | base64 -d | gunzip
}

@test "helm-release-stuck: inject adds the next revision as a pending-upgrade release Secret" {
  inject helm-release-stuck
  [ "$status" -eq 0 ]
  grep -q '^  name: sh.helm.release.v1.cart.v3$' "$STUB_DIR/created.yaml"
  grep -q '^type: helm.sh/release.v1$' "$STUB_DIR/created.yaml"
  grep -q '^    owner: helm$' "$STUB_DIR/created.yaml"
  grep -q '^    name: cart$' "$STUB_DIR/created.yaml"
  grep -q '^    status: pending-upgrade$' "$STUB_DIR/created.yaml"
  grep -q '^    version: "3"$' "$STUB_DIR/created.yaml"
  # create, not apply: apply copies the payload into a last-applied annotation.
  assert_called kubectl "-n shop create -f -"
  refute_called kubectl "-n shop apply -f -"
}

@test "helm-release-stuck: the payload inject writes is the deployed release set to pending-upgrade at the next version" {
  inject helm-release-stuck
  [ "$status" -eq 0 ]
  decoded="$(applied_release)"
  [[ "$decoded" == *'"status":"pending-upgrade"'* ]] || false
  [[ "$decoded" == *'"description":"Preparing upgrade"'* ]] || false
  # The pending revision is stamped when it was made, not with the deployed one's time.
  [[ "$decoded" != *'"last_deployed":"2026-12-01T10:00:00Z"'* ]] || false
  [[ "$decoded" == *',"version":3,"namespace":"shop"'* ]] || false
  [[ "$decoded" != *'"status":"deployed"'* ]] || false
  # Everything else the release carries is untouched.
  [[ "$decoded" == *'"description":"A chart"'* ]] || false
  [[ "$decoded" == *'"version":"0.1.0"'* ]] || false
  [[ "$decoded" == *'"manifest":"kind: Deployment'* ]] || false
}

@test "helm-release-stuck: inject records the revision it leaves deployed, the pending Secret and the original's UID" {
  inject helm-release-stuck
  assert_called kubectl "-n kube-system create configmap labfault-helm-release-stuck"
  assert_called kubectl "--from-literal=revision=2"
  assert_called kubectl "--from-literal=pending=sh.helm.release.v1.cart.v3"
  assert_called kubectl "--from-literal=uid=uid-2"
}

@test "helm-release-stuck: a second inject changes nothing" {
  HELM_PENDING=sh.helm.release.v1.cart.v3 inject helm-release-stuck
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "create configmap"
}

@test "helm-release-stuck: inject numbers the pending revision after the highest one, whatever its status" {
  HELM_DEPLOYED=2 HELM_HIGHEST=4 inject helm-release-stuck
  [ "$status" -eq 0 ]
  grep -q '^  name: sh.helm.release.v1.cart.v5$' "$STUB_DIR/created.yaml"
  [[ "$(applied_release)" == *',"version":5,"namespace"'* ]] || false
}

@test "helm-release-stuck: inject fails and changes nothing when the release is not deployed" {
  HELM_DEPLOYED= HELM_HIGHEST= inject helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app deploy cart"* ]] || false
  refute_called kubectl "apply"
}

@test "helm-release-stuck: inject fails and changes nothing when the release payload cannot be read" {
  HELM_PAYLOAD=bm90IGd6aXA= inject helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read the release payload"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "create configmap"
}

@test "helm-release-stuck: inject fails and changes nothing when the payload is not in the shape it edits" {
  HELM_PAYLOAD="$(printf '{"name":"cart"}' | gzip -c | base64 | tr -d '\n' | base64 | tr -d '\n')" inject helm-release-stuck
  [ "$status" -ne 0 ]
  [[ "$output" == *"not in the shape"* ]] || false
  refute_called kubectl "apply"
}

@test "helm-release-stuck: resolve removes the pending revision and only that one" {
  RECORD_revision=2 HELM_PENDING=sh.helm.release.v1.cart.v3 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete secret sh.helm.release.v1.cart.v3 --ignore-not-found"
  assert_call_count kubectl 1 "delete secret"
  assert_called kubectl "-n kube-system delete configmap labfault-helm-release-stuck"
}

@test "helm-release-stuck: resolve after a rollback leaves the history and the release alone" {
  helm_history_stub
  HELM_HISTORY="$(release_history '2 superseded' '3 superseded' '4 deployed')" RECORD_revision=2 \
    resolve helm-release-stuck
  [ "$status" -eq 0 ]
  refute_called kubectl "delete secret"
  refute_called helm "rollback"
  assert_called kubectl "-n kube-system delete configmap labfault-helm-release-stuck"
}

@test "helm-release-stuck: resolve after a rollback tidies the leftover pending revision and does not roll back again" {
  helm_history_stub
  HELM_HISTORY="$(release_history '2 superseded' '3 pending-upgrade' '4 deployed')" RECORD_revision=2 \
    HELM_PENDING=sh.helm.release.v1.cart.v3 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete secret sh.helm.release.v1.cart.v3 --ignore-not-found"
  refute_called helm "rollback"
}

@test "helm-release-stuck: resolve rolls back to the recorded revision when the release is still not deployed" {
  helm_history_stub
  HELM_HISTORY="$(release_history '2 superseded' '3 failed')" RECORD_revision=2 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  assert_called helm "-n shop rollback cart 2"
}

@test "helm-release-stuck: resolve says so when the recorded revision is gone from the history" {
  helm_history_stub
  HELM_HISTORY="$(release_history '1 failed')" RECORD_revision=2 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  [[ "$output" == *"cannot be restored"* ]] || false
  refute_called helm "rollback"
  assert_called kubectl "-n kube-system delete configmap labfault-helm-release-stuck"
}

@test "helm-release-stuck: resolve leaves the app as it is when the history is wiped" {
  helm_history_stub
  HELM_HISTORY= RECORD_revision=2 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to restore"* ]] || false
  refute_called helm "rollback"
}

@test "helm-release-stuck: resolve with no record and no helm still removes the pending revision and succeeds" {
  rm "$STUB_BIN/helm"
  if PATH="/usr/bin:/bin" command -v helm >/dev/null; then skip "helm is in a system directory"; fi
  PATH="$STUB_BIN:/usr/bin:/bin" HELM_PENDING=sh.helm.release.v1.cart.v3 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  [[ "$output" == *"helm is not installed"* ]] || false
  assert_called kubectl "delete secret sh.helm.release.v1.cart.v3"
  assert_called kubectl "delete configmap labfault-helm-release-stuck"
}

@test "helm-release-stuck: resolve succeeds when helm and a pending delete both fail" {
  stub_script helm <<'STUB'
exit 1
STUB
  FAIL_ON="delete secret" HELM_PENDING=sh.helm.release.v1.cart.v3 RECORD_revision=2 resolve helm-release-stuck
  [ "$status" -eq 0 ]
  assert_called kubectl "-n kube-system delete configmap labfault-helm-release-stuck"
}

# ── liveness-checks-dependency ───────────────────────────────────────────────

@test "liveness-checks-dependency: inject puts the app on the database, turns the database check on and sets the liveness probe" {
  inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop create secret generic cart-db --from-literal=DATABASE_URL=postgres://appuser:x@lab-postgres-rw.postgres.svc.cluster.local:5432/x"
  assert_called kubectl "-n shop set env deploy/cart --from=secret/cart-db --keys=DATABASE_URL"
  assert_called kubectl "-n shop set env deploy/cart HEALTH_CHECK_DATABASE=true"
  assert_called kubectl '"path":"/spec/template/spec/containers/0/livenessProbe","value":{"httpGet":{"path":"/health","port":"http","scheme":"HTTP"},"initialDelaySeconds":10,"periodSeconds":10,"timeoutSeconds":3,"failureThreshold":3}'
}

@test "liveness-checks-dependency: inject closes the database off only after the app is rolled out on it" {
  inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  health="$(line_of "HEALTH_CHECK_DATABASE=true")"
  rolled="$(line_of "rollout status deploy/cart --timeout=180s")"
  policy="$(line_of "apply -n postgres -f -")"
  restart="$(line_of "rollout restart deploy/cart")"
  [ -n "$health" ] && [ "$health" -lt "$rolled" ] && [ "$rolled" -lt "$policy" ] && [ "$policy" -lt "$restart" ]
}

@test "liveness-checks-dependency: inject leaves a database setting and Secret the app already had" {
  DB_URL_SECRET=old-db DB_SECRET_EXISTS=yes inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  refute_called kubectl "create secret generic"
  refute_called kubectl "--from=secret/"
  assert_called kubectl "HEALTH_CHECK_DATABASE=true"
}

@test "liveness-checks-dependency: inject records the app's settings before it changes anything" {
  DB_URL_SECRET=old-db HEALTH_ENV_NOW=false inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n kube-system create configmap labfault-liveness-checks-dependency"
  assert_called kubectl "--from-literal=policy=db-maintenance-window"
  assert_called kubectl "--from-literal=original-database-secret=old-db"
  assert_called kubectl "--from-literal=original-health-check=false"
  assert_called kubectl '--from-literal=original-probe={"httpGet":{"path":"/health","port":"http"}}'
  [ "$(line_of "create configmap labfault-liveness-checks-dependency")" -lt "$(line_of "set env")" ]
}

@test "liveness-checks-dependency: inject records an app with no database, no health setting and no probe as none" {
  LIVENESS_PROBE="" inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-database-url=none"
  assert_called kubectl "--from-literal=original-health-check=none"
  assert_called kubectl "--from-literal=original-probe=none"
  assert_called kubectl "--from-literal=secret-existed=no"
}

@test "liveness-checks-dependency: the maintenance policy on the database's pods admits every namespace but the app's" {
  : >"$STUB_DIR/applied.yaml"
  inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "apply -n postgres -f -"
  grep -q '^kind: NetworkPolicy$' "$STUB_DIR/applied.yaml"
  grep -q '^  name: db-maintenance-window$' "$STUB_DIR/applied.yaml"
  grep -q '^  namespace: postgres$' "$STUB_DIR/applied.yaml"
  grep -q '^      cnpg.io/cluster: "lab-postgres"$' "$STUB_DIR/applied.yaml"
  grep -q '^    - Ingress$' "$STUB_DIR/applied.yaml"
  grep -q 'operator: NotIn' "$STUB_DIR/applied.yaml"
  grep -q '^                  - shop$' "$STUB_DIR/applied.yaml"
  grep -q '^        - port: 8000$' "$STUB_DIR/applied.yaml"
  if grep -q 'Egress' "$STUB_DIR/applied.yaml"; then return 1; fi
}

@test "liveness-checks-dependency: inject closes the database sessions the app's pods already hold" {
  inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n postgres exec lab-postgres-1 -c postgres -- psql -U postgres -Atc"
  assert_called kubectl "pg_terminate_backend(pid)"
  assert_called kubectl "host(client_addr) in ('10.42.0.5','10.42.1.6')"
  [ "$(line_of "apply -n postgres -f -")" -lt "$(line_of "pg_terminate_backend")" ]
}

@test "liveness-checks-dependency: inject keeps going when the sessions cannot be closed" {
  PG_FAIL=1 inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "rollout restart deploy/cart"
}

@test "liveness-checks-dependency: inject restarts the pods so they meet the closed database, and starts traffic" {
  inject liveness-checks-dependency
  assert_called kubectl "-n shop rollout restart deploy/cart"
  assert_called kubectl "delete job traffic-k6"
  grep -q 'http://cart.shop.svc.cluster.local:8080/' "$STUB_DIR/applied.yaml"
}

@test "liveness-checks-dependency: inject refuses an image without the database health check, and undoes itself" {
  VERSION_BODY='{"app":"cart","features":["database"]}' inject liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app build cart && labctl app deploy cart"* ]] || false
  [[ "$output" == *"Undoing the change"* ]] || false
  if grep -q 'kind: NetworkPolicy' "$STUB_DIR/applied.yaml" 2>/dev/null; then return 1; fi
  assert_call_count kubectl 0 "rollout restart"
  assert_called kubectl "delete configmap labfault-liveness-checks-dependency"
}

@test "liveness-checks-dependency: inject refuses an image that predates /version features" {
  VERSION_BODY='{"app":"cart","version":"1.0.0"}' inject liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"predates it"* ]] || false
}

@test "liveness-checks-dependency: inject undoes itself when the app does not finish rolling out" {
  FAIL_ON="rollout status" inject liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not finish rolling out"* ]] || false
  [[ "$output" == *"Undoing the change"* ]] || false
  assert_call_count kubectl 0 "rollout restart"
}

@test "liveness-checks-dependency: inject stops before changing anything when there is no database" {
  PG_PRIMARY="" inject liveness-checks-dependency
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl platform up data/postgres"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "create configmap"
}

@test "liveness-checks-dependency: a second inject changes nothing" {
  RECORD_policy=db-maintenance-window MAINT_POLICY=yes HEALTH_ENV_NOW=true inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "liveness-checks-dependency: injecting again after the policy was removed keeps what the first inject recorded" {
  RECORD_policy=db-maintenance-window RECORD_original_database_url=none RECORD_original_health_check=none \
    RECORD_original_probe='{"httpGet":{"path":"/health","port":"http"}}' RECORD_secret_existed=no \
    HEALTH_ENV_NOW=true DB_URL_SECRET=cart-db inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-health-check=none"
  assert_called kubectl "--from-literal=original-database-secret="
  assert_called kubectl "--from-literal=secret-existed=no"
  assert_called kubectl "--from-literal=original-probe={\"httpGet\":{\"path\":\"/health\",\"port\":\"http\"}}"
  assert_called kubectl "apply -n postgres -f -"
  grep -q '^  name: db-maintenance-window$' "$STUB_DIR/applied.yaml"
}

@test "liveness-checks-dependency: inject says nothing about probes or the database" {
  inject liveness-checks-dependency
  [ "$status" -eq 0 ]
  case "$output" in
    *iveness* | *probe* | *atabase* | *HEALTH* | *olicy* | *aintenance*) echo "gives the cause away: $output"; return 1 ;;
  esac
}

@test "liveness-checks-dependency: resolve removes the policy and puts back the probe, the health setting and the database setting" {
  RECORD_policy=db-maintenance-window RECORD_secret=cart-db RECORD_secret_existed=no \
    RECORD_original_database_url=none RECORD_original_health_check=none \
    RECORD_original_probe='{"httpGet":{"path":"/health","port":"http"}}' resolve liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "delete networkpolicy db-maintenance-window -n postgres --ignore-not-found"
  assert_called kubectl "-n shop set env deploy/cart DATABASE_URL-"
  assert_called kubectl "-n shop set env deploy/cart HEALTH_CHECK_DATABASE-"
  assert_called kubectl '"op":"add","path":"/spec/template/spec/containers/0/livenessProbe","value":{"httpGet":{"path":"/health","port":"http"}}'
  assert_called kubectl "-n shop delete secret cart-db --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-liveness-checks-dependency"
}

@test "liveness-checks-dependency: resolve puts back the database setting the app had and keeps its Secret" {
  RECORD_policy=db-maintenance-window RECORD_secret=cart-db RECORD_secret_existed=yes \
    RECORD_original_database_secret=old-db RECORD_original_database_url=none \
    RECORD_original_health_check=false RECORD_original_probe='{"httpGet":{"path":"/ready","port":"http"}}' \
    resolve liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart --from=secret/old-db --keys=DATABASE_URL"
  assert_called kubectl "-n shop set env deploy/cart HEALTH_CHECK_DATABASE=false"
  assert_called kubectl '"value":{"httpGet":{"path":"/ready","port":"http"}}'
  refute_called kubectl "delete secret"
}

@test "liveness-checks-dependency: resolve puts back a plain DATABASE_URL the app had" {
  RECORD_policy=db-maintenance-window RECORD_secret_existed=yes RECORD_original_database_url=postgres://a@db/x \
    RECORD_original_health_check=none RECORD_original_probe=none resolve liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart DATABASE_URL=postgres://a@db/x"
}

@test "liveness-checks-dependency: resolve removes a probe the app did not have" {
  RECORD_policy=db-maintenance-window RECORD_secret_existed=yes RECORD_original_database_url=none \
    RECORD_original_health_check=none RECORD_original_probe=none resolve liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl '"op":"remove","path":"/spec/template/spec/containers/0/livenessProbe"'
}

@test "liveness-checks-dependency: resolve succeeds when the policy, the probe and the settings are already gone" {
  FAIL_ON="delete networkpolicy" RECORD_policy=db-maintenance-window RECORD_secret_existed=no RECORD_secret=cart-db \
    RECORD_original_database_url=none RECORD_original_health_check=none \
    RECORD_original_probe='{"httpGet":{"path":"/health","port":"http"}}' resolve liveness-checks-dependency
  [ "$status" -eq 0 ]
  assert_called kubectl "-n kube-system delete configmap labfault-liveness-checks-dependency"
}

@test "liveness-checks-dependency: resolve removes only its own policy from the Postgres namespace" {
  RECORD_policy=db-maintenance-window RECORD_secret=cart-db RECORD_secret_existed=no \
    RECORD_original_database_url=none RECORD_original_health_check=none RECORD_original_probe=none \
    resolve liveness-checks-dependency
  assert_called kubectl "delete networkpolicy db-maintenance-window -n postgres --ignore-not-found"
  refute_called kubectl "patch cluster"
  refute_called kubectl "delete cluster"
  refute_called kubectl "-n postgres exec"
  refute_called kubectl "-n postgres delete"
}

@test "liveness-checks-dependency: resolve with no record leaves the app alone and says how to put it back" {
  resolve liveness-checks-dependency
  [ "$status" -eq 0 ]
  [[ "$output" == *"No record"* ]] || false
  [[ "$output" == *"kubectl -n postgres delete networkpolicy db-maintenance-window"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "patch"
  refute_called kubectl "delete networkpolicy"
}

@test "liveness-checks-dependency: resolve stops the traffic inject started" {
  resolve liveness-checks-dependency
  assert_called kubectl "delete job traffic-k6"
}

# ── stale-upstream-ip ─────────────────────────────────────────────────────────

@test "stale-upstream-ip: inject runs the upstream on the echo-server image behind a headless Service" {
  IMAGE=registry.lab:5000/echo-server:v2 inject stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "-n echo-server get deploy echo-server"
  grep -q 'image: registry.lab:5000/echo-server:v2' "$STUB_DIR/applied.yaml"
  grep -q 'clusterIP: None' "$STUB_DIR/applied.yaml"
  grep -q 'name: inventory' "$STUB_DIR/applied.yaml"
}

@test "stale-upstream-ip: inject points the app at the upstream by name and has it resolve once, recording what was there" {
  inject stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "set env deploy/cart UPSTREAM_URL=http://inventory.shop.svc.cluster.local:8080/ UPSTREAM_RESOLVE=once"
  assert_called kubectl "--from-literal=original-url=none"
  assert_called kubectl "--from-literal=original-resolve=none"
}

@test "stale-upstream-ip: inject records the settings the app already had" {
  UPSTREAM_NOW=http://other.shop:9000/ RESOLVE_NOW=per-request inject stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-url=http://other.shop:9000/"
  assert_called kubectl "--from-literal=original-resolve=per-request"
}

@test "stale-upstream-ip: inject redeploys the upstream only after the app is up with it, and waits for the old pod to go" {
  FAULT_WAIT_SECONDS=3 inject stale-upstream-ip
  [ "$status" -eq 0 ]
  applied="$(line_of '-n shop apply -f -')"
  env_set="$(line_of 'set env deploy/cart UPSTREAM_URL')"
  asked="$(calls_for kubectl | grep -n 'cart-abc:8080/proxy/' | grep -v 'proxy/version' | head -1 | cut -d: -f1)"
  restarted="$(line_of 'rollout restart deploy/inventory')"
  [ -n "$asked" ] && [ -n "$restarted" ]
  [ "$applied" -lt "$env_set" ]
  [ "$env_set" -lt "$asked" ]
  [ "$asked" -lt "$restarted" ]
  assert_called kubectl "get pods -l app=inventory"
}

@test "stale-upstream-ip: inject starts traffic so the errors show" {
  inject stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "traffic"
}

@test "stale-upstream-ip: a second inject changes nothing" {
  RECORD_upstream=inventory RESOLVE_NOW=once UPSTREAM_EXISTS=yes inject stale-upstream-ip
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "apply"
  refute_called kubectl "rollout restart"
}

@test "stale-upstream-ip: inject keeps the recorded originals when run again after a fix" {
  RECORD_upstream=inventory RECORD_original_url=http://other.shop:9000/ RECORD_original_resolve=none \
    RESOLVE_NOW=per-request UPSTREAM_NOW=http://inventory.shop.svc.cluster.local:8080/ inject stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-url=http://other.shop:9000/"
  assert_called kubectl "--from-literal=original-resolve=none"
}

@test "stale-upstream-ip: inject refuses to overwrite an inventory it did not create" {
  UPSTREAM_EXISTS=yes inject stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"already has a Deployment or Service named inventory"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "set env"
}

@test "stale-upstream-ip: inject changes nothing and says to rebuild when the app's image cannot resolve once" {
  VERSION_BODY='{"features":["database"]}' inject stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app build cart && labctl app deploy cart"* ]] || false
  refute_called kubectl "-n shop apply -f -"
  refute_called kubectl "set env"
  refute_called kubectl "create configmap"
}

@test "stale-upstream-ip: inject stops when there is no echo-server image to run the upstream from" {
  IMAGE="" inject stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"labctl app deploy echo-server"* ]] || false
  refute_called kubectl "-n shop apply -f -"
}

@test "stale-upstream-ip: inject undoes itself when the app never answers 200 with its upstream in place" {
  RECORD_upstream=inventory RECORD_original_url=none RECORD_original_resolve=none POD_GET=bad FAULT_WAIT_SECONDS=6 inject stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not answer 200"* ]] || false
  assert_called kubectl "-n shop delete deploy,svc inventory --ignore-not-found"
  refute_called kubectl "rollout restart deploy/inventory"
}

@test "stale-upstream-ip: inject undoes itself when the upstream's old address is held by another pod" {
  RECORD_upstream=inventory RECORD_original_url=none RECORD_original_resolve=none ALL_POD_IPS="10.42.0.3 10.42.0.5" inject stale-upstream-ip
  [ "$status" -ne 0 ]
  [[ "$output" == *"10.42.0.5"* ]] || false
  assert_called kubectl "-n shop delete deploy,svc inventory --ignore-not-found"
}

@test "stale-upstream-ip: inject undoes itself when the upstream does not become ready" {
  RECORD_upstream=inventory RECORD_original_url=none RECORD_original_resolve=none FAIL_ON="rollout status deploy/inventory" inject stale-upstream-ip
  [ "$status" -ne 0 ]
  assert_called kubectl "-n shop delete deploy,svc inventory --ignore-not-found"
  refute_called kubectl "set env deploy/cart UPSTREAM_URL=http"
}

@test "stale-upstream-ip: resolve puts back an app that had no upstream and removes what inject made" {
  RECORD_upstream=inventory RECORD_original_url=none RECORD_original_resolve=none RESOLVE_NOW=once \
    resolve stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL- UPSTREAM_RESOLVE-"
  assert_called kubectl "-n shop delete deploy,svc inventory --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-stale-upstream-ip"
  assert_called kubectl "delete prometheusrule labfault-stale-upstream-ip labfault-silent -n monitoring"
}

@test "stale-upstream-ip: resolve restores the exact settings the app had" {
  RECORD_upstream=inventory RECORD_original_url=http://other.shop:9000/ RECORD_original_resolve=per-request \
    resolve stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL=http://other.shop:9000/ UPSTREAM_RESOLVE=per-request"
}

@test "stale-upstream-ip: resolve after a hand fix with a Service of the learner's own removes it too" {
  UPSTREAM_SVCS="inventory inventory-stable" RECORD_upstream=inventory RECORD_original_url=none \
    RECORD_original_resolve=none RESOLVE_NOW=per-request resolve stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete svc inventory-stable --ignore-not-found"
  assert_called kubectl "-n shop delete deploy,svc inventory --ignore-not-found"
}

@test "stale-upstream-ip: resolve restores the app before it takes the upstream away" {
  RECORD_upstream=inventory RECORD_original_url=none RECORD_original_resolve=none resolve stale-upstream-ip
  [ "$status" -eq 0 ]
  [ "$(line_of 'set env deploy/cart')" -lt "$(line_of 'delete deploy,svc inventory')" ]
}

@test "stale-upstream-ip: resolve survives a failing kubectl for every step but still forgets the record" {
  FAIL_ON="-n shop" RECORD_upstream=inventory RECORD_original_url=none RECORD_original_resolve=none \
    resolve stale-upstream-ip
  [ "$status" -eq 0 ]
  assert_called kubectl "-n kube-system delete configmap labfault-stale-upstream-ip"
}

@test "stale-upstream-ip: resolve with no record leaves the app's settings and says how to remove them" {
  resolve stale-upstream-ip
  [ "$status" -eq 0 ]
  [[ "$output" == *"set env deploy/cart UPSTREAM_URL- UPSTREAM_RESOLVE-"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "delete deploy"
}

# ── configmap-mount-shadows-dir ───────────────────────────────────────────────

@test "configmap-mount-shadows-dir: inject adds the settings ConfigMap and mounts it over /app" {
  inject configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  grep -q '^  name: cart-settings$' "$STUB_DIR/applied.yaml"
  assert_called kubectl '"configMap":{"name":"cart-settings"}'
  assert_called kubectl '"mountPath":"/app"'
}

@test "configmap-mount-shadows-dir: inject records the ConfigMap, the volume and what /app held" {
  APP_DIR_LS="$(printf 'app\nstatic')" inject configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=settings-configmap=cart-settings"
  assert_called kubectl "--from-literal=settings-volume=settings"
  assert_called kubectl "--from-literal=known-file=app"
  assert_called kubectl "--from-literal=config-key=config.yaml"
}

@test "configmap-mount-shadows-dir: a second inject changes nothing" {
  SETTINGS_IN_USE=settings inject configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "configmap-mount-shadows-dir: inject leaves a ConfigMap of that name that is not its own alone" {
  EXISTING_SETTINGS=1 inject configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-settings already exists"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "configmap-mount-shadows-dir: inject changes nothing when /app holds nothing to hide" {
  APP_DIR_LS="" inject configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing in /app"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "configmap-mount-shadows-dir: inject changes nothing when no pod is running to read /app from" {
  RUNNING_PODS="" inject configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"no pod of shop/cart is running"* ]] || false
  refute_called kubectl "patch"
}

@test "configmap-mount-shadows-dir: inject returns once a pod fails to start" {
  WAITING="cart-new CrashLoopBackOff" FAULT_WAIT_SECONDS=30 inject configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  refute_called kubectl "delete configmap cart-settings"
}

@test "configmap-mount-shadows-dir: inject undoes itself when no pod fails to start" {
  WAITING="cart-abc " FAULT_WAIT_SECONDS=3 inject configmap-mount-shadows-dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not fail to start"* ]] || false
  assert_called kubectl "-n shop delete configmap cart-settings --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-configmap-mount-shadows-dir"
}

@test "configmap-mount-shadows-dir: resolve removes the volume, every mount of it and the ConfigMap" {
  SETTINGS_VOLUMES="$(printf 'tmp|\nsettings|cart-settings')" SETTINGS_MOUNTS="$(printf 'settings\ntmp\nsettings')" \
    resolve configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  calls_for kubectl | grep -qF -- '-n shop patch deploy cart --type=json -p [{"op":"remove","path":"/spec/template/spec/containers/0/volumeMounts/2"},{"op":"remove","path":"/spec/template/spec/containers/0/volumeMounts/0"},{"op":"remove","path":"/spec/template/spec/volumes/1"}]'
  assert_called kubectl "-n shop delete configmap cart-settings --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-configmap-mount-shadows-dir"
}

@test "configmap-mount-shadows-dir: resolve follows the recorded ConfigMap name" {
  RECORD_settings_configmap=cart-config2 SETTINGS_VOLUMES="settings|cart-config2" SETTINGS_MOUNTS=settings \
    resolve configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  assert_called kubectl '"path":"/spec/template/spec/volumes/0"'
  assert_called kubectl "-n shop delete configmap cart-config2 --ignore-not-found"
}

@test "configmap-mount-shadows-dir: resolve after the volume was removed by hand patches nothing and still removes the ConfigMap" {
  SETTINGS_VOLUMES="tmp|" SETTINGS_MOUNTS=tmp resolve configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  refute_called kubectl "patch deploy"
  assert_called kubectl "-n shop delete configmap cart-settings --ignore-not-found"
  assert_called kubectl "-n kube-system delete configmap labfault-configmap-mount-shadows-dir"
}

@test "configmap-mount-shadows-dir: resolve leaves the other volumes alone" {
  SETTINGS_VOLUMES="$(printf 'tmp|\nsettings|cart-settings')" SETTINGS_MOUNTS="$(printf 'tmp\nsettings')" \
    resolve configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  refute_called kubectl '"path":"/spec/template/spec/volumes/0"'
  refute_called kubectl 'volumeMounts/0"'
}

@test "configmap-mount-shadows-dir: resolve succeeds when the patch is refused" {
  FAIL_ON="patch deploy" SETTINGS_VOLUMES="settings|cart-settings" SETTINGS_MOUNTS=settings \
    resolve configmap-mount-shadows-dir
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete configmap cart-settings --ignore-not-found"
}

# ── dns-search-list-overridden ────────────────────────────────────────────────

dns_short=http://echo-server.echo-server:8080/
dns_override='{"nameservers":["10.43.0.10"],"options":[{"name":"ndots","value":"1"}],"searches":["cluster.local"]}'

@test "dns-search-list-overridden: inject calls the upstream by its short name and gives the pods a search list of cluster.local only" {
  inject dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL=$dns_short"
  assert_called kubectl '"path":"/spec/template/spec/dnsPolicy","value":"None"'
  assert_called kubectl '"nameservers":\["10.43.0.10"\],"searches":\["cluster.local"\],"options":\[{"name":"ndots","value":"1"}\]'
}

@test "dns-search-list-overridden: inject records the resolver settings and the upstream as they were" {
  DNS_POLICY_NOW=ClusterFirstWithHostNet DNS_CONFIG_NOW='{"options":[{"name":"timeout","value":"2"}]}' \
    UPSTREAM_NOW=http://payments.shop.svc:9000/ inject dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=nameserver=10.43.0.10 --from-literal=original-dns-policy=ClusterFirstWithHostNet --from-literal=original-dns-config={\"options\":\\[{\"name\":\"timeout\",\"value\":\"2\"}\\]} --from-literal=original-upstream=http://payments.shop.svc:9000/ --from-literal=upstream=$dns_short"
}

@test "dns-search-list-overridden: inject records a Deployment with no override and no upstream as none" {
  inject dns-search-list-overridden
  assert_called kubectl "--from-literal=original-dns-policy=ClusterFirst --from-literal=original-dns-config=none --from-literal=original-upstream=none"
}

@test "dns-search-list-overridden: inject stops, before changing anything, when the cluster DNS Service cannot be read" {
  KUBE_DNS_IP=none inject dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"kubectl -n kube-system get svc kube-dns"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "dns-search-list-overridden: inject undoes itself when the app does not report an upstream" {
  RECORD_nameserver=10.43.0.10 RECORD_original_dns_policy=ClusterFirst RECORD_original_dns_config=none \
    RECORD_original_upstream=none READY_BODY='{"status":"ready"}' inject dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not call an upstream"* ]] || false
  [[ "$output" == *"labctl app build cart && labctl app deploy cart"* ]] || false
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL-"
  assert_called kubectl "delete configmap labfault-dns-search-list-overridden"
}

@test "dns-search-list-overridden: inject undoes itself when the rollout does not finish" {
  FAIL_ON="rollout status" inject dns-search-list-overridden
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not finish rolling out"* ]] || false
  assert_called kubectl "delete configmap labfault-dns-search-list-overridden"
}

@test "dns-search-list-overridden: inject asks a new pod, not one still terminating after the rollout" {
  RUNNING_PODS="cart-old 2026-10-29T10:29:20Z
cart-abc " inject dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl "get --raw /api/v1/namespaces/shop/pods/cart-abc:8080/proxy/ready"
}

@test "dns-search-list-overridden: a second inject changes nothing" {
  DNS_POLICY_NOW=None RECORD_nameserver=10.43.0.10 inject dns-search-list-overridden
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "dns-search-list-overridden: inject after a hand fix keeps the originals it recorded" {
  RECORD_nameserver=10.43.0.10 RECORD_original_dns_policy=ClusterFirstWithHostNet RECORD_original_dns_config=none \
    RECORD_original_upstream=http://payments.shop.svc:9000/ inject dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl "--from-literal=original-dns-policy=ClusterFirstWithHostNet --from-literal=original-dns-config=none --from-literal=original-upstream=http://payments.shop.svc:9000/"
}

@test "dns-search-list-overridden: the lines inject prints do not name the cause" {
  inject dns-search-list-overridden
  [[ "$output" != *dns* ]] && [[ "$output" != *DNS* ]] && [[ "$output" != *resolv* ]] && [[ "$output" != *search* ]] || false
}

@test "dns-search-list-overridden: resolve puts back the recorded policy, drops the override and the upstream it set" {
  DNS_POLICY_NOW=None DNS_CONFIG_NOW="$dns_override" RECORD_nameserver=10.43.0.10 RECORD_original_dns_policy=ClusterFirst \
    RECORD_original_dns_config=none RECORD_original_upstream=none resolve dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl '"path":"/spec/template/spec/dnsPolicy","value":"ClusterFirst"},{"op":"remove","path":"/spec/template/spec/dnsConfig"}'
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL-"
}

@test "dns-search-list-overridden: resolve puts back the dnsConfig and the upstream the app had" {
  DNS_POLICY_NOW=None DNS_CONFIG_NOW="$dns_override" RECORD_nameserver=10.43.0.10 RECORD_original_dns_policy=ClusterFirstWithHostNet \
    RECORD_original_dns_config='{"options":[{"name":"timeout","value":"2"}]}' \
    RECORD_original_upstream=http://payments.shop.svc:9000/ resolve dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl '"value":"ClusterFirstWithHostNet"},{"op":"add","path":"/spec/template/spec/dnsConfig","value":{"options":\[{"name":"timeout","value":"2"}\]}}'
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL=http://payments.shop.svc:9000/"
}

@test "dns-search-list-overridden: resolve after the override was removed by hand removes nothing that is gone" {
  RECORD_nameserver=10.43.0.10 RECORD_original_dns_policy=ClusterFirst RECORD_original_dns_config=none \
    RECORD_original_upstream=none resolve dns-search-list-overridden
  [ "$status" -eq 0 ]
  refute_called kubectl '"op":"remove"'
  assert_called kubectl '"path":"/spec/template/spec/dnsPolicy","value":"ClusterFirst"}'
  assert_called kubectl "-n kube-system delete configmap labfault-dns-search-list-overridden --ignore-not-found"
}

@test "dns-search-list-overridden: resolve after the upstream was switched to the full name puts the recorded one back" {
  DNS_POLICY_NOW=None DNS_CONFIG_NOW="$dns_override" UPSTREAM_NOW=http://echo-server.echo-server.svc.cluster.local:8080/ \
    RECORD_nameserver=10.43.0.10 RECORD_original_dns_policy=ClusterFirst RECORD_original_dns_config=none \
    RECORD_original_upstream=http://echo-server.echo-server.svc.cluster.local:8080/ resolve dns-search-list-overridden
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop set env deploy/cart UPSTREAM_URL=http://echo-server.echo-server.svc.cluster.local:8080/"
}

@test "dns-search-list-overridden: resolve with no record leaves the Deployment alone and says how to restore it" {
  DNS_POLICY_NOW=None DNS_CONFIG_NOW="$dns_override" resolve dns-search-list-overridden
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving its DNS settings and upstream in place"* ]] || false
  refute_called kubectl "patch deploy"
  refute_called kubectl "set env"
}

@test "dns-search-list-overridden: resolve stops the traffic inject started" {
  resolve dns-search-list-overridden
  assert_called kubectl "delete job traffic-k6"
}

# ── pvc-pending ───────────────────────────────────────────────────────────────

@test "pvc-pending: inject asks for a class the cluster does not have and mounts the claim" {
  inject pvc-pending
  [ "$status" -eq 0 ]
  grep -q '^  name: cart-uploads$' "$STUB_DIR/applied.yaml"
  grep -q '^  storageClassName: gp3$' "$STUB_DIR/applied.yaml"
  assert_called kubectl '"persistentVolumeClaim":{"claimName":"cart-uploads"}'
  assert_called kubectl '"mountPath":"/var/lib/uploads"'
  assert_called kubectl "--from-literal=storage-class=gp3"
}

@test "pvc-pending: inject skips a class name the cluster already has" {
  CLASSES_NOW="$(printf 'storageclass.storage.k8s.io/gp3\nstorageclass.storage.k8s.io/local-path')" inject pvc-pending
  [ "$status" -eq 0 ]
  grep -q '^  storageClassName: premium-rwo$' "$STUB_DIR/applied.yaml"
}

@test "pvc-pending: inject changes nothing when there is no class to fix the claim with" {
  CLASSES_NOW="" inject pvc-pending
  [ "$status" -ne 0 ]
  [[ "$output" == *"no StorageClass"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "pvc-pending: a second inject changes nothing" {
  RECORD_storage_class=gp3 CLAIM_CLASS=gp3 inject pvc-pending
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "delete"
}

@test "pvc-pending: inject after a hand fix puts the lab back first" {
  RECORD_claim=cart-uploads RECORD_volume=uploads RECORD_mount_dir=/var/lib/uploads RECORD_storage_class=gp3 \
    CLAIM_CLASS=local-path inject pvc-pending
  [ "$status" -eq 0 ]
  [ "$(line_of 'delete pvc cart-uploads')" -lt "$(line_of 'patch deploy cart --type=strategic')" ]
}

@test "pvc-pending: inject leaves a claim of that name that is not its own alone" {
  CLAIM_CLASS=local-path inject pvc-pending
  [ "$status" -ne 0 ]
  [[ "$output" == *"cart-uploads already exists"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "delete"
}

@test "pvc-pending: inject undoes itself when no pod is left waiting" {
  FAULT_WAIT_SECONDS=2 inject pvc-pending
  [ "$status" -ne 0 ]
  [[ "$output" == *"no new pod"* ]] || false
  assert_called kubectl "-n kube-system delete configmap labfault-pvc-pending"
}

@test "pvc-pending: inject changes nothing when the app has a volume of that name or path" {
  RELEASE_VOLUMES="uploads|" inject pvc-pending
  [[ "$status" -ne 0 && "$output" == *"already has a volume"* ]] || false
  RELEASE_MOUNTS="data|/var/lib/uploads/" inject pvc-pending
  [[ "$status" -ne 0 && "$output" == *"already has a volume"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "inject changes nothing when it cannot tell what the app had before" {
  CLAIMS_NOW=unknown inject pvc-pending
  [[ "$status" -ne 0 && "$output" == *"could not list"* ]] || false
  CONFIGS_NOW=unknown inject config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"could not list"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "resolve removes only the fault's own object when it cannot tell what the app had before" {
  RECORD_claim=cart-uploads RECORD_volume=uploads RECORD_mount_dir=/var/lib/uploads RECORD_claims_before="" \
    RELEASE_VOLUMES="data|cart-data" RELEASE_MOUNTS="data|/var/lib/uploads" resolve pvc-pending
  assert_called kubectl "-n shop delete pvc cart-uploads --ignore-not-found"
  refute_called kubectl "delete pvc cart-data "
  RECORD_upstream=pricing RECORD_settings=cart-settings RECORD_configs_before="" \
    CONFIG_READS="cart-settings cart-flags" ENV_FROM="cart-flags" resolve config-change-not-live
  assert_called kubectl "-n shop delete configmap cart-settings --ignore-not-found"
  refute_called kubectl "delete configmap cart-flags"
  refute_called kubectl '"path":"/spec/template/spec/containers/0/envFrom/0"'
}

pvc_record() {
  export RECORD_claim=cart-uploads RECORD_volume=uploads RECORD_mount_dir=/var/lib/uploads RECORD_storage_class=gp3
  export RECORD_claims_before=none
}

@test "pvc-pending: resolve removes the volume, its mount, the claim and a class made as the fix" {
  pvc_record
  RELEASE_VOLUMES="$(printf 'tmp|\nuploads|cart-uploads')" RELEASE_MOUNTS="$(printf 'tmp|/tmp\nuploads|/var/lib/uploads')" \
    resolve pvc-pending
  [ "$status" -eq 0 ]
  assert_called kubectl '-n shop patch deploy cart --type=json -p .{"op":"remove","path":"/spec/template/spec/containers/0/volumeMounts/1"},{"op":"remove","path":"/spec/template/spec/volumes/1"}'
  assert_called kubectl "-n shop delete pvc cart-uploads --ignore-not-found"
  assert_called kubectl "delete storageclass gp3 --ignore-not-found"
}

@test "pvc-pending: resolve follows a hand fix that used another volume and claim" {
  pvc_record
  for path in /var/lib/uploads /var/lib/uploads/; do
    reset_calls
    RELEASE_VOLUMES="data|cart-data2" RELEASE_MOUNTS="data|$path" resolve pvc-pending
    [ "$status" -eq 0 ] || { echo "$path: $output"; return 1; }
    assert_called kubectl '"path":"/spec/template/spec/volumes/0"' || { echo "$path"; return 1; }
    assert_called kubectl "-n shop delete pvc cart-data2 --ignore-not-found" || { echo "$path"; return 1; }
    assert_called kubectl "-n shop delete pvc cart-uploads --ignore-not-found"
  done
}

@test "pvc-pending: resolve never deletes a claim the app had before" {
  pvc_record
  RECORD_claims_before="cart-data other" RELEASE_VOLUMES="data|cart-data" RELEASE_MOUNTS="data|/var/lib/uploads" \
    resolve pvc-pending
  [ "$status" -eq 0 ]
  refute_called kubectl "delete pvc cart-data "
}

@test "pvc-pending: resolve after a rollback patches nothing and still removes the claim" {
  pvc_record
  RELEASE_VOLUMES="tmp|" RELEASE_MOUNTS="tmp|/tmp" resolve pvc-pending
  [ "$status" -eq 0 ]
  refute_called kubectl "patch deploy"
  assert_called kubectl "-n shop delete pvc cart-uploads --ignore-not-found"
}

@test "pvc-pending: resolve with no record says how to go back and deletes no claim" {
  resolve pvc-pending
  [ "$status" -eq 0 ]
  [[ "$output" == *"rollout undo deploy/cart"* ]] || false
  refute_called kubectl "delete pvc"
  refute_called kubectl "delete storageclass"
}

# ── volume-permission-denied ──────────────────────────────────────────────────

@test "volume-permission-denied: inject restores the archive as root before the release goes out" {
  inject volume-permission-denied
  [ "$status" -eq 0 ]
  grep -q '^  name: cart-archive$' "$STUB_DIR/applied.yaml"
  grep -q '^    volumeType: local$' "$STUB_DIR/applied.yaml"
  grep -q '^  name: cart-archive-restore$' "$STUB_DIR/applied.yaml"
  grep -q 'chown -R 0:0 "/var/lib/archive"' "$STUB_DIR/applied.yaml"
  [ "$(line_of 'wait --for=jsonpath={.status.phase}=Succeeded pod/cart-archive-restore')" -lt "$(line_of 'patch deploy cart --type=strategic')" ]
  assert_called kubectl "-n shop delete pod cart-archive-restore"
}

@test "volume-permission-denied: the release takes the fsGroup out and writes as a user that is not root" {
  inject volume-permission-denied
  [ "$status" -eq 0 ]
  for part in 'fsGroup: null' 'type: Recreate' 'runAsNonRoot: true' 'runAsUser: 10001' \
    'mountPath: /var/lib/archive' 'claimName: cart-archive' '- name: archiver'; do
    grep -qF -- "$part" "$STUB_LOG" || { echo "missing: $part"; return 1; }
  done
  ! grep -F '${' "$STUB_LOG" || { echo "a placeholder was left"; return 1; }
}

@test "volume-permission-denied: inject records what the app had before" {
  CLAIMS_NOW="cart-data" POD_VOLUMES="tmp data" POD_CONTAINERS="cart proxy" POD_INITS="setup" inject volume-permission-denied
  [ "$status" -eq 0 ]
  for kv in claims-before=cart-data "volumes-before=tmp data" "containers-before=cart proxy" inits-before=setup \
    'original-security={"fsGroup":65534,"runAsUser":65534}' 'original-strategy={"type":"RollingUpdate"}'; do
    assert_called kubectl "--from-literal=$kv" || { echo "$kv"; return 1; }
  done
}

@test "volume-permission-denied: a second inject changes nothing" {
  RECORD_claim=cart-archive RECORD_inits_before=none ARCHIVE_STATE="|10001|cart-archive|" inject volume-permission-denied
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  RECORD_claim=cart-archive RECORD_inits_before=setup ARCHIVE_STATE="|10001|cart-archive|setup" inject volume-permission-denied
  [[ "$status" -eq 0 && "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "delete"
}

@test "volume-permission-denied: inject after a hand fix puts the lab back first" {
  archive_record
  for state in "10001|10001|cart-archive|" "|0|cart-archive|" "|10001|cart-archive|archive-owner" "|||"; do
    reset_calls
    ARCHIVE_STATE="$state" inject volume-permission-denied
    [ "$status" -eq 0 ] || { echo "$state: $output"; return 1; }
    [ "$(line_of 'delete pvc cart-archive')" -lt "$(line_of 'patch deploy cart --type=strategic')" ] || { echo "$state"; return 1; }
  done
}

@test "volume-permission-denied: inject stops when an earlier run cannot be undone" {
  archive_record
  ARCHIVE_STATE="10001|10001|cart-archive|" FAIL_ON="delete pvc cart-archive" inject volume-permission-denied
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not be undone"* ]] || false
  refute_called kubectl "create configmap"
  refute_called kubectl "patch deploy cart --type=strategic"
}

@test "volume-permission-denied: inject changes nothing when a name is taken or the lab cannot be read" {
  CLAIMS_NOW="cart-archive" inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"already has a claim named cart-archive"* ]] || false
  POD_VOLUMES="tmp archive" inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"already has"* ]] || false
  POD_CONTAINERS="cart archiver" inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"already has"* ]] || false
  CLAIMS_NOW=unknown inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"could not read"* ]] || false
  DEFAULT_CLASS="" inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"no default StorageClass"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "volume-permission-denied: inject undoes itself when the restore or the symptom does not come" {
  FAIL_ON="pod/cart-archive-restore" inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"could not be restored"* ]] || false
  refute_called kubectl "patch deploy cart --type=strategic"
  assert_called kubectl "-n kube-system delete configmap labfault-volume-permission-denied"
  reset_calls
  stub_command sleep
  FAULT_WAIT_SECONDS=1 inject volume-permission-denied
  [[ "$status" -ne 0 && "$output" == *"did not show the symptom"* ]] || false
  assert_called kubectl "-n kube-system delete configmap labfault-volume-permission-denied"
  ARCHIVER_LOG="sh: can't create /var/lib/archive/last-write: Permission denied" FAULT_WAIT_SECONDS=1 inject volume-permission-denied
  [ "$status" -eq 0 ]
}

archive_record() {
  export RECORD_claim=cart-archive RECORD_containers_before=cart RECORD_volumes_before=tmp RECORD_inits_before=none
  export RECORD_claims_before=none RECORD_replicas=1
  export RECORD_original_security='{"fsGroup":65534,"runAsUser":65534}' RECORD_original_strategy='{"type":"RollingUpdate"}'
}

@test "volume-permission-denied: resolve takes the release off and restores the security context and strategy" {
  archive_record
  POD_PARTS="$(printf 'containers|0|cart\nmounts|containers|0|0|tmp\ncontainers|1|archiver\nmounts|containers|1|0|archive\nvolumes|0|tmp|\nvolumes|1|archive|cart-archive')" \
    POD_SECURITY='{"runAsUser":65534}' STRATEGY_NOW='{"type":"Recreate"}' resolve volume-permission-denied
  [ "$status" -eq 0 ]
  calls_for kubectl | grep -qF -- '-n shop patch deploy cart --type=json -p [{"op":"remove","path":"/spec/template/spec/containers/1"},{"op":"remove","path":"/spec/template/spec/volumes/1"},{"op":"add","path":"/spec/template/spec/securityContext","value":{"fsGroup":65534,"runAsUser":65534}},{"op":"add","path":"/spec/strategy","value":{"type":"RollingUpdate"}}]'
  assert_called kubectl "-n shop delete pvc cart-archive --ignore-not-found"
}

@test "volume-permission-denied: resolve follows a hand fix that added an init container, a mount and a claim" {
  archive_record
  export RECORD_inits_before=setup
  POD_PARTS="$(printf 'containers|0|archiver\nmounts|containers|0|0|data\ncontainers|1|cart\nmounts|containers|1|0|data\nmounts|containers|1|1|tmp\nmounts|containers|1|2|data\ninitContainers|0|setup\nmounts|initContainers|0|0|data\ninitContainers|1|archive-owner\nmounts|initContainers|1|0|data\nvolumes|0|data|cart-data2\nvolumes|1|tmp|')" \
    resolve volume-permission-denied
  [ "$status" -eq 0 ]
  calls_for kubectl | grep -qF -- '[{"op":"remove","path":"/spec/template/spec/initContainers/0/volumeMounts/0"},{"op":"remove","path":"/spec/template/spec/containers/1/volumeMounts/2"},{"op":"remove","path":"/spec/template/spec/containers/1/volumeMounts/0"},{"op":"remove","path":"/spec/template/spec/containers/0"},{"op":"remove","path":"/spec/template/spec/initContainers/1"},{"op":"remove","path":"/spec/template/spec/volumes/0"}]'
  assert_called kubectl "-n shop delete pvc cart-data2 --ignore-not-found"
  assert_called kubectl "-n shop delete pvc cart-archive --ignore-not-found"
  assert_called kubectl "-n shop wait --for=delete pvc/cart-data2"
  assert_called kubectl "-n shop wait --for=delete pvc/cart-archive"
}

@test "volume-permission-denied: resolve never deletes a claim the app had before" {
  archive_record
  RECORD_claims_before="cart-data" POD_PARTS="$(printf 'containers|0|cart\nvolumes|0|tmp|cart-data')" resolve volume-permission-denied
  [ "$status" -eq 0 ]
  refute_called kubectl "delete pvc cart-data "
  assert_called kubectl "-n shop delete pvc cart-archive --ignore-not-found"
}

@test "volume-permission-denied: resolve removes nothing when it cannot read what the app had before" {
  archive_record
  export POD_PARTS="$(printf 'containers|0|cart\nvolumes|0|tmp|cart-data')"
  for list in claims-before volumes-before containers-before inits-before original-security original-strategy; do
    reset_calls
    FAIL_ON="{.data.$list}" resolve volume-permission-denied
    [[ "$status" -ne 0 && "$output" == *"what shop/cart had before"* ]] || { echo "$list: $output"; return 1; }
    for change in "patch deploy" "delete pvc" "delete configmap"; do
      refute_called kubectl "$change" || { echo "$list"; return 1; }
    done
  done
}

@test "volume-permission-denied: resolve after a rollback or a deleted app still removes the claim" {
  archive_record
  POD_PARTS="$(printf 'containers|0|cart\nvolumes|0|tmp|')" resolve volume-permission-denied
  [ "$status" -eq 0 ]
  refute_called kubectl "patch deploy"
  assert_called kubectl "-n shop delete pvc cart-archive --ignore-not-found"
  reset_calls
  DEPLOY_GONE=yes resolve volume-permission-denied
  [ "$status" -eq 0 ]
  refute_called kubectl "patch deploy"
  assert_called kubectl "-n shop delete pvc cart-archive --ignore-not-found"
}

@test "volume-permission-denied: resolve keeps the record when it cannot restore the lab" {
  archive_record
  export POD_PARTS="$(printf 'containers|0|cart\ncontainers|1|archiver\nvolumes|0|archive|cart-archive')"
  for broken in "--ignore-not-found -o name" "go-template={{with" "patch deploy cart" "delete pvc cart-archive"; do
    reset_calls
    FAIL_ON="$broken" resolve volume-permission-denied
    [[ "$status" -ne 0 && "$output" == *"labctl incident resolve volume-permission-denied"* ]] || { echo "$broken: $output"; return 1; }
    refute_called kubectl "delete configmap labfault-volume-permission-denied" || { echo "$broken"; return 1; }
  done
}

@test "volume-permission-denied: resolve with no record says how to go back and removes nothing" {
  resolve volume-permission-denied
  [ "$status" -eq 0 ]
  [[ "$output" == *"rollout undo deploy/cart"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "delete pvc"
}

# ── config-change-not-live ────────────────────────────────────────────────────

MOVE_OLD=http://pricing.shop.svc.cluster.local:8080/
MOVE_NEW=http://pricing-v2.shop.svc.cluster.local:8080/

@test "config-change-not-live: inject starts the app on the old address, then changes only the settings" {
  inject config-change-not-live
  [ "$status" -eq 0 ]
  grep -q "^  UPSTREAM_URL: $MOVE_OLD\$" "$STUB_DIR/applied.yaml"
  env_set="$(line_of 'set env deploy/cart -c app --from=configmap/cart-settings')"
  moved="$(line_of "patch configmap cart-settings --type=merge -p {\"data\":{\"UPSTREAM_URL\":\"$MOVE_NEW\"}}")"
  [ "$env_set" -lt "$moved" ]
  # An open connection outlives its Service, so the upstream's pod goes too.
  [ "$(line_of 'delete svc pricing --ignore-not-found')" -lt "$(line_of 'rollout restart deploy/pricing')" ]
  refute_called kubectl "rollout restart deploy/cart"
}

@test "config-change-not-live: a second inject changes nothing" {
  RECORD_upstream=pricing POD_URL="$MOVE_OLD" inject config-change-not-live
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "patch"
}

@test "config-change-not-live: inject after a hand fix puts the lab back first" {
  RECORD_upstream=pricing RECORD_settings=cart-settings POD_URL="$MOVE_NEW" inject config-change-not-live
  [ "$status" -eq 0 ]
  [ "$(line_of 'delete configmap cart-settings')" -lt "$(line_of 'patch configmap cart-settings')" ]
}

@test "config-change-not-live: inject changes nothing it would have to overwrite" {
  MOVE_TAKEN=configmap/cart-settings inject config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"configmap/cart-settings"* ]] || false
  URL_FROM='{"secretKeyRef":{"name":"x"}}' inject config-change-not-live
  [[ "$status" -ne 0 && "$output" == *"already reads UPSTREAM_URL"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "patch"
  refute_called kubectl "create configmap"
}

@test "config-change-not-live: inject undoes itself when the app never answers with its upstream in place" {
  RECORD_upstream="" ROOT_GET=fail FAULT_WAIT_SECONDS=3 inject config-change-not-live
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not answer 200"* ]] || false
  assert_called kubectl "delete configmap labfault-config-change-not-live"
}

@test "config-change-not-live: inject undoes itself when the app still answers after the move" {
  FAULT_WAIT_SECONDS=3 inject config-change-not-live
  [ "$status" -ne 0 ]
  [[ "$output" == *"still answers after the move"* ]] || false
  assert_called kubectl "delete configmap labfault-config-change-not-live"
}

@test "config-change-not-live: resolve puts the app's own address back in every recorded case" {
  export RECORD_upstream=pricing RECORD_settings=cart-settings
  while IFS='|' read -r recorded want; do
    reset_calls
    RECORD_original_url="$recorded" resolve config-change-not-live
    [ "$status" -eq 0 ] || { echo "$recorded: $output"; return 1; }
    assert_called kubectl "$want" || { echo "$recorded"; return 1; }
    assert_called kubectl "-n shop delete configmap cart-settings --ignore-not-found"
    assert_called kubectl "-n shop delete svc pricing-v2 --ignore-not-found"
    assert_called kubectl "-n shop delete deploy pricing --ignore-not-found"
  done <<'EOF2'
none|-n shop set env deploy/cart -c app UPSTREAM_URL-
|-n shop set env deploy/cart -c app UPSTREAM_URL-
http://db:1/|-n shop set env deploy/cart -c app UPSTREAM_URL=http://db:1/
EOF2
}

@test "config-change-not-live: resolve removes a ConfigMap made as the fix and keeps the app's own" {
  export RECORD_upstream=pricing RECORD_settings=cart-settings RECORD_configs_before="kube-root-ca.crt cart-flags"
  CONFIG_READS="cart-settings-v2 cart-flags" ENV_FROM="$(printf 'cart-flags\ncart-settings-v2')" resolve config-change-not-live
  [ "$status" -eq 0 ]
  assert_called kubectl "-n shop delete configmap cart-settings-v2 --ignore-not-found"
  refute_called kubectl "delete configmap cart-flags"
  assert_called kubectl '"path":"/spec/template/spec/containers/0/envFrom/1"'
  refute_called kubectl '"path":"/spec/template/spec/containers/0/envFrom/0"'
}

@test "config-change-not-live: resolve with no record leaves the app's settings alone" {
  resolve config-change-not-live
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving its upstream settings"* ]] || false
  refute_called kubectl "set env"
  refute_called kubectl "delete deploy"
}

# ── namespace-stuck-terminating ───────────────────────────────────────────────

@test "namespace-stuck-terminating: inject builds two previews and deletes one" {
  inject namespace-stuck-terminating
  [ "$status" -eq 0 ]
  grep -q '^  instance: preview-mocks/pr-142-inventory$' "$STUB_DIR/applied.yaml"
  grep -q '^  instance: preview-mocks/pr-150-inventory$' "$STUB_DIR/applied.yaml"
  [ "$(line_of 'wait --for=condition=Established')" -lt "$(line_of 'delete namespace preview-142')" ]
  refute_called kubectl "delete namespace preview-150"
}

@test "namespace-stuck-terminating: a second inject changes nothing" {
  RECORD_deleted_namespace=preview-142 PREVIEW_PHASE=Terminating inject namespace-stuck-terminating
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "delete namespace"
}

@test "namespace-stuck-terminating: inject leaves previews that are not its own alone" {
  PREVIEW_TAKEN=namespace/preview-mocks inject namespace-stuck-terminating
  [ "$status" -ne 0 ]
  [[ "$output" == *"namespace/preview-mocks"* ]] || false
  refute_called kubectl "apply"
  refute_called kubectl "delete namespace"
}

@test "namespace-stuck-terminating: inject clears a MockService that outlived its definition" {
  MOCKS_LEFT="preview-142 inventory" inject namespace-stuck-terminating
  [ "$status" -eq 0 ]
  [ "$(line_of 'create namespace preview-142')" -lt "$(line_of 'preview-142 patch mockservices')" ]
}

@test "namespace-stuck-terminating: inject gives participants the namespace the mocks run in" {
  PARTICIPANTS=1 inject namespace-stuck-terminating
  [ "$status" -eq 0 ]
  assert_called kubectl "-n preview-mocks create rolebinding lab-participants"
}

@test "namespace-stuck-terminating: inject undoes itself when the namespace does not get stuck" {
  FAULT_WAIT_SECONDS=2 inject namespace-stuck-terminating
  [ "$status" -ne 0 ]
  [[ "$output" == *"was not left Terminating"* ]] || false
  assert_called kubectl "-n kube-system delete configmap labfault-namespace-stuck-terminating"
}

@test "namespace-stuck-terminating: resolve makes a missing namespace again before it clears what was left in it" {
  export RECORD_deleted_namespace=preview-142 RECORD_live_namespace=preview-150 RECORD_mocks_namespace=preview-mocks
  export RECORD_crd=mockservices.previews.example.com
  MOCKS_LEFT="$(printf 'preview-142 inventory\npreview-150 inventory')" resolve namespace-stuck-terminating
  [ "$status" -eq 0 ]
  made="$(line_of 'create namespace preview-142')"
  cleared="$(line_of '-n preview-142 patch mockservices.previews.example.com inventory')"
  gone="$(line_of 'delete namespace preview-142 preview-150 preview-mocks --ignore-not-found')"
  [ "$made" -lt "$cleared" ] && [ "$cleared" -lt "$gone" ]
  assert_called kubectl "-n preview-150 patch mockservices.previews.example.com inventory"
  assert_called kubectl "delete crd mockservices.previews.example.com --ignore-not-found"
}

@test "namespace-stuck-terminating: resolve keeps its record while anything is left to remove" {
  export RECORD_deleted_namespace=preview-142 RECORD_live_namespace=preview-150 RECORD_mocks_namespace=preview-mocks
  export RECORD_crd=mockservices.previews.example.com
  PREVIEW_TAKEN=namespace/preview-142 resolve namespace-stuck-terminating
  [ "$status" -eq 0 ]
  [[ "$output" == *"namespace/preview-142"*"labctl incident resolve namespace-stuck-terminating"* ]] || false
  [[ "$output" != *"Resolved."* ]] || false
  refute_called kubectl "delete configmap labfault-namespace-stuck-terminating"
  resolve namespace-stuck-terminating
  [[ "$output" == *"Resolved."* ]] || false
  assert_called kubectl "delete configmap labfault-namespace-stuck-terminating"
}

@test "an inject's waits and its undo fit in the five-minute run limit" {
  # shellcheck source=/dev/null
  . "$ROOT/incidents/_lib/workload.sh"
  SECONDS=0
  [ "$(time_left 100 60)" -le 60 ] && [ "$(time_left 100 60)" -ge 58 ]
  SECONDS=70
  [ "$(time_left 100 60)" -le 30 ]
  SECONDS=500
  [ "$(time_left 100 60)" -eq 1 ]
  for fault in config-change-not-live namespace-stuck-terminating; do
    dir="$ROOT/incidents/$fault"
    budget="$(sed -n 's/^BUDGET=\([0-9]*\)$/\1/p' "$dir/inject.sh")"
    undo="$(grep -o -e '--timeout=[0-9]*s' "$dir/resolve.sh" | tr -cd '0-9\n' | awk '{ s += $1 } END { print s }')"
    [ "$((budget + undo))" -le 290 ] || { echo "$fault: $budget + $undo"; return 1; }
    ! grep -n -e '--timeout=[0-9]' "$dir/inject.sh" || { echo "$fault has a wait outside its budget"; return 1; }
  done
}

@test "namespace-stuck-terminating: resolve with no record deletes nothing" {
  resolve namespace-stuck-terminating
  [ "$status" -eq 0 ]
  refute_called kubectl "delete namespace"
  refute_called kubectl "delete crd"
}

# ── node-taint-not-tolerated ──────────────────────────────────────────────────

@test "node-taint-not-tolerated: inject reserves a worker and gives the app a toleration for another effect" {
  inject node-taint-not-tolerated
  [ "$status" -eq 0 ]
  assert_called kubectl 'patch node node-2 --type=merge -p {"metadata":{"labels":{"dedicated":"cart"}}}'
  assert_called kubectl "taint node node-2 dedicated=cart:NoSchedule --overwrite"
  assert_called kubectl '"path":"/spec/template/spec/nodeSelector","value":{"dedicated":"cart"}'
  assert_called kubectl '{"key":"dedicated","operator":"Equal","value":"cart","effect":"NoExecute"}'
}

@test "node-taint-not-tolerated: inject keeps the placement the app already has" {
  NOW_nodeSelector='{"disk":"ssd"}' NOW_tolerations='[{"key":"gpu","operator":"Exists"}]' inject node-taint-not-tolerated
  [ "$status" -eq 0 ]
  assert_called kubectl '"path":"/spec/template/spec/nodeSelector/dedicated"'
  assert_called kubectl '"path":"/spec/template/spec/tolerations/-"'
  assert_called kubectl '--from-literal=original-selector={"disk":"ssd"}'
  assert_called kubectl '--from-literal=original-tolerations=.{"key":"gpu","operator":"Exists"}'
}

@test "node-taint-not-tolerated: inject reserves a worker, or the one node that takes ordinary pods" {
  # two nodes, one of them the control plane; a tainted control plane and one
  # worker; one node for everything
  while read -r nodes; do
    reset_calls
    NODE_LINES="$(printf '%s' "$nodes" | tr ';' '\n')" inject node-taint-not-tolerated
    [ "$status" -eq 0 ] || { echo "$nodes: $output"; return 1; }
    assert_called kubectl "taint node node-2 dedicated=cart:NoSchedule" || { echo "$nodes"; return 1; }
  done <<'EOF2'
node-1|True||true|;node-2|True|||
node-1|True|||node-role.kubernetes.io/control-plane;node-2|True|||
node-2|True||true|
EOF2
}

@test "node-taint-not-tolerated: inject changes nothing when no node can be reserved" {
  # tainted, cordoned, not Ready, and a cluster that lists none
  for nodes in 'node-1|True|||gpu' 'node-1|True|true||' 'node-1|False|||' ''; do
    reset_calls
    NODE_LINES="$nodes" inject node-taint-not-tolerated
    [[ "$status" -ne 0 && "$output" == *"no node can be reserved"* ]] || { echo "$nodes: $output"; return 1; }
    refute_called kubectl "taint node"
    refute_called kubectl "patch"
  done
}

@test "node-taint-not-tolerated: inject leaves a node someone has labelled alone" {
  NODE_LABEL=batch inject node-taint-not-tolerated
  [ "$status" -ne 0 ]
  [[ "$output" == *"already has a label named dedicated"* ]] || false
  refute_called kubectl "taint node"
}

@test "node-taint-not-tolerated: a second inject changes nothing" {
  RECORD_node=node-2 TOLERATED_EFFECT=NoExecute inject node-taint-not-tolerated
  [ "$status" -eq 0 ]
  [[ "$output" == *"already injected"* ]] || false
  refute_called kubectl "patch"
  refute_called kubectl "taint node"
}

@test "node-taint-not-tolerated: inject undoes itself when no pod is left waiting" {
  FAULT_WAIT_SECONDS=2 inject node-taint-not-tolerated
  [ "$status" -ne 0 ]
  assert_called kubectl "-n kube-system delete configmap labfault-node-taint-not-tolerated"
}

@test "node-taint-not-tolerated: resolve restores the app's placement and frees the node" {
  export RECORD_node=node-2 RECORD_key=dedicated
  # original selector | selector now | the operation resolve must send
  while IFS='|' read -r recorded now want; do
    reset_calls
    RECORD_original_selector="$recorded" NOW_nodeSelector="$now" resolve node-taint-not-tolerated
    [ "$status" -eq 0 ] || { echo "$recorded: $output"; return 1; }
    if [ -n "$want" ]; then
      calls_for kubectl | grep -qF -- "$want" || { echo "recorded=$recorded now=$now"; return 1; }
    else
      refute_called kubectl "patch deploy"
    fi
    assert_called kubectl "taint node node-2 dedicated-"
    assert_called kubectl 'patch node node-2 --type=merge -p {"metadata":{"labels":{"dedicated":null}}}'
  done <<'EOF2'
none|{"dedicated":"cart"}|[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]
{"disk":"ssd"}|{"dedicated":"cart","disk":"ssd"}|[{"op":"add","path":"/spec/template/spec/nodeSelector","value":{"disk":"ssd"}}]
none||
{"disk":"ssd"}|{"disk":"ssd"}|
EOF2
}

@test "node-taint-not-tolerated: resolve removes every kind of placement a hand fix can add" {
  export RECORD_node=node-2 RECORD_key=dedicated RECORD_original_selector=none RECORD_original_tolerations=none
  export RECORD_original_affinity=none RECORD_original_nodename=none
  NOW_tolerations='[{"operator":"Exists"}]' NOW_affinity='{"nodeAffinity":{}}' NOW_nodeName=node-2 \
    resolve node-taint-not-tolerated
  [ "$status" -eq 0 ]
  calls_for kubectl | grep -qF -- '[{"op":"remove","path":"/spec/template/spec/tolerations"},{"op":"remove","path":"/spec/template/spec/affinity"},{"op":"remove","path":"/spec/template/spec/nodeName"}]'
}

@test "node-taint-not-tolerated: resolve with no record touches no node" {
  resolve node-taint-not-tolerated
  [ "$status" -eq 0 ]
  [[ "$output" == *"rollout undo deploy/cart"* ]] || false
  refute_called kubectl "taint node"
  refute_called kubectl "patch"
}

# ── A replica count lowered by hand ───────────────────────────────────────────

@test "resolve raises replicas that a hand fix lowered, and keeps higher ones" {
  export RECORD_containers_before=cart RECORD_volumes_before=none RECORD_inits_before=none RECORD_claims_before=none
  export RECORD_original_security=none RECORD_original_strategy=none
  export RECORD_claim=cart-uploads RECORD_node=node-2 RECORD_key=dedicated RECORD_upstream=pricing RECORD_replicas=3
  for fault in pvc-pending volume-permission-denied node-taint-not-tolerated config-change-not-live; do
    reset_calls
    REPLICAS=0 resolve "$fault"
    [ "$status" -eq 0 ] || { echo "$fault: $output"; return 1; }
    assert_called kubectl "-n shop scale deploy/cart --replicas=3" || { echo "$fault"; return 1; }
    reset_calls
    REPLICAS=4 resolve "$fault"
    refute_called kubectl "scale deploy/cart" || { echo "$fault"; return 1; }
  done
}
