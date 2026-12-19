# DNS egress blocked: a security policy that forgot port 53

Names stop resolving after a security change. Find the security policy that forgot port 53.

```bash
labctl incident inject dns-egress-blocked --deploy-prereqs
labctl incident status       # whether it is fixed
labctl incident hint         # the next hint, when you are stuck
```

Fix it yourself, with `kubectl`. **Completion check:** the last run of
`dns-egress-blocked` was fixed by you. `labctl incident resolve` undoes the incident for
you, so it does not count: start it again and fix it.
