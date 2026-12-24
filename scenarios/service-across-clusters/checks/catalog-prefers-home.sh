#!/bin/sh
# catalog has backends in both clusters, and requests stay in this one while
# it has a healthy pod.
set -eu
. "$(dirname "$0")/../scripts/_west.sh"

west_pod_ip=$(west -n "$NS" get pods -l app=catalog -o jsonpath='{.items[0].status.podIP}' 2>/dev/null) || west_pod_ip=""
[ -n "$west_pod_ip" ] || fail "the west cluster does not answer, or runs no catalog pod." \
  "Start the drill again: labctl scenario up service-across-clusters --force"
shared=$(kubectl -n "$NS" get service catalog -o jsonpath='{.metadata.annotations.service\.cilium\.io/global}')
[ "$shared" = true ] || fail "catalog is not shared in your cluster, so nothing takes over when your pod is gone." \
  "Share it: kubectl -n $NS annotate service catalog service.cilium.io/global=true"
# This table holds every backend Cilium knows. 'cilium-dbg service list' shows
# only those in use, which leaves out the west pod while yours is healthy.
backends=$(kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg shell -- db/show backends 2>/dev/null |
  grep "^$NS/catalog ") || backends=""
case "$backends" in
  *" $west_pod_ip:"*) ;;
  *) fail "catalog has no backend in the west cluster, so nothing takes over when your pod is gone." \
    "Is the connection up? kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep -A3 ClusterMesh" ;;
esac

home=" $(kubectl -n "$NS" get pods -l app=catalog --field-selector status.phase=Running -o jsonpath='{.items[*].metadata.name}') "
[ "$home" != "  " ] || fail "catalog has no running pod in your cluster." "Scale it back: kubectl -n $NS scale deployment catalog --replicas=1"
answers=$(kubectl -n "$NS" exec deploy/web -- sh -c \
  'i=0; while [ $i -lt 20 ]; do curl -s -m 3 http://catalog/hostname || true; echo; i=$((i + 1)); done' 2>/dev/null) || answers=""
total=0
away=0
for pod in $answers; do
  total=$((total + 1))
  case "$home" in *" $pod "*) ;; *) away=$((away + 1)) ;; esac
done
[ "$total" -eq 20 ] || fail "only $total of 20 requests to http://catalog/ were answered."
[ "$away" -eq 0 ] || fail "$away of 20 requests left for the west cluster while your own pod is healthy." \
  "Prefer local backends: kubectl -n $NS annotate service catalog service.cilium.io/affinity=local"
echo "OK: 20 of 20 requests stayed home, and the west cluster's pod is ready to take over"
