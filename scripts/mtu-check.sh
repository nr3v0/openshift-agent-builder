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
#   MACHINE_MTU (default 1500), GATEWAY, SSH_OPTS, NODE_DOMAIN

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
mtu="${MACHINE_MTU:-1500}"; size=$((mtu - 28))
read -r -a sshopts <<< "${SSH_OPTS:-}"
addrs=(); names=()
for id in $(host_ids); do
  h=$(hv "$id" HOSTNAME); a=$(hv "$id" IP); addrs+=("${a:-$h.${NODE_DOMAIN:-}}"); names+=("${h%%.*}")
done
rc=0
for i in "${!addrs[@]}"; do
  targets="${GATEWAY:-}"
  for j in "${!addrs[@]}"; do [ "$i" = "$j" ] || targets="$targets ${addrs[$j]}"; done
  out=$(timeout 90 ssh "${sshopts[@]}" "core@${addrs[$i]}" "for t in $targets; do ping -c 3 -i 0.3 -W 1 -q -M do -s $size \$t >/dev/null 2>&1 && echo \"ok \$t\" || echo \"FAIL \$t\"; done" 2>/dev/null) ||
    { echo "❗${names[$i]}: cannot ssh to ${addrs[$i]}"; rc=1; continue; }
  if echo "$out" | grep -q '^FAIL'; then
    rc=1; echo "❗${names[$i]}: $size-byte packets (MTU $mtu) do NOT pass to:$(echo "$out" | awk '$1=="FAIL"{printf " %s", $2}')"
  else
    echo "✓ ${names[$i]}: $size-byte packets (MTU $mtu) pass to$(echo "$out" | awk '{printf " %s", $2}')"
  fi
done
exit $rc
