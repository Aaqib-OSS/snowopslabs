# Hints: namespace-stuck-terminating

## Hint 1
`kubectl get all` lists a handful of common kinds, so an empty answer does not
mean an empty namespace. A namespace that is being deleted records what it is
waiting for in its own status: read the Conditions in
`kubectl describe namespace preview-142`. Which of them are True?

## Hint 2
One object is left, of a kind the previews added to this cluster, and it carries
a finalizer. Look at it with
`kubectl get mockservices -n preview-142 -o yaml`. A finalizer means "do not
remove this until some work is done". `kubectl explain mockservice` says what the
work is and who does it. Is that controller still running anywhere in the
cluster?

## Hint 3
The preview operator that would clear `previews.example.com/remove-mock` is no
longer installed, so the finalizer waits for ever. Do its job by hand, in its
order: `status.instance` on the MockService names the mock it still has running
in `preview-mocks`. Remove that mock (not the one of preview-150), then take the
finalizer off the MockService. The namespace finishes by itself.
