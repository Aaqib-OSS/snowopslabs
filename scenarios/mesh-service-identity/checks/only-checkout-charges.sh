#!/bin/sh
# checkout can charge and do nothing else; nobody else can charge.
set -eu
. "$(dirname "$0")/_callers.sh"

want id-shop checkout POST /charge 200 "Allow it by its identity: snippet 3"
want id-shop checkout GET /admin 403 "checkout has the whole API. Limit the rule with to.operation: method POST, path /charge."
want id-shop reports POST /charge 403 "reports can charge. Name checkout's ServiceAccount in principals; a rule for the namespace lets every pod in it through."
want id-shop cron POST /charge 403 "cron can charge. It has the namespace's default ServiceAccount, which no rule should name."
echo "OK: checkout can POST /charge, and only checkout"
