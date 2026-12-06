#!/bin/sh
# Grades the scaling itself, over this run: a k6 burst reached the server, the
# KEDA autoscaler asked for more replicas than its floor while requests waited
# in the queue, the Deployment ran
# more than its floor, and it is back at the floor now. A fixed replica count
# fails: it either never rose, or never came back, or no autoscaler asked for it.
set -eu
. "$(dirname "$0")/_llm.sh"

need_queue_scaledobject
run_window

sent=$(prom "sum(increase(${K6_LLM}[${WINDOW}s]))") || prom_down
[ -n "$sent" ] && gt "$sent" 0 ||
  fail "no k6 requests reached the model server in this run, so there was no burst to scale for." \
    "Drive one: $BURST"

peak=$(prom "max_over_time(kube_deployment_status_replicas{namespace=\"$NS\",deployment=\"$DEPLOY\"}[${WINDOW}s])") || prom_down
[ -n "$peak" ] || fail "Prometheus has no replica history for deployment/$DEPLOY in this run." \
  "kube-state-metrics reports it once the Deployment exists: kubectl -n $NS get deploy $DEPLOY"
gt "$peak" "$MIN" ||
  fail "deployment/$DEPLOY never ran more than $MIN replica(s) in this run, so it did not scale out." \
    "Drive a burst with the ScaledObject in place: $BURST" \
    "Watch the queue and the replicas: kubectl -n $NS get hpa keda-hpa-$SO -w"

desired=$(prom "max_over_time(kube_horizontalpodautoscaler_status_desired_replicas{namespace=\"$NS\",horizontalpodautoscaler=\"keda-hpa-$SO\"}[${WINDOW}s])") || prom_down
[ -n "$desired" ] && gt "$desired" "$MIN" ||
  fail "the KEDA autoscaler never asked for more than $MIN replica(s), so the extra replicas came from somewhere else, such as kubectl scale." \
    "Let the queue drive it: remove any manual replica count, then drive a burst: $BURST"

# A paused ScaledObject also raises the HPA's desired count, with nothing in
# the queue; the request only counts when requests were waiting at the time.
asked=$(prom "max_over_time((max(kube_horizontalpodautoscaler_status_desired_replicas{namespace=\"$NS\",horizontalpodautoscaler=\"keda-hpa-$SO\"}) > $MIN and on() sum(llamacpp:requests_deferred{namespace=\"$NS\"}) >= 1)[${WINDOW}s:15s])") || prom_down
[ -n "$asked" ] ||
  fail "KEDA asked for more than $MIN replica(s) only while no request was waiting in the queue, so the scale-out did not come from the queue." \
    "Remove any autoscaling.keda.sh/paused-replicas annotation from ScaledObject $SO, then drive a burst: $BURST"

now=$(kubectl -n "$NS" get deployment "$DEPLOY" -o jsonpath='{.spec.replicas}{"\t"}{.status.replicas}' 2>/dev/null) ||
  fail "deployment/$DEPLOY could not be read." "kubectl -n $NS get deploy $DEPLOY"
want=$(printf '%s' "$now" | cut -f1)
have=$(printf '%s' "$now" | cut -f2)
[ "$want" = "$MIN" ] && [ "${have:-0}" = "$MIN" ] ||
  fail "deployment/$DEPLOY still runs ${have:-0} replica(s); the ScaledObject's floor is $MIN." \
    "Once the burst ends and the queue stays empty, KEDA scales it back down. Wait, then verify again: kubectl -n $NS get hpa keda-hpa-$SO -w"

echo "OK: the burst took deployment/$DEPLOY to $peak replicas (KEDA asked for up to $desired) and it is back at $MIN."
