# Pending: replicas no node can hold

Replicas stay Pending. Read the scheduler's reason and what no node can give.

```bash
labctl incident inject pending-unschedulable --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`pending-unschedulable` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
