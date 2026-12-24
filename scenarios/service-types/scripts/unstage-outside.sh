#!/bin/sh
# Removes the container outside the cluster and the cluster-wide objects the
# learner made.
set -eu
. "$(dirname "$0")/_outside.sh"

docker rm -f "$OUTSIDE" >/dev/null 2>&1 || true
kubectl delete ciliumloadbalancerippools,ciliuml2announcementpolicies \
  -l app.kubernetes.io/part-of=service-types --ignore-not-found
echo "Removed the container outside the cluster and the customers' address pool."
