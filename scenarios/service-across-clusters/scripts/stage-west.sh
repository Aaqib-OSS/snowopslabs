#!/bin/sh
# Builds the west cluster and prepares its side of the connection, so what is
# left is the learner's side. Safe to run again: a west cluster that answers
# is kept.
set -eu
. "$(dirname "$0")/_west.sh"

values() { helm get values cilium -n kube-system -o json 2>/dev/null || true; }
if values | grep -q '"clustermesh"'; then
  echo "Putting your cluster's Cilium back to the platform's settings..."
  bash "$PROJECT_ROOT/platform/network/cilium/install.sh" >/dev/null
fi

# Both clusters must trust one certificate authority. The west cluster gets a
# copy of the one Cilium made here.
ca_crt=$(kubectl -n kube-system get secret cilium-ca -o jsonpath='{.data.ca\.crt}' 2>/dev/null) || ca_crt=""
ca_key=$(kubectl -n kube-system get secret cilium-ca -o jsonpath='{.data.ca\.key}' 2>/dev/null) || ca_key=""
if [ -z "$ca_crt" ] || [ -z "$ca_key" ]; then
  fail "this cluster has no secret cilium-ca, so its network plugin is not the lab's Cilium." \
    "Set PROFILE=kind and CNI_PROVIDER=cilium in .env, then: labctl reset --rebuild"
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/west.XXXXXX")
trap 'rm -rf "$work"' EXIT

if ! { kind get clusters 2>/dev/null | grep -qx "$WEST" && west get --raw=/readyz >/dev/null 2>&1; }; then
  kind delete cluster --name "$WEST" --kubeconfig "$work/none" >/dev/null 2>&1 || true
  image=$(docker inspect -f '{{.Config.Image}}' "${CLUSTER}-control-plane")
  cat >"$work/kind.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
  kubeProxyMode: none
nodes:
  - role: control-plane
    image: $image
YAML
  echo "Creating the west cluster (one node)..."
  mkdir -p "$(dirname "$WEST_KUBECONFIG")"
  kind create cluster --name "$WEST" --config "$work/kind.yaml" --kubeconfig "$WEST_KUBECONFIG" --wait 0s
fi

chart_version="${CILIUM_CHART_VERSION:-$(sed -n 's/^CILIUM_CHART_VERSION=//p' "$PROJECT_ROOT/config/versions.env")}"
home_ip=$(node_ip "${CLUSTER}-control-plane")
west_ip=$(node_ip "${WEST}-control-plane")
umask 077
cat >"$work/values.yaml" <<YAML
k8sServiceHost: $west_ip
k8sServicePort: "6443"
kubeProxyReplacement: true
cluster: {name: west, id: 2}
ipam:
  mode: cluster-pool
  operator: {clusterPoolIPv4PodCIDRList: ["10.246.0.0/16"], clusterPoolIPv4MaskSize: 24}
operator: {replicas: 1}
hubble: {enabled: false}
bpf: {masquerade: true}
tls: {ca: {cert: $ca_crt, key: $ca_key}}
clustermesh:
  useAPIServer: true
  apiserver: {service: {type: NodePort, nodePort: 32379}}
  config:
    enabled: true
    clusters:
      $(printf '%.32s' "$CLUSTER"):
        ips: ["$home_ip"]
        port: 32379
YAML
echo "Installing Cilium ${chart_version} on the west cluster..."
helm upgrade --install cilium cilium --kubeconfig "$WEST_KUBECONFIG" --repo https://helm.cilium.io \
  --version "$chart_version" -n kube-system -f "$work/values.yaml" >/dev/null
west -n kube-system rollout status daemonset/cilium --timeout=300s
west wait --for=condition=Ready nodes --all --timeout=180s
west -n kube-system rollout status deployment/clustermesh-apiserver --timeout=240s
west taint nodes --all node-role.kubernetes.io/control-plane- >/dev/null 2>&1 || true
west apply -f "$(dirname "$0")/../manifests/west-shop.yaml" >/dev/null
for deploy in catalog stock; do
  west -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done

for deploy in web catalog; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done
kubectl -n "$NS" create configmap west-brief \
  --from-literal=west-cluster=west \
  --from-literal=west-ip="$west_ip" \
  --from-literal=west-port=32379 \
  --from-literal=your-port=32379 \
  --from-literal=west-kubeconfig="$WEST_KUBECONFIG" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "The west cluster is ready at $west_ip and waits for yours at $home_ip:32379."
