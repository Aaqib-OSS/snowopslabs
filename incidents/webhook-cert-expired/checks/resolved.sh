#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: a new pod like the workload's own
# is admitted in its namespace, the webhook that checks those pods is still
# there and still fails closed, and a pod without the required label is still
# refused by it.
#
# It grades the outcome, so any way of serving the webhook a valid certificate
# passes. Deleting the webhook, switching it to failurePolicy Ignore, or
# narrowing it until it checks nothing gets pods admitted again by giving up
# the rule it enforces, and fails.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="webhook-cert-expired"

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/state.sh"

assert_scaled_up "$NS" "$DEPLOY"

SPEC="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.spec}' 2>/dev/null || true)"
if [ -z "$SPEC" ]; then
  echo "FAIL: could not read the pod template of $NS/$DEPLOY. Is the cluster reachable?" >&2
  exit 1
fi
LABELS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'jsonpath={.spec.template.metadata.labels}' 2>/dev/null || true)"
[ -n "$LABELS" ] || LABELS='{}'

# try_pod <labels as JSON> - ask the API server to create a pod with the
# workload's own spec and these labels, without creating it. Prints what the
# API server said.
try_pod() {
  printf '{"apiVersion":"v1","kind":"Pod","metadata":{"generateName":"admission-check-","namespace":"%s","labels":%s},"spec":%s}' \
    "$NS" "$1" "$SPEC" | kubectl create --dry-run=server -f - -o name 2>&1
}

if ! OUT="$(try_pod "$LABELS")"; then
  echo "FAIL: a new pod of $NS/$DEPLOY is still refused:" >&2
  printf '%s\n' "$OUT" | head -3 | sed 's/^/  /' >&2
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

WEBHOOK="$(fault_state_get "$FAULT" webhook)"
LABEL="$(fault_state_get "$FAULT" label)"
if [ -z "$WEBHOOK" ]; then
  echo "OK: new pods of $NS/$DEPLOY are admitted."
  exit 0
fi

# "<webhook name>|<failurePolicy>" for each webhook in the configuration.
if ! HOOKS="$(kubectl get validatingwebhookconfiguration "$WEBHOOK" \
  -o 'jsonpath={range .webhooks[*]}{.name}{"|"}{.failurePolicy}{"\n"}{end}' 2>/dev/null)" || [ -z "$HOOKS" ]; then
  echo "FAIL: the ValidatingWebhookConfiguration $WEBHOOK is gone, and with it the rule that every pod carries the $LABEL label." >&2
  echo "  Pods are admitted again, but nothing checks them. Keep the webhook and give it a certificate that is valid." >&2
  exit 1
fi
if printf '%s\n' "$HOOKS" | awk -F'|' '$2 == "Ignore" { found = 1 } END { exit !found }'; then
  echo "FAIL: the webhook in $WEBHOOK is set to failurePolicy Ignore, so pods skip the $LABEL rule whenever it cannot be asked." >&2
  echo "  That is a stopgap, not a fix: the certificate is still the problem. Renew it and set failurePolicy back to Fail." >&2
  exit 1
fi

# The label rule still has to bite: a pod without the label is refused, and by
# this webhook, not by some other admission check.
if OUT="$(try_pod '{}')"; then
  echo "FAIL: a pod without the $LABEL label is admitted in $NS: the webhook no longer checks pods there." >&2
  echo "  Its rules or namespaceSelector were changed. Point it at pods in $NS again." >&2
  exit 1
fi
for hook in $(printf '%s\n' "$HOOKS" | cut -d'|' -f1); do
  case "$OUT" in
    *"admission webhook \"$hook\" denied the request"*)
      echo "OK: new pods of $NS/$DEPLOY are admitted, and the $LABEL rule still refuses a pod without the label."
      exit 0
      ;;
  esac
done
echo "FAIL: a pod without the $LABEL label is refused in $NS, but not by the webhook in $WEBHOOK:" >&2
printf '%s\n' "$OUT" | head -3 | sed 's/^/  /' >&2
exit 1
