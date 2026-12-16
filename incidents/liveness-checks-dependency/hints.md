# Hints: liveness-checks-dependency

## Hint 1
Start with how the pods die, not with the database. `kubectl -n {{.WorkloadNamespace}} get pods`
shows the restart count, and `kubectl -n {{.WorkloadNamespace}} describe pod <pod>` shows the
container's last state and the events. Is the exit code a crash, an OOM kill or
something else? What does the last event say, and which component wrote it?

## Hint 2
The kubelet is killing a container that is running, because a probe on it fails.
Read the probes in `kubectl -n {{.WorkloadNamespace}} get deploy {{.WorkloadName}} -o yaml`: which
path does the liveness probe ask, how often, and after how many failures does
it restart the container? Then ask that path yourself, the way the kubelet
does, with `kubectl get --raw /api/v1/namespaces/{{.WorkloadNamespace}}/pods/<pod>:{{.WorkloadPort}}/proxy/health`,
and compare it with `/version` and `/ready`. What does the failing answer say,
and what does the app need to give that answer?

## Hint 3
Under the window the database cannot be reached, so any check that needs it
fails, and a liveness probe that fails restarts the container, however well
the app would otherwise run. The window itself is planned: leave it alone. The
app has the database check switched on in its environment (look at the
variables with `HEALTH` in the name), and the liveness probe uses the path that
carries it. Make liveness ask something that does not depend on the database.
