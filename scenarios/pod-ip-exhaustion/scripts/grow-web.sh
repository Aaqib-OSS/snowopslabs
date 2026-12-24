#!/bin/sh
# Starts the client and two web pods, then scales web to 30 and waits until the
# nodes have given out every address they have.
set -eu
. "$(dirname "$0")/_plugin.sh"

for deploy in client web; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done
kubectl -n "$NS" scale deployment web --replicas=30 >/dev/null
tries=0
until kubectl -n "$NS" get events --field-selector reason=FailedCreatePodSandBox -o name 2>/dev/null | grep -q .; do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || fail "all of web's pods got an address, so there is nothing to solve." "Look: kubectl get ciliumnodes -o yaml"
  sleep 2
done
echo "web was scaled to 30 pods, and some of them do not start: kubectl -n $NS get pods -o wide"
