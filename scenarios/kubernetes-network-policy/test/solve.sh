#!/bin/sh
# The six rules as policies, for the cluster suite.
set -eu
. "$PROJECT_ROOT/src/test/cluster/solve-lib.sh"
ns=rules-shop

told() { kubectl -n "$ns" get configmap rules -o "jsonpath={.data.$1}"; }
for file in default-deny web-to-api api-to-bank; do
  render kubernetes-network-policy "manifests/$file.yaml" |
    sed "s#<bank-network>#$(told bank-network)#; s#<retired-ip>#$(told retired-ip)#" | kubectl apply -f -
done
kubectl apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: customers-call-web
  namespace: rules-shop
spec:
  podSelector:
    matchLabels:
      app: web
  policyTypes: [Ingress]
  ingress:
    - ports:
        - port: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-calls-db
  namespace: rules-shop
spec:
  podSelector:
    matchLabels:
      app: api
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: db
      ports:
        - port: 5432
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: db-takes-api
  namespace: rules-shop
spec:
  podSelector:
    matchLabels:
      app: db
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: api
      ports:
        - port: 5432
---
# The ops team's policy, with both selectors in one item and its port.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ops-metrics
  namespace: rules-shop
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: rules-ops
          podSelector:
            matchLabels:
              app: scraper
      ports:
        - port: 9100
YAML
answers() { kubectl -n "$ns" exec deploy/api -c app -- curl -sf -m 5 -o /dev/null "http://$1/hostname"; }
wait_until 60 "db answering api" answers db:5432
wait_until 60 "the bank answering api" answers "$(told bank-servers | cut -d' ' -f1):8443"
