#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the egress-by-domain-name scripts; source it, do not run it.
#
# One container stands outside the cluster, on the Docker network the kind
# nodes share. It serves the payment provider and the tracker from one block of
# addresses, and answers DNS for both. Every 20 seconds their names move to
# other addresses of the block, the way a CDN's names do.

NS=egress-shop
CLUSTER="${CLUSTER_NAME:-snowops-kind}"
PROVIDER="${CLUSTER}-provider"
NETWORK="${KIND_EXPERIMENTAL_DOCKER_NETWORK:-kind}"

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# call <url> [curl flags...] prints the HTTP code checkout gets, 000 when the
# request is dropped. It stops when there is no pod to call from, because then
# nothing was tested.
call() {
  _url=$1
  shift
  _code=$(kubectl -n "$NS" exec deploy/checkout -- \
    curl -s -m 4 -o /dev/null -w '%{http_code}' "$@" "$_url" 2>/dev/null </dev/null) || true
  [ -n "$_code" ] || fail "no request could be sent from checkout, so nothing was tested." \
    "Look: kubectl -n $NS get pods"
  printf '%s' "$_code"
}

# need_provider stops a check when nothing outside could answer.
need_provider() {
  docker exec "$PROVIDER" true 2>/dev/null || fail "the container $PROVIDER does not run, so nothing was tested." \
    "Start the drill again: labctl scenario up egress-by-domain-name --force"
}

# address_of <name> prints the address the provider's DNS gives now.
address_of() {
  docker exec "$PROVIDER" sh -c "awk -v n=$1 '\$2 == n { print \$1 }' /work/hosts" 2>/dev/null </dev/null || true
}

# without_zone prints the Corefile on stdin less this drill's server block.
without_zone() {
  sed '/^# egress-by-domain-name: start$/,/^# egress-by-domain-name: end$/d'
}

# write_corefile makes stdin the cluster's DNS configuration and restarts it.
write_corefile() {
  kubectl -n kube-system create configmap coredns --from-file=Corefile=/dev/stdin --dry-run=client -o yaml |
    kubectl apply --server-side --force-conflicts -f - >/dev/null
  kubectl -n kube-system rollout restart deployment/coredns >/dev/null
  kubectl -n kube-system rollout status deployment/coredns --timeout=120s >/dev/null
}
