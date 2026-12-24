#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the deleted preview's namespace is
# gone (or was made again), no MockService is left half deleted, the mock the
# deleted preview used is gone too, and the preview still in use is untouched.
#
# Clearing the namespace's own finalizer makes the namespace disappear and
# leaves the MockService in the API server; clearing the MockService's finalizer
# without removing its mock leaves the mock running. Both fail.
set -euo pipefail
FAULT="namespace-stuck-terminating"
LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

NAMESPACES="$(kubectl get namespaces -o 'jsonpath={range .items[*]}{.metadata.name}={.status.phase}{"\n"}{end}' 2>/dev/null || true)"
recorded=0
fault_recorded "$FAULT" || recorded=$?
if [ -z "$NAMESPACES" ] || [ "$recorded" -eq 2 ]; then
  echo "FAIL: could not list the namespaces. Is the cluster reachable? kubectl get nodes" >&2
  exit 1
fi
# With no record there is no preview environment to look for.
if [ "$recorded" -ne 0 ]; then
  echo "OK: no preview environment is being deleted."
  exit 0
fi

DELETED_NS="$(fault_state_get "$FAULT" deleted-namespace)"
LIVE_NS="$(fault_state_get "$FAULT" live-namespace)"
MOCKS_NS="$(fault_state_get "$FAULT" mocks-namespace)"
CRD="$(fault_state_get "$FAULT" crd)"
DELETED_MOCK="$(fault_state_get "$FAULT" deleted-mock)"
LIVE_MOCK="$(fault_state_get "$FAULT" live-mock)"
if [ -z "$DELETED_NS" ] || [ -z "$LIVE_NS" ] || [ -z "$MOCKS_NS" ] || [ -z "$CRD" ] ||
  [ -z "$DELETED_MOCK" ] || [ -z "$LIVE_MOCK" ]; then
  echo "FAIL: could not read the state of the lab. Is the cluster reachable? kubectl get nodes" >&2
  exit 1
fi

if printf '%s\n' "$NAMESPACES" | grep -qx "$DELETED_NS=Terminating"; then
  echo "FAIL: the namespace $DELETED_NS is still Terminating." >&2
  echo "  Its own status says what it waits for. Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

# One "<namespace>/<name>=<when it was deleted>" line for each MockService.
if ! MOCKS="$(kubectl get "$CRD" -A -o 'jsonpath={range .items[*]}{.metadata.namespace}/{.metadata.name}={.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null)"; then
  echo "FAIL: the MockServices cannot be listed. If their definition ($CRD) was deleted, the mock of $LIVE_NS went with it, and that preview is in use." >&2
  exit 1
fi
HALF_DELETED="$(printf '%s\n' "$MOCKS" | awk -F= '$2 != "" { print $1; exit }')"
if [ -n "$HALF_DELETED" ]; then
  gone_ns="${HALF_DELETED%%/*}"
  echo "FAIL: the MockService $HALF_DELETED is still in the API server, waiting to be deleted." >&2
  if ! printf '%s\n' "$NAMESPACES" | grep -q "^$gone_ns="; then
    echo "  Its namespace is gone, so it cannot be edited: make the namespace again, finish the MockService's cleanup, then delete the namespace." >&2
  fi
  exit 1
fi
if ! printf '%s\n' "$NAMESPACES" | grep -qx "$LIVE_NS=Active" ||
  ! printf '%s\n' "$MOCKS" | grep -q "^$LIVE_NS/.*=\$"; then
  echo "FAIL: the preview environment $LIVE_NS is in use, and it or its MockService is gone." >&2
  echo "  Only $DELETED_NS was to be removed. 'labctl incident resolve' puts the lab back." >&2
  exit 1
fi

if ! LEFT="$(kubectl -n "$MOCKS_NS" get "deploy/$DELETED_MOCK" "svc/$DELETED_MOCK" --ignore-not-found -o name 2>/dev/null)"; then
  echo "FAIL: could not look for the mock in $MOCKS_NS. Is the cluster reachable?" >&2
  exit 1
fi
if [ -n "$LEFT" ]; then
  echo "FAIL: $DELETED_NS is gone, but something it used still runs in $MOCKS_NS: $(printf '%s' "$LEFT" | tr '\n' ' ')" >&2
  echo "  The preview was to go with everything it used. Finish the cleanup the finalizer was holding for." >&2
  exit 1
fi
READY="$(kubectl -n "$MOCKS_NS" get deploy "$LIVE_MOCK" -o 'jsonpath={.status.readyReplicas}' 2>/dev/null || true)"
SERVICE="$(kubectl -n "$MOCKS_NS" get svc "$LIVE_MOCK" -o name 2>/dev/null || true)"
if [ "${READY:-0}" -lt 1 ] || [ -z "$SERVICE" ]; then
  echo "FAIL: the mock $MOCKS_NS/$LIVE_MOCK, which $LIVE_NS uses, is not running." >&2
  echo "  Only the mock of $DELETED_NS was to be removed. 'labctl incident resolve' puts the lab back." >&2
  exit 1
fi

echo "OK: $DELETED_NS is gone with its MockService and its mock, and $LIVE_NS still has its own."
