#!/bin/sh
# Starts the router and the partner outside the cluster, picks the node whose
# address the partner allows, and writes what a learner has to know into the
# ConfigMap network-brief. Safe to run again.
set -eu
. "$(dirname "$0")/_edge.sh"

subnet=$(docker network inspect "$NETWORK" -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -v : | head -1)
[ -n "$subnet" ] || fail "the Docker network $NETWORK has no IPv4 subnet."

workers=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' | awk '{print $1, $2}')
[ "$(printf '%s\n' "$workers" | grep -c .)" -ge 2 ] ||
  fail "this drill needs two worker nodes: one runs the shop, the other is the way out." \
    "Set AGENTS=2 in .env, then: labctl reset --rebuild"
app_node=$(printf '%s\n' "$workers" | sed -n '1s/ .*//p')
exit_ip=$(printf '%s\n' "$workers" | sed -n '2s/.* //p')

# Work left from an earlier run would answer the drill before it starts.
kubectl label nodes --all snowops.net/egress- >/dev/null
kubectl delete ciliumegressgatewaypolicies,ciliumbgpclusterconfigs,ciliumbgppeerconfigs,ciliumbgpadvertisements,ciliumloadbalancerippools \
  -l app.kubernetes.io/part-of=cluster-edge-routing --ignore-not-found >/dev/null

work=$(mktemp -d "${TMPDIR:-/tmp}/edge.XXXXXX")
trap 'rm -rf "$work"' EXIT

docker rm -f "$ROUTER" "$PARTNER" >/dev/null 2>&1 || true
cat >"$work/daemons" <<'CONF'
bgpd=yes
zebra=yes
vtysh_enable=yes
zebra_options="  -A 127.0.0.1 -s 90000000"
bgpd_options="   -A 127.0.0.1"
CONF
# The router waits for the nodes to dial it, so it needs no list of them.
cat >"$work/frr.conf" <<CONF
hostname edge-router
log stdout
router bgp $ROUTER_ASN
 no bgp ebgp-requires-policy
 no bgp default ipv4-unicast
 bgp bestpath as-path multipath-relax
 neighbor CLUSTER peer-group
 neighbor CLUSTER remote-as $CLUSTER_ASN
 neighbor CLUSTER timers 3 9
 bgp listen range $subnet peer-group CLUSTER
 address-family ipv4 unicast
  neighbor CLUSTER activate
  maximum-paths 8
 exit-address-family
CONF
cat >"$work/default.conf" <<CONF
server {
  listen 8080;
  default_type text/plain;
  allow $exit_ip;
  deny all;
  error_page 403 @refused;
  location / { try_files /none @welcome; }
  location @welcome { return 200 "welcome \$remote_addr\n"; }
  location @refused { return 403 "\$remote_addr is not on the allow list\n"; }
}
CONF

docker create --name "$ROUTER" --label "snowops.net/lab=$CLUSTER" --network "$NETWORK" --restart unless-stopped --privileged \
  quay.io/frrouting/frr:10.4.1 >/dev/null
docker cp -q "$work/daemons" "$ROUTER:/etc/frr/daemons"
docker cp -q "$work/frr.conf" "$ROUTER:/etc/frr/frr.conf"
: >"$work/vtysh.conf" # its shell warns without one
docker cp -q "$work/vtysh.conf" "$ROUTER:/etc/frr/vtysh.conf"
docker create --name "$PARTNER" --label "snowops.net/lab=$CLUSTER" --network "$NETWORK" --restart unless-stopped \
  nginx:1.27.3-alpine >/dev/null
docker cp -q "$work/default.conf" "$PARTNER:/etc/nginx/conf.d/default.conf"
docker start "$ROUTER" "$PARTNER" >/dev/null

router_ip=$(container_ip "$ROUTER")
partner_ip=$(container_ip "$PARTNER")
if [ -z "$router_ip" ] || [ -z "$partner_ip" ]; then
  fail "the router or the partner did not start." "Look: docker logs $ROUTER; docker logs $PARTNER"
fi

# The shop stays off the node the partner allows, or it would be let in already.
# checkout reads network-brief, so none of its pods starts before this.
for deploy in checkout catalog; do
  kubectl -n "$NS" patch deployment "$deploy" --type merge \
    -p "{\"spec\":{\"template\":{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$app_node\"}}}}}" >/dev/null
done

kubectl -n "$NS" create configmap network-brief \
  --from-literal=partner-url="http://$partner_ip:8080/" \
  --from-literal=partner-ip="$partner_ip" \
  --from-literal=partner-allows="$exit_ip" \
  --from-literal=router-ip="$router_ip" \
  --from-literal=router-asn="$ROUTER_ASN" \
  --from-literal=cluster-asn="$CLUSTER_ASN" \
  --from-literal=service-range=192.0.2.16/28 \
  --from-literal=router-container="$ROUTER" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for deploy in checkout catalog; do
  kubectl -n "$NS" rollout status "deployment/$deploy" --timeout=180s
done
echo "Router $router_ip (AS $ROUTER_ASN) and partner $partner_ip are up outside the cluster."
echo "What the network team tells you: labctl scenario info cluster-edge-routing, command 1"
