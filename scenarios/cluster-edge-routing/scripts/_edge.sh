#!/bin/sh
# shellcheck disable=SC2034  # read by the scripts that source this
# Shared by the cluster-edge-routing scripts; source it, do not run it.
#
# Two containers stand outside the cluster, on the Docker network the kind
# nodes share: a router that speaks BGP (FRR), and a partner whose API answers
# one source address only (nginx).

NS=edge-shop
CLUSTER="${CLUSTER_NAME:-snowops-kind}"
ROUTER="${CLUSTER}-edge-router"
PARTNER="${CLUSTER}-edge-partner"
NETWORK="${KIND_EXPERIMENTAL_DOCKER_NETWORK:-kind}"
ROUTER_ASN=64512
CLUSTER_ASN=64513

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# container_ip <name> prints a container's IPv4 address on the kind network.
container_ip() {
  docker inspect -f "{{(index .NetworkSettings.Networks \"$NETWORK\").IPAddress}}" "$1" 2>/dev/null || true
}

# router <command...> runs a command on the router.
router() {
  docker exec "$ROUTER" "$@"
}
