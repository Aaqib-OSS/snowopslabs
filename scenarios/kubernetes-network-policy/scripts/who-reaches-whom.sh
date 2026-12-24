#!/bin/sh
# Prints a table of who gets an answer from whom, by sending each call. A dot is
# a call that got none, a dash a pod's call to itself, which no policy is about.
set -eu
. "$(dirname "$0")/_rules.sh"

bank=$(told bank-servers)
targets="web.$SHOP:8080 web.$SHOP:9100 api.$SHOP:8080 api.$SHOP:9100 db.$SHOP:5432 db.$SHOP:9100 ${bank%% *}:8443 $(told retired-ip):8443"
printf '%-24s%s\n' "" "web   web   api   api   db    db    bank  retired"
printf '%-24s%s\n' "caller" "8080  9100  8080  9100  5432  9100  8443  8443"
for caller in "$SHOP/web" "$SHOP/api" "$SHOP/db" "$OPS/scraper" "$OPS/toolbox" "$PARTNER/scraper"; do
  # All of a pod's calls at once, each into a file of its own.
  # shellcheck disable=SC2016,SC2086 # expanded in the pod; targets is a list
  row=$(kubectl -n "${caller%/*}" exec "deploy/${caller#*/}" -c app -- sh -c '
    self=$1; shift; d=$(mktemp -d); n=0
    for t in "$@"; do
      n=$((n + 1))
      case "$t" in "$self:"*) echo - >"$d/$n"; continue ;; esac
      (curl -s -m 3 -o /dev/null "http://$t/hostname" && echo yes >"$d/$n" || echo . >"$d/$n") &
    done
    wait
    i=0; while [ $i -lt $n ]; do i=$((i + 1)); printf "%-6s" "$(cat "$d/$i")"; done
    rm -r "$d"' _ "${caller#*/}.${caller%/*}" $targets 2>/dev/null </dev/null) || row="no pod to call from"
  printf '%-24s%s\n' "${caller%/*} ${caller#*/}" "$row"
done
