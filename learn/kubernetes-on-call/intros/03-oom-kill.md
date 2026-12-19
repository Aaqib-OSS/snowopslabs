# OOMKilled: memory limit too low

The kernel kills the app for using too much memory. Tell a memory limit apart from a crash.

```bash
labctl incident inject oom-kill --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`oom-kill` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
