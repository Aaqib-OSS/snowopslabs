#!/bin/sh
# Runs inside the provider container. $1 is the block it owns, as 172.18.254.
# The provider's names use the odd addresses of the block, the tracker's the
# even ones, so an address never changes hands.
set -eu

block=$1
i=1
while [ "$i" -le 40 ]; do
  ip addr add "$block$i/32" dev eth0
  i=$((i + 1))
done

# move writes the next address of every name; the check runs it too.
cat >/work/move <<MOVE
#!/bin/sh
set -eu
n=\$(( (\$(cat /work/turn 2>/dev/null || echo 0) + 1) % 10 ))
echo "\$n" >/work/turn
{
  echo "$block\$((n * 4 + 1)) api.payhub.example"
  echo "$block\$((n * 4 + 3)) eu.receipts.payhub.example us.receipts.payhub.example"
  echo "$block\$((n * 4 + 2)) collect.tracker.example"
} >/work/hosts.new
mv /work/hosts.new /work/hosts
MOVE
chmod +x /work/move
/work/move

cat >/work/Corefile <<'CONF'
.:53 {
  hosts /work/hosts {
    ttl 2
    reload 500ms
  }
}
CONF
/coredns -quiet -conf /work/Corefile &
/agnhost netexec --http-port=8080 --udp-port=-1 &
while true; do
  sleep 20
  /work/move
done
