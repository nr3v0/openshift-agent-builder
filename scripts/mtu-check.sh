#!/usr/bin/env bash
#
# mtu-check.sh
#
# From every node, ping the gateway and every other node with a full-size, don't-fragment packet
# (MACHINE_MTU - 28 bytes of payload). Works on the agent live ISO before the install starts and on
# installed nodes. A switch port, a NIC or a gateway interface at a smaller MTU shows up here; during
# an install it shows up as image pulls and API calls that hang (TLS handshake timeouts) while small
# pings pass.
#
# A bond sends a node's own traffic through one member, so a plain run proves one uplink per node.
# MEMBERS=yes repeats the pings through each member in turn: on an OVS balance-slb bond it moves
# the bond's flows to that member, on a kernel active-backup bond it makes that member the active
# one. Both are runtime-only and put back afterwards; the node's traffic moves between its uplinks
# for a few seconds per member. The run on the node is detached from the ssh session, so a member
# with a dead path cannot leave the node on it: the result is read back when the run is over.
#
#   MACHINE_MTU (default 1500), GATEWAY, SSH_PRIVATE_KEY_FILE, NODE_DOMAIN, MEMBERS, NODE_SSH_OPTS

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
mtu="${MACHINE_MTU:-1500}"; size=$((mtu - 28))

# Runs on the node: <size> <targets...>. Prints "ok|FAIL <member or -> <target>", then "finished".
remote=$(cat <<'REMOTE'
size=$1; shift; via=-
pings() { for t in "$@"; do ping -c 3 -i 0.3 -W 1 -q -M do -s "$size" "$t" >/dev/null 2>&1 && echo "ok $via $t" || echo "FAIL $via $t"; done; }
ovs_move() { # every flow of ovs-bond to member $1
  sudo ovs-appctl bond/set-active-member ovs-bond "$1" >/dev/null 2>&1
  for h in $(sudo ovs-appctl bond/show ovs-bond | awk -v m="$1:" '/^member /{c=$2} /hash [0-9]+:/{if (c != m) print $2}' | tr -d ':'); do
    sudo ovs-appctl bond/migrate ovs-bond "$h" "$1" >/dev/null 2>&1
  done
}
if sudo ovs-vsctl br-exists br-phy 2>/dev/null; then
  was=$(sudo ovs-appctl bond/show ovs-bond | awk '/^member /{c=$2} /active member$/{print c}' | tr -d ':')
  for m in $(sudo ovs-vsctl list-ifaces br-phy | grep -v ^patch); do ovs_move "$m"; sleep 1; via=$m; pings "$@"; done
  [ -z "$was" ] || sudo ovs-appctl bond/set-active-member ovs-bond "$was" >/dev/null 2>&1   # flows rebalance by themselves
elif b=$(grep -l active-backup /sys/class/net/*/bonding/mode 2>/dev/null | head -1) && [ -n "$b" ]; then
  b=${b%/mode}; was=$(cat "$b/active_slave")
  for m in $(cat "$b/slaves"); do echo "$m" | sudo tee "$b/active_slave" >/dev/null; sleep 1; via=$m; pings "$@"; done
  [ -z "$was" ] || echo "$was" | sudo tee "$b/active_slave" >/dev/null
else
  pings "$@"
fi
echo finished
REMOTE
)

addrs=(); names=(); gws=()
for id in $(host_ids); do
  addrs+=("$(host_addr "$id")"); names+=("$(host_short "$id")"); gws+=("$(host_gateway "$id")")
done
rc=0
for i in "${!addrs[@]}"; do
  targets="${gws[$i]}"   # the node's own gateway (BMnn_GATEWAY, else GATEWAY)
  for j in "${!addrs[@]}"; do [ "$i" = "$j" ] || targets="$targets ${addrs[$j]}"; done
  if [ "${MEMBERS:-}" = yes ]; then
    # detached (setsid) with its output in a file; read the file until the run says "finished"
    node_ssh "${addrs[$i]}" "cat > /var/tmp/mtu-check.sh; rm -f /var/tmp/mtu-check.out; setsid bash /var/tmp/mtu-check.sh $size $targets > /var/tmp/mtu-check.out 2>&1 < /dev/null &" <<< "$remote" 2>/dev/null ||
      { echo "❗${names[$i]}: cannot ssh to ${addrs[$i]}"; rc=1; continue; }
    out=""
    for _ in $(seq 1 12); do
      sleep 5; out=$(node_ssh "${addrs[$i]}" "cat /var/tmp/mtu-check.out" 2>/dev/null) || continue
      [ "$(echo "$out" | tail -1)" != finished ] || break
    done
    [ "$(echo "$out" | tail -1)" = finished ] || { echo "❗${names[$i]}: the per-member run did not report back (/var/tmp/mtu-check.out on the node)"; rc=1; continue; }
    out=$(echo "$out" | grep -E '^(ok|FAIL) ')
  else
    out=$(node_ssh "${addrs[$i]}" "for t in $targets; do ping -c 3 -i 0.3 -W 1 -q -M do -s $size \$t >/dev/null 2>&1 && echo \"ok - \$t\" || echo \"FAIL - \$t\"; done" 2>/dev/null) ||
      { echo "❗${names[$i]}: cannot ssh to ${addrs[$i]}"; rc=1; continue; }
  fi
  for via in $(echo "$out" | awk '{print $2}' | sort -u); do
    label="${names[$i]}"; [ "$via" = - ] || label="$label via $via"
    if echo "$out" | awk -v v="$via" '$2 == v' | grep -q '^FAIL'; then
      rc=1; echo "❗$label: $size-byte packets (MTU $mtu) do NOT pass to:$(echo "$out" | awk -v v="$via" '$2 == v && $1 == "FAIL" {printf " %s", $3}')"
    else
      echo "✓ $label: $size-byte packets (MTU $mtu) pass to$(echo "$out" | awk -v v="$via" '$2 == v {printf " %s", $3}')"
    fi
  done
done
exit $rc
