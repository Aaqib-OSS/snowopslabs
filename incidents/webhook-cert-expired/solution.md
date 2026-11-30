# Solution: webhook-cert-expired

## What happened

The platform team runs a small admission service, `pod-policy-webhook` in the
`pod-policy` namespace, and a ValidatingWebhookConfiguration, `pod-policy`,
that sends every pod created in `{{.WorkloadNamespace}}` to it. The service
refuses a pod that does not carry the workload's own selector label, so every
pod has an owner a report can find. Its serving certificate was issued for 90
days, nothing renews it, and it ran out yesterday.

The webhook is set to `failurePolicy: Fail`. The API server cannot verify the
service's certificate, so it cannot ask the service, so it refuses the pod.
Every pod, compliant or not.

Running pods are never asked again, so nothing looked wrong until the next
release. The rollout created a new ReplicaSet, the ReplicaSet asked for a pod,
and the API server refused it. The old pod keeps serving, and the rollout
waits forever. A scale-up, a node drain or a crashed pod would have hit the
same wall, and the last two take capacity away.

## How this differs from the other incidents

`bad-deploy-rollout` also leaves a rollout stuck with the old version serving,
but there the new pod exists, sits in `ImagePullBackOff` and can be described.
Here there is no new pod at all: the error is on the ReplicaSet, not on a pod,
and there are no logs to read because nothing started. `pending-unschedulable`
creates its pods too; they wait for a node.

## Diagnosis path

```bash
kubectl -n {{.WorkloadNamespace}} rollout status deploy/{{.WorkloadName}}   # waits
kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o yaml      # condition ReplicaFailure, FailedCreate
kubectl -n {{.WorkloadNamespace}} get rs                                    # newest: DESIRED 1, CURRENT 0
kubectl -n {{.WorkloadNamespace}} describe rs <newest>
#   Warning  FailedCreate  replicaset-controller  Error creating: Internal error occurred:
#   failed calling webhook "require-labels.pod-policy.svc": failed to call webhook:
#   Post "https://pod-policy-webhook.pod-policy.svc:443/validate?timeout=5s":
#   tls: failed to verify certificate: x509: certificate has expired or is not yet valid:
#   current time 2026-11-30T04:03:21Z is after 2026-11-29T04:03:18Z

kubectl get validatingwebhookconfiguration pod-policy -o yaml    # Service, namespaceSelector, failurePolicy: Fail
kubectl -n pod-policy logs deploy/pod-policy-webhook             # TLS handshakes failing
kubectl -n pod-policy get secret pod-policy-webhook-tls \
  -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -dates
#   notAfter is yesterday
```

The Deployment's `ReplicaFailure` condition is what pages:
`LabFaultReplicaFailure`.

## Fix

Give the service a valid certificate, and tell the API server to trust it. A
self-signed certificate for the Service's name is enough here:

```bash
host=pod-policy-webhook.pod-policy.svc
openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=$host" \
  -addext "subjectAltName=DNS:$host" -keyout tls.key -out tls.crt

kubectl -n pod-policy create secret tls pod-policy-webhook-tls \
  --cert=tls.crt --key=tls.key --dry-run=client -o yaml | kubectl apply -f -
kubectl -n pod-policy rollout restart deploy/pod-policy-webhook    # it reads the certificate at start
kubectl -n pod-policy rollout status deploy/pod-policy-webhook

kubectl patch validatingwebhookconfiguration pod-policy --type=json -p \
  "[{\"op\":\"replace\",\"path\":\"/webhooks/0/clientConfig/caBundle\",\"value\":\"$(base64 < tls.crt | tr -d '\n')\"}]"
```

The certificate needs the Service's DNS name in its subject alternative names;
the API server ignores the common name. The `caBundle` has to hold the
certificate that signed the serving certificate, here the certificate itself.

The stalled ReplicaSet retries on its own, with a backoff that grew while it
was refused, so the release can take a few minutes to finish after the fix.
`kubectl -n {{.WorkloadNamespace}} rollout restart deploy/{{.WorkloadName}}`
starts it again at once.

## The tempting wrong fix

Deleting the ValidatingWebhookConfiguration, or setting it to
`failurePolicy: Ignore`, gets the release out in seconds. It also removes the
rule: with the webhook gone, or with `Ignore` and a certificate nobody can
verify, a pod without the label is admitted, and nothing says so. The
detection check refuses both. It asks the API server to create a pod like the
workload's own (admitted), then one without the label (it must still be
refused, by this webhook), both as dry runs. `Ignore` is a reasonable stopgap
during an outage, as long as someone renews the certificate and sets it back.

## Do this on your own cluster

```bash
# Which webhooks can refuse pods, and do they fail closed?
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration \
  -o custom-columns='NAME:.metadata.name,HOOK:.webhooks[*].name,POLICY:.webhooks[*].failurePolicy'

# When does each one's serving certificate run out? (For a Service-backed webhook.)
kubectl -n <namespace> get secret <tls-secret> -o jsonpath='{.data.tls\.crt}' |
  base64 -d | openssl x509 -noout -enddate
```

Let cert-manager issue the serving certificate and its CA injector keep the
`caBundle` in step, or use a webhook framework that rotates its own. Either
way, alert on the expiry date, not on the outage.

## Real-world parallel

Admission webhooks with hand-made or chart-generated certificates are a
classic source of "nothing can deploy" outages: the certificate is created
once at install time, often with a one-year validity, and the outage arrives
a year later with no change anyone remembers making. `failurePolicy: Fail`
on a webhook that covers every namespace turns it into a cluster-wide
outage, which is why this lab's webhook covers one namespace only.
