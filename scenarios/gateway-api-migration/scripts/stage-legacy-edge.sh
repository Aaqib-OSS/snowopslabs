#!/bin/sh
# Stage the shop's current edge: an Ingress that strips /shop with the active
# ingress controller's own mechanism, and the address the traffic client uses to
# reach that controller from inside the cluster.
#
# traefik has no rewrite annotation, so it gets a stripPrefix Middleware that the
# Ingress names in an annotation. ingress-nginx rewrites with a regex path and
# annotations alone. Both serve /shop/version as the app's /version.
set -eu

NS=gw-shop
CLASS="${INGRESS_CLASS:-traefik}"
HOST="shop.${DOMAIN_SUFFIX:-${CLUSTER_NAME:-snowops}.localhost}"

case "$CLASS" in
  traefik) ADDR=traefik.traefik.svc.cluster.local ;;
  nginx) ADDR=ingress-nginx-controller.ingress-nginx.svc.cluster.local ;;
  *)
    echo "ERROR: this scenario stages an Ingress for traefik or nginx, and INGRESS_CLASS is '$CLASS'." >&2
    echo "       Set INGRESS_PROVIDER=traefik or INGRESS_PROVIDER=nginx, then re-run: labctl scenario up gateway-api-migration --force" >&2
    exit 1
    ;;
esac

if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
  echo "ERROR: namespace $NS does not exist; the shop manifest has not been applied." >&2
  echo "       Re-run: labctl scenario up gateway-api-migration --force" >&2
  exit 1
fi

echo "Staging the shop Ingress for the $CLASS ingress controller (host $HOST)..."

if [ "$CLASS" = traefik ]; then
  kubectl apply -f - <<EOF
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata:
  name: strip-shop
  namespace: $NS
spec:
  stripPrefix:
    prefixes:
      - /shop
EOF
  kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: shop
  namespace: $NS
  annotations:
    traefik.ingress.kubernetes.io/router.middlewares: $NS-strip-shop@kubernetescrd
spec:
  ingressClassName: traefik
  rules:
    - host: $HOST
      http:
        paths:
          - path: /shop
            pathType: Prefix
            backend:
              service:
                name: shop-v1
                port:
                  number: 80
EOF
else
  kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: shop
  namespace: $NS
  annotations:
    nginx.ingress.kubernetes.io/use-regex: "true"
    nginx.ingress.kubernetes.io/rewrite-target: /\$2
spec:
  ingressClassName: nginx
  rules:
    - host: $HOST
      http:
        paths:
          - path: /shop(/|\$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: shop-v1
                port:
                  number: 80
EOF
fi

kubectl -n "$NS" create configmap shop-edge \
  --from-literal=ingress_addr="$ADDR" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "The shop is served through the $CLASS Ingress at http://$HOST/shop/."
