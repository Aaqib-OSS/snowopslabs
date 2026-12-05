# Hints: rbac-forbidden-serviceaccount

## Hint 1
Start with the thing that is failing, not the app it reports on.
`kubectl -n ops get pods` shows the reporter restarting, and
`kubectl -n ops logs deploy/pod-reporter` shows why it stops. Read the whole
line: who made the request, what did it ask for, and where?

## Hint 2
The log names the account the API server saw and the resource and namespace it
refused. Ask the API server the same question yourself:
`kubectl auth can-i list pods -n {{.WorkloadNamespace}}
--as=system:serviceaccount:ops:pod-reporter`. If the answer is no, find what
grants access in that namespace: `kubectl -n {{.WorkloadNamespace}} get
role,rolebinding`, then `-o yaml` on each. Who does the binding name, and is
that who the reporter runs as? `kubectl -n ops get deploy pod-reporter -o
jsonpath='{.spec.template.spec.serviceAccountName}'` tells you.

## Hint 3
The Role is right and the RoleBinding names a different ServiceAccount than the
one the reporter runs as. Correct the binding's subject: it should be
`pod-reporter` in the `ops` namespace. Do not bind `cluster-admin` or grant
`*`: that stops the errors and fails the check, which asks for least
privilege. A pod in CrashLoopBackOff retries on a growing delay, so
`kubectl -n ops rollout restart deploy/pod-reporter` tries again at once.
