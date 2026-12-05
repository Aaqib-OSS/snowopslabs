#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the pod-reporter's ServiceAccount
# may read the app's pods and services, may do nothing beyond that, and the
# reporter is running and reporting again.
#
# It grades the outcome, so any Role and binding that grant exactly that pass.
# Binding cluster-admin, admin or edit, or granting wildcards, silences the
# Forbidden errors by giving up least privilege, and fails. So does granting the
# `default` ServiceAccount: the reporter runs as pod-reporter and still fails.
set -euo pipefail
NS="${TARGET_NAMESPACE:-go-api}"
OPS_NS=ops
REPORTER=pod-reporter
WHO="system:serviceaccount:$OPS_NS:$REPORTER"

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"

# can_i <args> - print yes or no for `kubectl auth can-i`, and fail when the
# API server did not answer, so an unreachable cluster is never read as "no".
can_i() {
  ans="$(kubectl auth can-i "$@" "--as=$WHO" 2>/dev/null | tail -1 || true)"
  case "$ans" in
    yes | no) printf '%s' "$ans" ;;
    *)
      echo "FAIL: the API server did not answer whether $WHO may $*. Is the cluster reachable?" >&2
      return 1
      ;;
  esac
}

for grant in "get pods" "list pods" "watch pods" "list services"; do
  # shellcheck disable=SC2086 # deliberate word splitting: verb and resource
  ans="$(can_i $grant -n "$NS")" || exit 1
  if [ "$ans" != yes ]; then
    echo "FAIL: $WHO cannot $grant in $NS, so the reporter cannot do its job." >&2
    echo "  Ask the API server what it may do: kubectl auth can-i $grant -n $NS --as=$WHO" >&2
    exit 1
  fi
done

excess() {
  echo "FAIL: $WHO $*, which reporting on pods never needs." >&2
  echo "  Least privilege is required: grant get, list and watch on pods and list on services in $NS, not cluster-admin, admin, edit or wildcards." >&2
  exit 1
}
# Roles bound to the reporter's account cluster-wide, one per line.
# shellcheck disable=SC2016 # the go-template is literal; only the names are spliced in
ROLES="$(kubectl get clusterrolebinding -o \
  'go-template={{range .items}}{{$r := .roleRef.name}}{{range .subjects}}{{if and (eq .kind "ServiceAccount") (eq .name "'"$REPORTER"'") (eq .namespace "'"$OPS_NS"'")}}{{$r}}{{"\n"}}{{end}}{{end}}{{end}}' 2>/dev/null)" || {
  echo "FAIL: could not list ClusterRoleBindings. Is the cluster reachable?" >&2
  exit 1
}
for role in $ROLES; do
  case "$role" in
    cluster-admin | admin | edit) excess "is bound to the ClusterRole $role" ;;
  esac
done
for probe in "delete pods" "get secrets" "create rolebindings"; do
  # shellcheck disable=SC2086 # deliberate word splitting: verb and resource
  ans="$(can_i $probe -n "$NS")" || exit 1
  [ "$ans" != yes ] || excess "can also $probe in $NS"
done
ans="$(can_i '*' '*' --all-namespaces)" || exit 1
[ "$ans" != yes ] || excess "can do everything in every namespace"

assert_scaled_up "$OPS_NS" "$REPORTER"
if ! kubectl -n "$OPS_NS" rollout status "deploy/$REPORTER" --timeout=15s >/dev/null 2>&1; then
  echo "FAIL: the rollout of $OPS_NS/$REPORTER has not completed." >&2
  kubectl -n "$OPS_NS" get pods --no-headers 2>/dev/null | sed 's/^/  /' >&2 || true
  echo "  A pod in CrashLoopBackOff retries on a growing delay: 'kubectl -n $OPS_NS rollout restart deploy/$REPORTER' tries again at once." >&2
  exit 1
fi
LAST="$(kubectl -n "$OPS_NS" logs "deploy/$REPORTER" --tail=1 2>/dev/null || true)"
case "$LAST" in
  *" pods") ;;
  *)
    echo "FAIL: $REPORTER's latest log line is not a report: \"$LAST\"" >&2
    echo "  Stuck? 'labctl incident hint' walks you in." >&2
    exit 1
    ;;
esac
echo "OK: $REPORTER reports on $NS with only the access it needs."
