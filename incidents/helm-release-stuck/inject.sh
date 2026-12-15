#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
REL="${TARGET_WORKLOAD:-go-api}"
FAULT="helm-release-stuck"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"

SELECT="owner=helm,name=$REL"
PENDING_SELECT="$SELECT,status in (pending-install,pending-upgrade,pending-rollback)"
VERSIONS='jsonpath={range .items[*]}{.metadata.labels.version}{"\n"}{end}'

# A release already in a pending state is the fault; injecting again changes
# nothing.
PENDING="$(kubectl -n "$NS" get secret -l "$PENDING_SELECT" \
  -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
if [ -n "$PENDING" ]; then
  echo "Fault already injected - nothing to do."
  exit 0
fi

# The revision to leave behind is the latest deployed one; the new pending
# revision goes after the highest revision of any status.
DEPLOYED="$(kubectl -n "$NS" get secret -l "$SELECT,status=deployed" -o "$VERSIONS" 2>/dev/null |
  sort -n | tail -1 || true)"
HIGHEST="$(kubectl -n "$NS" get secret -l "$SELECT" -o "$VERSIONS" 2>/dev/null |
  sort -n | tail -1 || true)"
if [ -z "$DEPLOYED" ]; then
  echo "FAIL: no deployed Helm release named $REL in namespace $NS." >&2
  echo "  Deploy the app first: labctl app deploy $REL" >&2
  exit 1
fi
NEXT=$((${HIGHEST:-$DEPLOYED} + 1))
BASE="sh.helm.release.v1.$REL.v$DEPLOYED"
PENDING_NAME="sh.helm.release.v1.$REL.v$NEXT"

# Helm keeps a release as base64(gzip(JSON)) in the Secret, and the API
# base64-encodes the Secret data again. The new revision is the deployed one
# with its status, version and description set the way an unfinished upgrade
# leaves them.
RAW="$(kubectl -n "$NS" get secret "$BASE" -o 'jsonpath={.data.release}')"
JSON="$(printf '%s' "$RAW" | base64 -d | base64 -d | gunzip)" || {
  echo "FAIL: cannot read the release payload of $NS/$BASE." >&2
  exit 1
}
# The cancelled upgrade carries its own time, in local time with an RFC 3339
# offset as Helm writes it, so `helm history` shows it in the same zone.
NOW="$(date +%Y-%m-%dT%H:%M:%S)$(date +%z | sed 's/\(..\)$/:\1/')"
EDITED="$(printf '%s' "$JSON" | sed \
  -e 's/"status":"deployed"/"status":"pending-upgrade"/' \
  -e "s/\"last_deployed\":\"[^\"]*\"/\"last_deployed\":\"$NOW\"/" \
  -e 's/"description":"[^"]*"/"description":"Preparing upgrade"/' \
  -e "s/,\"version\":$DEPLOYED,\"namespace\"/,\"version\":$NEXT,\"namespace\"/")"
case "$EDITED" in
  *'"status":"pending-upgrade"'*",\"version\":$NEXT,\"namespace\""*) ;;
  *)
    echo "FAIL: the release payload of $NS/$BASE is not in the shape this fault edits." >&2
    exit 1
    ;;
esac
DATA="$(printf '%s' "$EDITED" | gzip -c | base64 | tr -d '\n' | base64 | tr -d '\n')"

# The Secret's UID tells a later check whether the history it graded is the
# one that existed before the fault.
BASE_UID="$(kubectl -n "$NS" get secret "$BASE" -o 'jsonpath={.metadata.uid}' 2>/dev/null || true)"

echo "Applying a release update to $NS/$REL..."
fault_state_save "$FAULT" "release=$REL" "namespace=$NS" "revision=$DEPLOYED" \
  "pending=$PENDING_NAME" "uid=$BASE_UID"
# create, not apply: apply would copy the payload into an annotation that no
# Secret Helm writes carries, and that is capped at 256 KiB.
kubectl -n "$NS" create -f - >/dev/null <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: $PENDING_NAME
  namespace: $NS
  labels:
    name: $REL
    owner: helm
    status: pending-upgrade
    version: "$NEXT"
type: helm.sh/release.v1
data:
  release: $DATA
YAML

echo "Done."
