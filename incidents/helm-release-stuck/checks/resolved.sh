#!/usr/bin/env bash
# Passes (exit 0) when the fault is resolved: the release's latest revision is
# deployed, the history from before the fault is still there, and the
# Deployment is available.
#
# It grades the outcome, so a rollback and a removed pending revision both
# pass. Uninstalling and reinstalling restarts the history, and fails.
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
REL="${TARGET_WORKLOAD:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="helm-release-stuck"

LIB="$(cd "$(dirname "$0")/../../_lib" && pwd)"
# shellcheck source=/dev/null
. "$LIB/assert.sh"
# shellcheck source=/dev/null
. "$LIB/state.sh"

if ! command -v helm >/dev/null 2>&1; then
  echo "FAIL: helm is not installed, so the state of release $REL cannot be read." >&2
  exit 1
fi

if ! HIST="$(helm -n "$NS" history "$REL" --max 256 -o json 2>&1)"; then
  echo "FAIL: helm cannot read release $REL in namespace $NS: $(printf '%s' "$HIST" | head -1)" >&2
  exit 1
fi
ROWS="$(printf '%s' "$HIST" | tr '}' '\n' |
  sed -n 's/.*"revision":\([0-9][0-9]*\).*"status":"\([^"]*\)".*/\1 \2/p')"
if [ -z "$ROWS" ]; then
  echo "FAIL: release $REL in namespace $NS has no revisions." >&2
  exit 1
fi

LATEST="$(printf '%s\n' "$ROWS" | sort -n | tail -1)"
if [ "${LATEST#* }" != deployed ]; then
  echo "FAIL: the latest revision of release $REL is ${LATEST%% *}, with status ${LATEST#* }, not deployed." >&2
  echo "  Stuck? '${LAB_HINT_COMMAND:-labctl incident hint}' walks you in.${LAB_HINT_COST:+ Each hint costs ${LAB_HINT_COST}% of the score.}" >&2
  exit 1
fi

# The history recorded before the fault must still be there: a release that was
# removed and installed again starts over at revision 1 with a new Secret.
REVISION="$(fault_state_get "$FAULT" revision)"
if [ -n "$REVISION" ]; then
  WANT_UID="$(fault_state_get "$FAULT" uid)"
  GOT_UID="$(kubectl -n "$NS" get secret "sh.helm.release.v1.$REL.v$REVISION" \
    -o 'jsonpath={.metadata.uid}' 2>/dev/null || true)"
  if ! printf '%s\n' "$ROWS" | awk -v n="$REVISION" '$1 == n { f = 1 } END { exit !f }' ||
    { [ -n "$WANT_UID" ] && [ "$GOT_UID" != "$WANT_UID" ]; }; then
    echo "FAIL: revision $REVISION of release $REL is not in its history as it was: the history was lost or restarted." >&2
    echo "  A working release is not enough; its revisions have to survive the fix." >&2
    exit 1
  fi
fi

assert_workload_healthy "$NS" "$DEPLOY"

echo "OK: release $REL is deployed at revision ${LATEST%% *} with its history intact, and $NS/$DEPLOY is available."
