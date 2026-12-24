#!/bin/sh
# reports reads /report and nothing else, cron reads nothing.
set -eu
. "$(dirname "$0")/_callers.sh"

want id-shop reports GET /report 200 "Add a rule for reports: its own principal, method GET, path /report."
want id-shop reports GET /admin 403 "reports has more than /report. Limit its rule with to.operation."
want id-shop checkout GET /report 403 "checkout can read reports. Give reports a rule of its own instead of adding its path to checkout's."
want id-shop cron GET /report 403 "cron can read reports. Name the ServiceAccount of reports in principals."
echo "OK: reports can GET /report, and only reports"
