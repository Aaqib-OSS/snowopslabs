#!/bin/sh
# storefront reaches both catalog pods on one name, and nothing outside the
# cluster was opened for it.
set -eu
. "$(dirname "$0")/../scripts/_outside.sh"

type=$(kubectl -n "$NS" get service catalog -o jsonpath='{.spec.type}' 2>/dev/null) || type=""
[ -n "$type" ] || fail "there is no Service named catalog in $NS." \
  "storefront calls http://catalog, so the Service's name and its port 80 are given; the pods listen on 8080."
[ "$type" = ClusterIP ] || fail "catalog is of type $type, which opens it to callers outside the cluster." \
  "Its only caller is a pod. Type ClusterIP is enough."

names=""
i=0
while [ "$i" -lt 20 ]; do
  names="$names$(from_storefront http://catalog/hostname)
"
  i=$((i + 1))
done
seen=$(printf '%s' "$names" | grep '^catalog-' | sort -u | grep -c . || true)
[ "$seen" -gt 0 ] || fail "storefront gets no answer from http://catalog." \
  "Compare the Service's port and targetPort with the pods: kubectl -n $NS describe service catalog"
[ "$seen" -ge 2 ] || fail "only one catalog pod answers behind the Service, out of 20 calls." \
  "Look at who is behind it: kubectl -n $NS get endpointslices -l kubernetes.io/service-name=catalog"
echo "OK: storefront reaches both catalog pods on http://catalog, and only from inside"
