# Solution: envoy-upstream-reset

## What happened

The `{{.WorkloadName}}-canary` Service's port was given `appProtocol: grpc`, as if
it had been copied from a gRPC service's template. Istio reads the protocol of
a Service port from `appProtocol` (or a `grpc-` name prefix) and configures the
sidecars to speak it. They now open HTTP/2 streams to an app that only speaks
HTTP/1.1, the app resets them, and the caller gets
`502 upstream connect error or disconnect/reset before headers. reset reason: protocol error`.

Nothing restarts and no pod goes NotReady, because the pods are healthy: the
readiness probe talks to the app directly, not through the sidecar. The app
logs no error of its own: the only trace is `PRI * HTTP/2.0` answered with
400, which is the HTTP/2 connection preface reaching an HTTP/1.1 server.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} get pods                                        # Running, Ready, no restarts
kubectl -n {{.WorkloadNamespace}} logs deploy/{{.WorkloadName}}-v1 -c {{.WorkloadName}} --tail=20              # no app errors, only 'PRI * HTTP/2.0' 400 lines
# Prometheus: sum by (response_code, response_flags) (rate(istio_requests_total{destination_service_name="{{.WorkloadName}}-canary",reporter="destination"}[2m]))   # 502, flag UPE
kubectl -n {{.WorkloadNamespace}} exec deploy/{{.WorkloadName}}-canary-client -c k6 -- wget -S -O - http://{{.WorkloadName}}-canary/    # 502, server: istio-envoy
kubectl -n {{.WorkloadNamespace}} get svc {{.WorkloadName}}-canary -o yaml                       # appProtocol: grpc on an HTTP port  <- the tell
```

## Fix

```bash
kubectl -n {{.WorkloadNamespace}} patch svc {{.WorkloadName}}-canary --type=json \
  -p '[{"op":"remove","path":"/spec/ports/0/appProtocol"}]'
```

Setting `appProtocol: http`, or naming the port `http-...`, works as well.
The proxies pick the change up from the control plane in a few seconds, with
no restart.

## Fix it on the Service, not the mesh

Removing the `istio-injection` label and restarting the pods also makes the
requests succeed, because plain Kubernetes networking does not care about the
declared protocol. It also removes mTLS, routing and telemetry for the
workload. The detection check requires the sidecar to stay.

## Real-world parallel

A Service copied from a gRPC service's manifest, or a Helm chart that sets
`appProtocol` for every port, is the usual source. The mesh trusts the
declaration over the traffic, so the mismatch only shows up as resets at
runtime. When a mesh caller gets a 502 with a protocol-error flag and a direct call to
the pod works, compare what the Service declares with what the app speaks.
