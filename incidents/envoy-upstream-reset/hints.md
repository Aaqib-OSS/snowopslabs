# Hints: envoy-upstream-reset

## Hint 1
The 502 and its body come from a proxy, not from the app: every pod is Ready,
and the app logs no error of its own, only odd `PRI * HTTP/2.0` requests it
answers with 400. Look at what the mesh recorded. In Prometheus,
`istio_requests_total` for `destination_service_name="{{.WorkloadName}}-canary"` with
`response_code="502"` carries a `response_flags` label (the mesh dashboard in
Grafana shows the same traffic). To see a failing response yourself, send one from the load client, whose
sidecar carries it:
`kubectl -n {{.WorkloadNamespace}} exec deploy/{{.WorkloadName}}-canary-client -c k6 -- wget -S -O - http://{{.WorkloadName}}-canary`.

## Hint 2
The flag says the connection between the sidecar and the app was reset before
any response headers came back. Call the app without the mesh and it answers,
so the sidecar and the app disagree on how to talk to each other. A sidecar
picks the protocol it speaks to a pod from the Service port, not from the app.

## Hint 3
`kubectl get svc {{.WorkloadName}}-canary -n {{.WorkloadNamespace}} -o yaml`: look at what the port
declares. The app speaks plain HTTP, and the Service says it speaks something
else. Fix the declaration on the **Service**. Taking the pods out of the mesh
makes the errors stop and gives up everything the mesh was there for, and the
detection check refuses it.
