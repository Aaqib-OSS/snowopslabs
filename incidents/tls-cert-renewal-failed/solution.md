# Solution: tls-cert-renewal-failed

## What happened

`{{.WorkloadName}}` is served over HTTPS on its ingress host. The ingress
terminates TLS with the certificate in the Secret `{{.WorkloadName}}-tls-secret`,
which cert-manager keeps current from the Certificate `{{.WorkloadName}}-tls`.

The Certificate was moved to a new issuer, `internal-ca-issuer`, a CA issuer
whose key pair Secret (`internal-ca-secret`) was never created. That issuer is
never Ready, so every renewal request sat unsigned. The last certificate ran
out yesterday and the Secret still holds it. The ingress serves it, so clients
get `certificate has expired`, while the pods stay Ready and the app is fine.

## How this differs from the other incidents

`webhook-cert-expired` is an expired certificate too, but it is the one the API
server checks on an admission webhook, and the symptom is a stuck rollout. Here
the certificate is the one users see, and the pods and the rollout are healthy.

## Diagnosis path

```bash
curl -vk https://{{.WorkloadName}}.<domain> 2>&1 | grep -i -e 'expire date' -e issuer   # expired yesterday
kubectl -n {{.WorkloadNamespace}} get ingress {{.WorkloadName}} -o yaml                 # spec.tls: the Secret
kubectl -n {{.WorkloadNamespace}} get secret {{.WorkloadName}}-tls-secret \
  -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer -dates
#   notAfter is yesterday

kubectl -n {{.WorkloadNamespace}} get certificate                # READY False
kubectl -n {{.WorkloadNamespace}} describe certificate {{.WorkloadName}}-tls
#   Issuing: the Secret was previously issued by ClusterIssuer lab-ca-issuer
kubectl -n {{.WorkloadNamespace}} get certificaterequest         # approved, READY False: the issuer is not Ready
kubectl -n {{.WorkloadNamespace}} describe certificaterequest <name>
kubectl get clusterissuer                                         # internal-ca-issuer: READY False
kubectl describe clusterissuer internal-ca-issuer
#   Message: Error getting keypair for CA issuer: secrets "internal-ca-secret" not found
```

## Fix

Point the Certificate back at the issuer that works, and wait for cert-manager
to issue:

```bash
kubectl -n {{.WorkloadNamespace}} patch certificate {{.WorkloadName}}-tls --type=merge -p \
  '{"spec":{"issuerRef":{"name":"lab-ca-issuer","kind":"ClusterIssuer","group":"cert-manager.io"}}}'
kubectl -n {{.WorkloadNamespace}} wait --for=condition=Ready certificate/{{.WorkloadName}}-tls --timeout=180s
```

cert-manager replaces the request that was waiting on the broken issuer as soon
as the Certificate names another one. If the Certificate stays not Ready, delete
the stale request so a fresh one is made:
`kubectl -n {{.WorkloadNamespace}} delete certificaterequest <name>`.

Giving `internal-ca-issuer` the CA key pair in `internal-ca-secret` (in the
`cert-manager` namespace) works too, as long as it is the lab CA, so the
certificate is one the lab already trusts. Deleting the Secret
`{{.WorkloadName}}-tls-secret` also makes cert-manager issue again, once the
issuer can sign.

## The tempting wrong fixes

Pasting a self-signed certificate with a long expiry into the Secret ends the
browser error and nothing more: no issuer renews it, and it is not signed by the
CA the lab trusts. Removing `tls` from the ingress serves the host over plain
HTTP, which is no certificate error because there is no certificate. Giving
`internal-ca-issuer` a brand-new CA of its own makes the Certificate Ready, but
it serves a certificate no client of the lab trusts. The
detection check refuses all three. It reads the certificate the ingress serves
from its Secret, which must be unexpired and signed by the lab CA, and it
needs a Certificate that manages that Secret to be Ready through an issuer that
is Ready.

## Do this on your own cluster

```bash
# Which certificates are not Ready, and when does each one expire?
kubectl get certificate -A
kubectl get certificate -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,READY:.status.conditions[0].status,EXPIRES:.status.notAfter,RENEW:.status.renewalTime'

# Which issuers cannot sign?
kubectl get clusterissuer,issuer -A
```

cert-manager exports `certmanager_certificate_expiration_timestamp_seconds` and
`certmanager_certificate_ready_status`, and the lab's Prometheus scrapes both. The
page here fires on the Ready status. In production, alert on the expiry date well
before it arrives, not on the outage.

## Real-world parallel

A certificate renews quietly for months, so nobody watches it. Then an issuer is
replaced, a CA secret is rotated away, or an ACME account is deleted, and the
renewals start failing with no visible effect until the old certificate runs out.
Renewal begins weeks before expiry (here `renewBefore` is 15 days), so there is
time to notice, if something reports a Certificate that is not Ready.
