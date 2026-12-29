#!/usr/bin/env bash
set -euo pipefail

NS="${TARGET_NAMESPACE:-go-api}"
DEPLOY="${TARGET_WORKLOAD:-go-api}"
FAULT="volume-permission-denied"
MARK="labfault-$FAULT"
MON_NS="${MONITORING_NAMESPACE:-monitoring}"
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=incidents/_lib/state.sh
. "$LIB/state.sh"
# shellcheck source=incidents/_lib/workload.sh
. "$LIB/workload.sh"

# not_restored <what failed> - stop before the record goes: it holds the original
# values, which a second run needs.
not_restored() {
  echo "FAIL: could not $1, so the incident is not resolved. Its record of the original values is kept." >&2
  echo "  Run it again to finish: labctl incident resolve $FAULT" >&2
  exit 1
}

CLAIM="$(fault_state_get "$FAULT" claim)"
if [ -z "$CLAIM" ]; then
  echo "No record of the release, so the containers and volumes of $NS/$DEPLOY are left as they are."
  echo "  To go back to the release before: kubectl -n $NS rollout undo deploy/$DEPLOY"
else
  # What the app had before the release, which is not the fault's to remove.
  # inject.sh leaves none of these empty, so an empty one could not be read.
  CONTAINERS_BEFORE="$(fault_state_get "$FAULT" containers-before)"
  INITS_BEFORE="$(fault_state_get "$FAULT" inits-before)"
  VOLUMES_BEFORE="$(fault_state_get "$FAULT" volumes-before)"
  CLAIMS_BEFORE="$(fault_state_get "$FAULT" claims-before)"
  SECURITY_BEFORE="$(fault_state_get "$FAULT" original-security)"
  STRATEGY_BEFORE="$(fault_state_get "$FAULT" original-strategy)"
  if [ -z "$CONTAINERS_BEFORE" ] || [ -z "$INITS_BEFORE" ] || [ -z "$VOLUMES_BEFORE" ] || [ -z "$CLAIMS_BEFORE" ] ||
    [ -z "$SECURITY_BEFORE" ] || [ -z "$STRATEGY_BEFORE" ]; then
    not_restored "read what $NS/$DEPLOY had before the release"
  fi
  # A Deployment that was deleted has nothing to put back. One that cannot be
  # read is another matter.
  FOUND="$(kubectl -n "$NS" get deploy "$DEPLOY" --ignore-not-found -o name)" ||
    not_restored "read deployment $NS/$DEPLOY"
  CLAIMS="$CLAIM"
  if [ -n "$FOUND" ]; then
    # One line for each part of the pod:
    #   containers|<index>|<name>       mounts|containers|<container index>|<index>|<volume>
    #   initContainers|<index>|<name>   volumes|<index>|<name>|<claim>
    # shellcheck disable=SC2016 # the variables are the template's own
    PARTS="$(kubectl -n "$NS" get deploy "$DEPLOY" -o 'go-template={{with .spec.template.spec}}{{range $i, $c := .containers}}containers|{{$i}}|{{$c.name}}{{"\n"}}{{range $j, $m := $c.volumeMounts}}mounts|containers|{{$i}}|{{$j}}|{{$m.name}}{{"\n"}}{{end}}{{end}}{{range $i, $c := .initContainers}}initContainers|{{$i}}|{{$c.name}}{{"\n"}}{{range $j, $m := $c.volumeMounts}}mounts|initContainers|{{$i}}|{{$j}}|{{$m.name}}{{"\n"}}{{end}}{{end}}{{range $i, $v := .volumes}}volumes|{{$i}}|{{$v.name}}|{{with $v.persistentVolumeClaim}}{{.claimName}}{{end}}{{"\n"}}{{end}}{{end}}')" ||
      not_restored "read the containers and volumes of $NS/$DEPLOY"

    # What the app did not have before the release goes, whatever a hand fix
    # added or renamed: its containers, init containers and volumes, and the
    # mounts of those volumes in the containers that stay. The highest index
    # goes first, so a removal does not shift the ones still to come.
    OPS="$(printf '%s\n' "$PARTS" | awk -F'|' \
      -v containers="$CONTAINERS_BEFORE" -v inits="$INITS_BEFORE" -v volumes="$VOLUMES_BEFORE" '
      function had(list, name) { return index(" " list " ", " " name " ") > 0 }
      function drop(path) { ops = ops sep "{\"op\":\"remove\",\"path\":\"/spec/template/spec/" path "\"}"; sep = "," }
      $1 == "containers"     { nc = $2 + 1; if (!had(containers, $3)) gone["containers", $2] = 1 }
      $1 == "initContainers" { ni = $2 + 1; if (!had(inits, $3)) gone["initContainers", $2] = 1 }
      $1 == "volumes"        { nv = $2 + 1; if (!had(volumes, $3)) { gone["volumes", $2] = 1; lost[$3] = 1 } }
      $1 == "mounts"         { n++; kind[n] = $2; of[n] = $3; at[n] = $4; vol[n] = $5 }
      END {
        for (k = n; k > 0; k--)
          if ((vol[k] in lost) && !((kind[k], of[k]) in gone)) drop(kind[k] "/" of[k] "/volumeMounts/" at[k])
        for (i = nc - 1; i >= 0; i--) if (("containers", i) in gone) drop("containers/" i)
        for (i = ni - 1; i >= 0; i--) if (("initContainers", i) in gone) drop("initContainers/" i)
        for (i = nv - 1; i >= 0; i--) if (("volumes", i) in gone) drop("volumes/" i)
        print ops
      }')"
    CLAIMS="$CLAIM $(printf '%s\n' "$PARTS" | awk -F'|' '$1 == "volumes" && $4 != "" { printf "%s ", $4 }')"

    # put_back <path> <recorded JSON> - restore one field when it differs.
    put_back() {
      [ "$2" != none ] || return 0
      now="$(kubectl -n "$NS" get deploy "$DEPLOY" -o "jsonpath={$(printf '%s' "$1" | tr / .)}")" ||
        not_restored "read deployment $NS/$DEPLOY"
      [ "$now" = "$2" ] || OPS="${OPS:+$OPS,}{\"op\":\"add\",\"path\":\"$1\",\"value\":$2}"
    }
    put_back /spec/template/spec/securityContext "$SECURITY_BEFORE"
    put_back /spec/strategy "$STRATEGY_BEFORE"
    if [ -n "$OPS" ]; then
      echo "Taking the archiver and its volume off $NS/$DEPLOY..."
      kubectl -n "$NS" patch deploy "$DEPLOY" --type=json -p "[$OPS]" >/dev/null ||
        not_restored "restore deployment $NS/$DEPLOY"
    else
      echo "The release is already gone from $NS/$DEPLOY."
    fi
    restore_replicas "$NS" "$DEPLOY" "$(fault_state_get "$FAULT" replicas)"
  fi

  # A claim the app had before the release is not the fault's to delete. In the
  # background: a claim waits for the last pod that uses it.
  kubectl -n "$NS" delete pod "$CLAIM-restore" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  GOING=""
  for claim in $CLAIMS; do
    case " $CLAIMS_BEFORE " in
      *" $claim "*) ;;
      *)
        kubectl -n "$NS" delete pvc "$claim" --ignore-not-found --wait=false >/dev/null ||
          not_restored "delete the claim $claim"
        GOING="$GOING $claim"
        ;;
    esac
  done
fi

# shellcheck source=incidents/_lib/marks.sh
. "$LIB/marks.sh"
clear_marks "$NS" "$DEPLOY"
kubectl delete prometheusrule "$MARK" labfault-silent -n "$MON_NS" --ignore-not-found 2>/dev/null || true

echo "Waiting for the rollout to complete..."
kubectl -n "$NS" rollout status "deploy/$DEPLOY" --timeout=120s || true
for claim in ${GOING:-}; do
  kubectl -n "$NS" wait --for=delete "pvc/$claim" --timeout=60s >/dev/null 2>&1 || true
done
fault_state_clear "$FAULT"
echo "Resolved."
