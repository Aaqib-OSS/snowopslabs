#!/usr/bin/env bash
set -euo pipefail

# Create a kind (Kubernetes IN Docker) cluster - a headless, CI-friendly local
# runtime. Mirrors k3d's host-port exposure: the control-plane node
# maps host 80/443 -> node 80/443 via extraPortMappings, and is labelled
# `ingress-ready=true` so an ingress controller can bind those ports. This keeps
# platform scripts runtime-agnostic.
#
# Config (env, with defaults - scripts never source .env themselves):
#   CLUSTER_NAME     cluster name (default: snowops-kind)
#   HTTP_PORT        host port mapped to node :80 (default: 80)
#   HTTPS_PORT       host port mapped to node :443 (default: 443)
#   AGENTS           number of worker nodes (default: 1)
#   KIND_NODE_IMAGE  pin the node image, e.g. kindest/node:v1.29.4 (default: kind's)
#   REGISTRY_MIRRORS <registry>=<mirror>,... pulled through first (default: none)
#   CNI_PROVIDER     the network plugin (default: the one kind installs):
#                      cilium  Cilium, which also replaces kube-proxy
#                      none    no plugin; nodes stay NotReady until you install one

CLUSTER_NAME="${1:-${CLUSTER_NAME:-snowops-kind}}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
AGENTS="${AGENTS:-1}"
KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-}"
CNI_PROVIDER="${CNI_PROVIDER:-}"

case "$CNI_PROVIDER" in
  '' | cilium | none) ;;
  *)
    echo "ERROR: CNI_PROVIDER='$CNI_PROVIDER' is not one the lab knows." >&2
    echo "  Use cilium, or none for a cluster without a network plugin, or leave it out for kind's own." >&2
    exit 1
    ;;
esac

for bin in docker kind kubectl; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "ERROR: '$bin' is required but not installed." >&2
    echo "       kind: https://kind.sigs.k8s.io/docs/user/quick-start/#installation" >&2
    exit 1
  fi
done

# shellcheck source=../_lib/docker.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/_lib/docker.sh"
# shellcheck source=../_lib/kubeconfig.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/_lib/kubeconfig.sh"
# shellcheck source=../_lib/outputs.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/_lib/outputs.sh"

# shellcheck source=../_lib/mirrors.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/_lib/mirrors.sh"

ensure_docker_running || exit 1

# install_cni gives the cluster the plugin CNI_PROVIDER names. Kind's own needs
# nothing, and installing Cilium again converges, so an interrupted run heals.
install_cni() {
  [ "$CNI_PROVIDER" = cilium ] || return 0
  CLUSTER_NAME="$CLUSTER_NAME" bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/platform/network/cilium/install.sh"
}

# An existing cluster is only usable if its kubeconfig entry is present and its
# API answers. A cluster whose containers linger but whose context was removed
# (e.g. a kubeconfig reset) would make `kubectl config use-context` abort the
# whole run under `set -e`. Heal the kubeconfig, skip creation only when the API
# is reachable, and recreate a broken cluster rather than failing every later
# step (mirrors runtimes/k3d/up.sh).
REACHABLE_WAIT="${REACHABLE_WAIT:-180}"

# refresh_kubeconfigs rewrites the lab's own kubeconfig from kind and points
# every later kubectl call in this script at it. The context is also exported
# into the user's kubeconfig, so plain kubectl keeps working.
refresh_kubeconfigs() {
  use_lab_kubeconfig "$CLUSTER_NAME"
  with_user_kubeconfig kind export kubeconfig --name "$CLUSTER_NAME" >/dev/null 2>&1 || true
  write_lab_kubeconfig "$CLUSTER_NAME" kind get kubeconfig --name "$CLUSTER_NAME"
}

# kind_reachable writes the kubeconfig again on each try, because kind can only
# print it once the control-plane container runs and its published API port can
# change when the container restarts. It succeeds once the API answers.
kind_reachable() {
  refresh_kubeconfigs 2>/dev/null &&
    kubectl config use-context "kind-$CLUSTER_NAME" >/dev/null 2>&1 &&
    kubectl --request-timeout=20s get --raw=/healthz >/dev/null 2>&1
}
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  echo "Cluster '$CLUSTER_NAME' already exists - checking it is healthy."
  # A stopped Docker VM stops the node containers; start them again.
  for node in $(docker ps -a --filter "label=io.x-k8s.kind.cluster=${CLUSTER_NAME}" --format '{{.Names}}' 2>/dev/null); do
    docker start "$node" >/dev/null 2>&1 || true
  done
  waited=0
  until kind_reachable; do
    if [ "$waited" -ge "$REACHABLE_WAIT" ]; then
      # The cluster holds the user's lab, so it is left in place; 'labctl reset --rebuild' rebuilds it.
      echo "ERROR: cluster '$CLUSTER_NAME' exists but its API server is not answering." >&2
      echo "  To rebuild the lab from scratch (this loses its apps and scenarios): labctl reset --rebuild" >&2
      exit 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
  echo "Cluster '$CLUSTER_NAME' is healthy; skipping creation."
  # Without Cilium's agents this is a cluster an earlier run left half built, or
  # one built with another plugin, which the installer refuses.
  if [ "$CNI_PROVIDER" = cilium ] &&
    [ -z "$(kubectl -n kube-system get daemonset cilium -o name 2>/dev/null || true)" ]; then
    install_cni || exit 1
  fi
  record_ingress_ports "$CLUSTER_NAME" "${CLUSTER_NAME}-control-plane"
  write_outputs "$CLUSTER_NAME" kind "$(lab_kubeconfig_file "$CLUSTER_NAME")" "kind-$CLUSTER_NAME"
  exit 0
fi

if name_used_by k3d "$CLUSTER_NAME"; then
  echo "ERROR: a k3d cluster named '$CLUSTER_NAME' already exists on this machine." >&2
  echo "  Lab names are unique per machine. Set CLUSTER_NAME to another name in .env (kind's default is snowops-kind), then 'labctl start'." >&2
  exit 1
fi

# Fall back to free host ports when the defaults are already bound (e.g. another
# cluster is running). Keeps the golden path on 80/443 untouched.
http_port="$(pick_port "$HTTP_PORT" 8080)" || exit 1
https_port="$(pick_port "$HTTPS_PORT" 8443)" || exit 1
if [ "$http_port" != "$HTTP_PORT" ] || [ "$https_port" != "$HTTPS_PORT" ]; then
  echo "Host ports ${HTTP_PORT}/${HTTPS_PORT} are already in use (another cluster or service)."
  echo "Exposing ingress on ${http_port}/${https_port} instead - reach services at" \
    "http://<name>.${DOMAIN_SUFFIX:-${CLUSTER_NAME}.localhost}:${http_port}"
  HTTP_PORT="$http_port"
  HTTPS_PORT="$https_port"
fi

mirrors="$(mirror_pairs)" || exit 1

# Build the kind config. The control-plane node carries the ingress-ready label
# and the host port mappings; worker nodes (AGENTS) give day-2 drills somewhere
# to reschedule pods.
node_image_line=""
if [ -n "$KIND_NODE_IMAGE" ]; then
  node_image_line="    image: ${KIND_NODE_IMAGE}"
fi

config_file="$(mktemp)"
trap 'rm -f "$config_file"' EXIT

{
  echo "kind: Cluster"
  echo "apiVersion: kind.x-k8s.io/v1alpha4"
  if [ -n "$mirrors" ]; then
    echo "containerdConfigPatches:"
    echo "  - |-"
    echo '    [plugins."io.containerd.grpc.v1.cri".registry]'
    echo '      config_path = "/etc/containerd/certs.d"'
  fi
  if [ -n "$CNI_PROVIDER" ]; then
    echo "networking:"
    echo "  disableDefaultCNI: true"
    # Cilium answers for Services itself. With no plugin the cluster keeps
    # kube-proxy, as kubeadm leaves one, because most plugins rely on it.
    if [ "$CNI_PROVIDER" = cilium ]; then echo "  kubeProxyMode: none"; fi
  fi
  echo "nodes:"
  echo "  - role: control-plane"
  [ -n "$node_image_line" ] && echo "$node_image_line"
  echo "    kubeadmConfigPatches:"
  echo "      - |"
  echo "        kind: InitConfiguration"
  echo "        nodeRegistration:"
  echo "          kubeletExtraArgs:"
  echo '            node-labels: "ingress-ready=true"'
  echo "    extraPortMappings:"
  echo "      - containerPort: 80"
  echo "        hostPort: ${HTTP_PORT}"
  echo "        protocol: TCP"
  echo "      - containerPort: 443"
  echo "        hostPort: ${HTTPS_PORT}"
  echo "        protocol: TCP"
  i=0
  while [ "$i" -lt "$AGENTS" ]; do
    echo "  - role: worker"
    [ -n "$node_image_line" ] && echo "$node_image_line"
    i=$((i + 1))
  done
} >"$config_file"

echo "Creating kind cluster '$CLUSTER_NAME' (control-plane + ${AGENTS} worker(s))..."
# kind adds the context to the user's kubeconfig and switches to it, so the
# create runs against that file; the lab's own kubeconfig is written after.
# Nodes without a network plugin never turn Ready, so then there is no wait.
ready_wait=120s
[ -z "$CNI_PROVIDER" ] || ready_wait=0s
with_user_kubeconfig kind create cluster --name "$CLUSTER_NAME" --config "$config_file" --wait "$ready_wait"

if [ -n "$mirrors" ]; then
  # shellcheck disable=SC2046 # one node name per word
  kind_apply_mirrors "$mirrors" $(kind get nodes --name "$CLUSTER_NAME")
fi

refresh_kubeconfigs || exit 1
kubectl config use-context "kind-$CLUSTER_NAME"
install_cni || exit 1
record_ingress_ports "$CLUSTER_NAME" "${CLUSTER_NAME}-control-plane"
write_outputs "$CLUSTER_NAME" kind "$(lab_kubeconfig_file "$CLUSTER_NAME")" "kind-$CLUSTER_NAME"

echo ""
if [ "$CNI_PROVIDER" = none ]; then
  echo "kind cluster '$CLUSTER_NAME' is up, with no network plugin: its nodes are NotReady and pods stay Pending."
  echo "  Install one yourself, or let the lab: labctl platform up network/cilium"
  exit 0
fi
echo "kind cluster '$CLUSTER_NAME' is ready."
echo "  Host ports ${HTTP_PORT}/${HTTPS_PORT} -> ingress on the control-plane node."
echo "  Install ingress: labctl platform up ingress"
