# On-call shift

You take the pager after a night of changes. More than one broke go-api and
nobody says which. Fix every one, against the clock. The challenge does not
name the incidents: you find them from what the app and the cluster show.

```bash
labctl challenge start on-call-shift
labctl challenge status      # elapsed time and hints used
labctl challenge submit      # grade the shift when go-api is serving again
```

**Completion check:** your last run of `on-call-shift` passed every check.
