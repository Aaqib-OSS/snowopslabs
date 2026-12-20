# Service selector mismatch: empty endpoints

Every pod is healthy and the app still does not answer. Follow a Service to its endpoints.

```bash
labctl incident inject service-selector-broken --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`service-selector-broken` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
