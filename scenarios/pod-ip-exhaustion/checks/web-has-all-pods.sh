#!/bin/sh
# All 30 web pods run, with addresses from the block of the node they are on.
set -eu
. "$(dirname "$0")/../scripts/_plugin.sh"

want=$(kubectl -n "$NS" get deployment web -o jsonpath='{.spec.replicas} {.status.readyReplicas}' 2>/dev/null) || want=""
[ -n "$want" ] || fail "there is no Deployment named web in $NS." "Start the drill again: labctl scenario up pod-ip-exhaustion --force"
[ "${want% *}" -ge 30 ] || fail "web is scaled down to ${want% *} pods. The shop needs 30." "kubectl -n $NS scale deployment web --replicas=30"
ready=${want#* }
[ "${ready:-0}" -ge 30 ] || fail "${ready:-0} of web's 30 pods are ready." \
  "Look at one that is not: kubectl -n $NS get events --field-selector reason=FailedCreatePodSandBox | tail -3"

pods=$(kubectl get pods -A -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{.spec.hostNetwork}{" "}{.status.podIP}{"\n"}{end}')
stale=$(printf '%s\n' "$pods" | awk -v new="$NEW_RANGE." '$2 != "true" && index($NF, new) != 1 { print $1, $NF }')
[ -z "$stale" ] || fail "these pods still use an address of the old range:" "$stale" \
  "A pod keeps the address it started with, and nobody routes it once its node has a new block. Delete these pods."
echo "OK: all 30 web pods run, and every pod has an address of the new range"
