#!/usr/bin/env bash
# Access for a team server's participants in a namespace a fault is fixed in.
#
# Sourced, not executed:
#   . "$(cd "$(dirname "$0")/../_lib" && pwd)/participants.sh"
#
# Participants work in the apps' namespaces with the kubeconfig `labctl users
# kubeconfig` gives them. A fault whose fix or diagnosis needs another
# namespace grants it here. The roles are in platform/_rbac/participant.yaml.

# grant_participants <namespace> [clusterrole] - bind the role (default
# lab-participant-app) to every participant in <namespace>. It does nothing in
# a lab that has given out no participant kubeconfig, and never fails the
# inject: the fault works without it.
grant_participants() {
  kubectl get namespace lab-participants >/dev/null 2>&1 || return 0
  kubectl -n "$1" create rolebinding lab-participants \
    "--clusterrole=${2:-lab-participant-app}" \
    --group=system:serviceaccounts:lab-participants \
    --dry-run=client -o yaml | kubectl -n "$1" apply -f - >/dev/null 2>&1 ||
    echo "Note: participants could not be given access to everything this incident touches. The operator's kubeconfig has it." >&2
}

# revoke_participants <namespace> - remove what grant_participants bound, for a
# namespace that outlives the fault.
revoke_participants() {
  kubectl get namespace lab-participants >/dev/null 2>&1 || return 0
  kubectl -n "$1" delete rolebinding lab-participants --ignore-not-found >/dev/null 2>&1 || true
}
