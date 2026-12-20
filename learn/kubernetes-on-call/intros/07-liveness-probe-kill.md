# Liveness probe kills a healthy app

A healthy app is restarted over and over. Find the liveness probe that kills it.

```bash
labctl incident inject liveness-probe-kill --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`liveness-probe-kill` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
