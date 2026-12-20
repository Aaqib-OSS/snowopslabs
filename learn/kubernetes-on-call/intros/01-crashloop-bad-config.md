# CrashLoop: a bad config value takes the app down

A pod that starts and dies in a second. Read the previous container's logs and fix the Deployment, not the pod.

```bash
labctl incident inject crashloop-bad-config --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`crashloop-bad-config` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
