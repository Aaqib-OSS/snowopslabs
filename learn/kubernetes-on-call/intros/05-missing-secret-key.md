# Missing Secret key: pods that never start

New pods never start. Trace the app's config back to the Secret it expects.

```bash
labctl incident inject missing-secret-key --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`missing-secret-key` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
