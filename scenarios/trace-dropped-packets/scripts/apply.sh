#!/bin/sh
# The node agent's loop: of the connections that arrive from other machines for
# the port, let the listed pod ranges in and drop the rest. Writes the chain
# again when the rules on the node differ.
chroot_iptables() { chroot /host /usr/sbin/iptables -w "$@"; }

wanted() {
  echo "-N NODE-GUARD"
  echo "-A NODE-GUARD -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN"
  for range in $(cat /etc/node-guard/pod-ranges); do
    echo "-A NODE-GUARD -s $range -j RETURN"
  done
  echo "-A NODE-GUARD -j DROP"
}

trap 'exit 0' TERM INT
while true; do
  port=$(cat /etc/node-guard/port)
  if [ "$(chroot_iptables -S NODE-GUARD 2>/dev/null)" != "$(wanted)" ]; then
    chroot_iptables -N NODE-GUARD 2>/dev/null || chroot_iptables -F NODE-GUARD
    wanted | sed 1d | while read -r rule; do
      # shellcheck disable=SC2086  # a rule is several arguments
      chroot_iptables $rule
    done
    echo "$(date +%T) wrote chain NODE-GUARD for port $port"
  fi
  chroot_iptables -C FORWARD -i eth0 -p tcp --dport "$port" -j NODE-GUARD 2>/dev/null ||
    chroot_iptables -I FORWARD 1 -i eth0 -p tcp --dport "$port" -j NODE-GUARD
  sleep 10 &
  wait $!
done
