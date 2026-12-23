#!/bin/sh
# Every CoreDNS pod still answers for the cluster's own names, so a change to
# its configuration has not taken DNS down.
set -eu
. "$(dirname "$0")/_dns.sh"

want=$(kubectl -n "$NS" get service orders -o jsonpath='{.spec.clusterIP}')
ips=$(dns_pods)
for ip in $ips; do
  got=$(lookup "@$ip" orders.dns-lab.svc.cluster.local)
  [ "$got" = "$want" ] || fail "the CoreDNS pod at $ip does not resolve orders.dns-lab.svc.cluster.local: ${got:-no answer}." \
    "A Corefile it cannot read stops it. Its reason: kubectl -n kube-system logs -l k8s-app=kube-dns --tail=20"
done
echo "OK: every CoreDNS pod answers for the cluster's own names"
