#!/bin/sh
# shellcheck disable=SC2034  # HOST and IP are read by the scripts that source this
# Shared by the gateway-api-migration check scripts; source it, do not run it.
#
# The Gateway's Service is a ClusterIP, so a request has to start inside the
# cluster. probe runs a shell snippet in a throwaway curl pod and prints what the
# snippet printed; an empty answer from a pod that could not run is never a pass.

NS=gw-shop
GATEWAY=shop
HOST="shop.${DOMAIN_SUFFIX:-${CLUSTER_NAME:-snowops}.localhost}"
PROBE_IMAGE="${PROBE_IMAGE:-curlimages/curl:8.11.1}"

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# gateway_ip prints the ClusterIP of the Envoy Service that serves Gateway shop,
# and fails when there is none.
gateway_ip() {
  _ip=$(kubectl -n envoy-gateway-system get svc \
    -l "gateway.envoyproxy.io/owning-gateway-name=$GATEWAY,gateway.envoyproxy.io/owning-gateway-namespace=$NS" \
    -o jsonpath='{.items[0].spec.clusterIP}' 2>/dev/null) || return 1
  [ -n "$_ip" ] || return 1
  echo "$_ip"
}

# need_gateway_ip sets IP, or stops with the command that creates the Gateway.
need_gateway_ip() {
  IP=$(gateway_ip) || fail "no Envoy Service serves Gateway $GATEWAY in namespace $NS." \
    "Apply the Gateway: labctl scenario render gateway-api-migration manifests/gateway.yaml | kubectl apply -f -" \
    "Then look for its Service: kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=$GATEWAY"
}

# probe <snippet> runs the snippet with sh in a curl pod in the shop namespace.
probe() {
  kubectl -n "$NS" run "gw-probe-$$" --rm -i -q --restart=Never --pod-running-timeout=60s \
    --image="$PROBE_IMAGE" --command -- sh -c "$1"
}
