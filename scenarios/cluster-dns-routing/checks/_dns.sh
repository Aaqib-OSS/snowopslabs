#!/bin/sh
# shellcheck disable=SC2034  # NS is read by the scripts that source this
# Shared by the cluster-dns-routing check scripts; source it, do not run it.

NS=dns-lab

# fail prints each argument on its own line to stderr and exits 1.
fail() {
  echo "FAIL: $1" >&2
  shift
  for line in "$@"; do
    echo "      $line" >&2
  done
  exit 1
}

# in_pod <deployment> <command...> prints what the command prints in its pod.
in_pod() {
  _deploy=$1
  shift
  kubectl -n "$NS" exec "deploy/$_deploy" -- "$@" 2>/dev/null </dev/null || true
}

# lookup [@server] <name> prints the addresses billing gets for a name, and
# leaves out dig's own messages.
lookup() {
  in_pod billing dig +short +time=2 +tries=2 "$@" | grep -v '^;' || true
}

# dns_pods prints the addresses of the cluster's CoreDNS pods, without those on
# their way out, or stops.
dns_pods() {
  _ips=$(kubectl -n kube-system get pods -l k8s-app=kube-dns --field-selector status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.podIP}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null | awk 'NF == 1 { print $1 }') || _ips=""
  [ -n "$_ips" ] || fail "no CoreDNS pod runs." "Look: kubectl -n kube-system get pods -l k8s-app=kube-dns"
  printf '%s\n' "$_ips"
}
