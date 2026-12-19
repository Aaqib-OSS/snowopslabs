# Bad deploy: image that doesn't exist

A deploy that never finishes because its image cannot be pulled. Read a rollout and roll it back.

```bash
labctl incident inject bad-deploy-rollout --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`bad-deploy-rollout` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
