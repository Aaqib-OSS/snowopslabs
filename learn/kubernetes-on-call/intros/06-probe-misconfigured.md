# Readiness probe checks a path the app does not serve

Pods run but never get traffic. Read what a readiness probe checks and why it fails.

```bash
labctl incident inject probe-misconfigured --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`probe-misconfigured` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
