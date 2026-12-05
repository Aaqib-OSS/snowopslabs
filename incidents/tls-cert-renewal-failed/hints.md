# Hints: tls-cert-renewal-failed

## Hint 1
The app is healthy, so look at what the client is shown. `curl -vk
https://<host>` prints the certificate and its dates (without `-k`, curl stops
earlier, because your machine does not trust the lab CA); the host is in
`kubectl -n {{.WorkloadNamespace}} get ingress {{.WorkloadName}}`. The ingress
serves whatever certificate is in the Secret its `spec.tls` names. What are
that certificate's dates?

## Hint 2
The served certificate ran out, so whatever renews it did not. cert-manager
keeps a certificate current from a Certificate resource:
`kubectl -n {{.WorkloadNamespace}} get certificate` shows whether it is Ready,
and `describe` says why not. Follow the chain it names: Certificate, then
CertificateRequest, then the issuer the request went to.

## Hint 3
The Certificate asks an issuer that cannot sign:
`kubectl get clusterissuer` shows one that is not Ready, and `describe` names
the Secret it cannot find. Compare it with the issuer that does work, the one
the lab's other certificates use. Repointing the Certificate at the working
issuer, or giving the broken one the lab CA's key pair as its Secret, lets
cert-manager sign again, and it retries the waiting request on its own. If the
Certificate stays not Ready, delete its CertificateRequest so a fresh one is
made. A certificate made by hand and pasted into the Secret is not renewed by
anything and expires again.
