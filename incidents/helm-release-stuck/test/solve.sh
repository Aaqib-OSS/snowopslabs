#!/bin/sh
# The hand fix from solution.md, for the cluster suite: roll the release back to
# its last deployed revision, or remove only the unfinished revision when the
# rollback is refused.
set -eu
NS="$WORKLOAD_NAMESPACE"
REL="$WORKLOAD_NAME"
rev=$(helm -n "$NS" history "$REL" --max 256 -o json | tr '}' '\n' |
  sed -n 's/.*"revision":\([0-9][0-9]*\).*"status":"deployed".*/\1/p' | tail -1)
helm -n "$NS" rollback "$REL" "$rev" ||
  kubectl -n "$NS" delete secret -l "owner=helm,name=$REL,status=pending-upgrade"
