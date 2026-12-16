#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="exec-format-error"
MARK="labfault-$FAULT"
RELEASE_TAG="v1.8.4"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

ORIGINAL="$(fault_state_get "$FAULT" original-image)"
ORIG_REPLICAS="$(fault_state_get "$FAULT" replicas)"
CURRENT="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
CONTAINER="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec.containers[0].name}' 2>/dev/null || true)"

# With no record and the release still deployed, read the image off the pod
# that is still serving, as a person would.
if [ -z "$ORIGINAL" ]; then
  case "$CURRENT" in
    *:"$RELEASE_TAG")
      SELECTOR="$(workload_selector "$NS" "$DEPLOY")"
      ORIGINAL="$(kubectl -n "$NS" get pods -l "${SELECTOR:-app.kubernetes.io/name=$DEPLOY}" \
        --field-selector=status.phase=Running \
        -o 'jsonpath={range .items[*]}{.status.containerStatuses[0].ready}{" "}{.spec.containers[0].image}{"\n"}{end}' \
        2>/dev/null | awk -v tag=":$RELEASE_TAG" '$1 == "true" && substr($2, length($2) - length(tag) + 1) != tag { print $2; exit }' || true)"
      [ -z "$ORIGINAL" ] || echo "No original recorded - recovering the image from the pod still serving."
      ;;
  esac
fi

# Resolve also runs after a hand fix passes the check, so an image that is not
# the release's is left alone: the learner may have shipped a newer good one.
case "$CURRENT" in
  *:"$RELEASE_TAG") ;;
  *) ORIGINAL="" ;;
esac

if [ -n "$ORIGINAL" ] && [ -n "$CONTAINER" ]; then
  echo "Restoring image $ORIGINAL..."
  kubectl -n "$NS" set image "deploy/$DEPLOY" "$CONTAINER=$ORIGINAL" >/dev/null || true
else
  case "$CURRENT" in
    *:"$RELEASE_TAG")
      echo "WARNING: $NS/$DEPLOY still runs $CURRENT and nothing records what it" >&2
      echo "  replaced, so this cannot put it back. Recover with:" >&2
      echo "    kubectl -n $NS rollout undo deploy/$DEPLOY" >&2
      ;;
    *) echo "Image already restored." ;;
  esac
fi

# A paused rollout ignores the restored image until it is resumed.
if [ "$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.paused}' 2>/dev/null || true)" = "true" ]; then
  echo "Resuming the paused rollout..."
  kubectl -n "$NS" rollout resume "deploy/$DEPLOY" >/dev/null || true
fi

# Fewer replicas than the workload ran with is a hand fix that hid the crash.
CURRENT_REPLICAS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.replicas}' 2>/dev/null || true)"
case "$ORIG_REPLICAS$CURRENT_REPLICAS" in
  '' | *[!0-9]*) ;;
  *)
    if [ -n "$ORIG_REPLICAS" ] && [ -n "$CURRENT_REPLICAS" ] && [ "$CURRENT_REPLICAS" -lt "$ORIG_REPLICAS" ]; then
      echo "Restoring $ORIG_REPLICAS replicas..."
      kubectl -n "$NS" scale "deploy/$DEPLOY" --replicas="$ORIG_REPLICAS" >/dev/null || true
    fi
    ;;
esac

# The release image stays loaded on the nodes: removing it needs a shell on
# each node, and an unused image harms nothing.
fault_state_clear "$FAULT"
# Drop the labfault-* annotations an earlier drill may have left behind.
# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"

MON_NS="${MONITORING_NAMESPACE:-monitoring}"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
echo "Resolved."
