# Hints: exec-format-error

## Hint 1
The release never finished, but users see no errors, so something old is still
answering. Compare what the Deployment wants with what exists:
`kubectl rollout status deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}}` and
`kubectl get pods -n {{.WorkloadNamespace}}`. Read the STATUS and RESTARTS of the
newest pod, then `kubectl describe pod` on it and look at Last State and the
Events. Is the container's own code running at all?

## Hint 2
The error says the kernel refused to run the program, which is not the same as
the program failing. "exec format error" means the file is not an executable
this machine's CPU understands: a binary built for a different processor
architecture. Read the message with
`kubectl logs -n {{.WorkloadNamespace}} <crashing-pod> --previous` and in the pod's Last State.
Which release is the new pod running, and which was the old one?

## Hint 3
Compare the machine with the image. The nodes report their architecture:
`kubectl get nodes -L kubernetes.io/arch`. The image the new pod runs holds a
binary built for a different one. Fix the Deployment, not the pod: a deleted pod
comes back from the same template and fails the same way. Put the previous
release back with `kubectl rollout undo`, or `kubectl set image` with the tag
the old pod runs
(`kubectl rollout history deploy/{{.WorkloadName}} -n {{.WorkloadNamespace}} --revision=<n>`
shows the image of each revision).
