#!/usr/bin/env bash
set -uo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
REL="${TARGET_WORKLOAD:-go-api}"
FAULT="helm-release-stuck"
# shellcheck source=incidents/_lib/state.sh
. "$(cd "$(dirname "$0")/../_lib" && pwd)/state.sh"
# shellcheck source=incidents/_lib/marks.sh
. "$(cd "$(dirname "$0")/../_lib" && pwd)/marks.sh"

REVISION="$(fault_state_get "$FAULT" revision)"

# Only a revision still in a pending state is removed: one a rollback already
# moved on is part of the history a fix is meant to keep.
PENDING="$(kubectl -n "$NS" get secret \
  -l "owner=helm,name=$REL,status in (pending-install,pending-upgrade,pending-rollback)" \
  -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
for name in $PENDING; do
  echo "Removing the unfinished revision $name..."
  kubectl -n "$NS" delete secret "$name" --ignore-not-found >/dev/null 2>&1 || true
done

# Removing the pending revision leaves the last deployed one in charge. Roll
# back only when the release is still not deployed and the recorded revision
# is still in its history.
if ! command -v helm >/dev/null 2>&1; then
  echo "helm is not installed, so the release state was not checked."
else
  ROWS="$(helm -n "$NS" history "$REL" --max 256 -o json 2>/dev/null | tr '}' '\n' |
    sed -n 's/.*"revision":\([0-9][0-9]*\).*"status":"\([^"]*\)".*/\1 \2/p' || true)"
  LATEST="$(printf '%s\n' "$ROWS" | sort -n | tail -1)"
  if [ -z "$ROWS" ]; then
    echo "Release $REL has no history in $NS, so there is nothing to restore. The app is left as it is."
  elif [ "${LATEST#* }" != deployed ]; then
    if [ -n "$REVISION" ] && printf '%s\n' "$ROWS" | awk -v n="$REVISION" '$1 == n { f = 1 } END { exit !f }'; then
      echo "Rolling $REL back to revision $REVISION..."
      helm -n "$NS" rollback "$REL" "$REVISION" >/dev/null 2>&1 ||
        echo "helm could not roll back to revision $REVISION. Check: helm -n $NS history $REL"
    else
      echo "The recorded revision is not in the history of $REL, so it cannot be restored. Check: helm -n $NS history $REL"
    fi
  fi
fi

clear_marks "$NS" "$REL"
fault_state_clear "$FAULT"
echo "Resolved."
exit 0
