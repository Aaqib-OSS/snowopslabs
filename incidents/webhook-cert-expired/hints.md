# Hints: webhook-cert-expired

## Hint 1
The old pod is fine, so the question is why no new one appears.
`kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}`
waits forever. A Deployment does not create pods itself, its ReplicaSets do:
`kubectl -n {{.WorkloadNamespace}} get rs` shows the newest one wanting a pod
and having none. What do that ReplicaSet's events say?

## Hint 2
`kubectl -n {{.WorkloadNamespace}} describe rs <newest>` shows `FailedCreate`:
the API server refused the pod before it existed, because an admission webhook
could not be called. `kubectl get validatingwebhookconfiguration` lists the
webhooks, and `-o yaml` shows which Service each one calls, which namespaces
it covers and its `failurePolicy`. Read the error to the end: what is wrong
with the connection to that Service?

## Hint 3
The webhook's serving certificate has expired, and with `failurePolicy: Fail`
the API server refuses every pod it cannot check. Read its dates:
`kubectl -n pod-policy get secret pod-policy-webhook-tls -o
jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates`.
Deleting the webhook or setting it to `Ignore` lets pods in, and also every
pod the rule is there to stop. Issue a new certificate for
`pod-policy-webhook.pod-policy.svc`, put it in that Secret, restart the
webhook's Deployment, and put the CA that signed it in the configuration's
`caBundle`.
