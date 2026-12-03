# ADR 0018: Gateway API as its own category beside ingress

**Status:** Accepted
**Date:** 2026-12-03

## Context

The lab routes HTTP traffic with an Ingress through `traefik` or `nginx`. The
ingress-nginx project is retired upstream: it has had no releases or security
fixes since March 2026. Gateway API is the successor API, with `Gateway`,
`GatewayClass` and `HTTPRoute` resources in place of `Ingress` and its
annotations. The lab needs a Gateway API implementation so labs can teach and
practise the move.

Every Gateway API implementation shares the same CRDs, and a Gateway on a
LoadBalancer Service would compete with the ingress controller for host ports
80/443. kind has no load balancer at all.

## Decision

- Gateway API is a new platform category, `gateway`, beside `ingress`. It is
  additive: installing it changes nothing about the ingress provider.
- Envoy Gateway is the first implementation (`platform/gateway/envoy-gateway/`).
  Its chart bundles the Gateway API CRDs, it passes the Gateway API conformance
  tests and it has regular releases. The chart is pinned in `config/versions.env`.
- The data plane is a ClusterIP Service per Gateway, set through an EnvoyProxy
  (`lab-proxy`) that the `eg` GatewayClass references. You reach a Gateway from
  inside the cluster or with `kubectl port-forward`.
- It installs on demand with `labctl platform up gateway`. A scenario that needs
  it lists `gateway` under `prerequisites.platform`.
- The ingress providers stay until scenarios have moved to Gateway API.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| A third value of `INGRESS_PROVIDER` | Gateway API is a different API with its own resources. An ingress provider contract (IngressClass, host ports) does not describe it, and the two must run side by side. |
| Replace traefik and nginx now | Existing scenarios use Ingress. Removing the providers breaks them before any replacement exists. |
| A LoadBalancer Service per Gateway | Takes host ports 80/443 from the ingress controller and does not work on kind. |
| Install the Gateway API CRDs separately from the controller | One more component to pin and order. The chart's bundled CRDs already match the controller. |

## Consequences

- Labs can use `Gateway` and `HTTPRoute` next to existing Ingress-based labs on
  the same cluster.
- Uninstall deletes the Gateway API CRDs only when no other GatewayClass is
  left, since another implementation depends on them (see
  [R05](../runbooks/R05-platform-components.md)).
- An upgrade applies the pinned chart's CRDs first, because `helm upgrade` never
  updates them.
- A Gateway is not reachable from the host without a port-forward. We accept
  that to keep ports 80/443 with the ingress controller.
- Two routing stacks run on a lab that installs both, costing the controller and
  one Envoy proxy per Gateway.
