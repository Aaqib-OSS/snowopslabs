#!/bin/sh
# Removes the containers outside the cluster, and the cluster-wide objects and
# node label the learner made.
set -eu
. "$(dirname "$0")/_edge.sh"

docker rm -f "$ROUTER" "$PARTNER" >/dev/null 2>&1 || true
kubectl delete ciliumegressgatewaypolicies,ciliumbgpclusterconfigs,ciliumbgppeerconfigs,ciliumbgpadvertisements,ciliumloadbalancerippools \
  -l app.kubernetes.io/part-of=cluster-edge-routing --ignore-not-found
kubectl label nodes --all snowops.net/egress- >/dev/null
echo "Removed the router, the partner and the routes between them and the cluster."
