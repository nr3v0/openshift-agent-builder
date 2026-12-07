#!/usr/bin/env bash
#
# slb-rollout.sh
#
# Makes sure every NET_LAYOUT=slb-vlan node has actually booted into the balance-slb state.
#
# The MachineConfig from gen-slb-machineconfig.sh only places /etc/nmstate/openshift/<host>.yml; the
# node applies that file at boot. Whether the Machine Config Operator reboots the node for it depends
# on the release: OpenShift 5.0 writes the file and reports the pool Updated without rebooting, so
# nothing changes until something else reboots the node. This script closes that gap and is a no-op
# for a node that already runs br-phy.
#
# Per node, one at a time: wait until the cluster is settled, drain, reboot, wait for Ready, check
# that br-phy exists and both bond members are physical NICs, uncordon. It stops at the first node
# that does not come back right and leaves that node cordoned, so the rest of the cluster stays as it is.
#
#   SSH_OPTS             from the Makefile (key, host key checking off)
#   NODE_DOMAIN          for hosts without BMnn_IP
#   SLB_REBOOT_TIMEOUT   seconds to wait for a rebooted node to be Ready (default 900)

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
timeout_s="${SLB_REBOOT_TIMEOUT:-900}"
read -r -a sshopts <<< "${SSH_OPTS:-}"
on_node() { local a="$1"; shift; timeout 60 ssh "${sshopts[@]}" "core@$a" "$@"; }
log() { echo "$(date +%T) $*"; }

settled() {
  for _ in $(seq 1 60); do
    if [ "$(oc --request-timeout=15s get nodes --no-headers 2>/dev/null | awk '$2 != "Ready"' | wc -l)" = 0 ] &&
       [ "$(oc --request-timeout=15s get co etcd kube-apiserver --no-headers 2>/dev/null | awk '$3=="True" && $4=="False" && $5=="False"' | wc -l)" = 2 ]; then return 0; fi
    sleep 15
  done
  return 1
}

verify='sudo ovs-vsctl br-exists br-phy || { echo "br-phy is missing"; exit 2; }
sudo ovs-appctl bond/show ovs-bond | grep -E "^(bond_mode|member|  may_enable)" | tr "\n" ";"; echo
for m in $(sudo ovs-vsctl list-ifaces br-phy | grep -v ^patch); do [ -e /sys/class/net/$m/device ] || { echo "$m is NOT a physical NIC (OVS made it up)"; exit 3; }; done
ip -4 -br addr show br-ex'

n=0
for id in $(host_ids); do
  [ "$(host_layout "$id")" = slb-vlan ] || continue
  host=$(hv "$id" HOSTNAME); short=${host%%.*}; addr=$(hv "$id" IP); addr=${addr:-$host.${NODE_DOMAIN:-}}
  node=$(oc get nodes -o name | sed 's|^node/||' | grep -E "^${short}(\\.|\$)" | head -1)
  [ -n "$node" ] || die "slb-rollout: no cluster node matches $short"
  if on_node "$addr" 'sudo ovs-vsctl br-exists br-phy' 2>/dev/null; then log "$node: already on balance-slb"; continue; fi
  on_node "$addr" "test -s /etc/nmstate/openshift/$short.yml" 2>/dev/null ||
    die "slb-rollout: $node has no /etc/nmstate/openshift/$short.yml yet (is the MachineConfigPool Updated?)"
  settled || die "slb-rollout: cluster not settled (all nodes Ready, etcd and kube-apiserver steady); not touching $node"
  log "$node: drain"
  oc adm drain "$node" --ignore-daemonsets --delete-emptydir-data --force --timeout=300s >/dev/null 2>&1 || log "$node: drain did not finish cleanly, continuing"
  boot0=$(on_node "$addr" 'cat /proc/sys/kernel/random/boot_id') || die "slb-rollout: cannot ssh to $node ($addr)"
  log "$node: reboot"; on_node "$addr" 'sudo systemctl reboot' >/dev/null 2>&1 || true
  end=$(( $(date +%s) + timeout_s )); ok=0
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep 10
    b=$(on_node "$addr" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null) || continue
    [ -n "$b" ] && [ "$b" != "$boot0" ] || continue
    [ "$(oc --request-timeout=15s get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] && { ok=1; break; }
  done
  if [ "$ok" != 1 ]; then
    say "❗$node did not become Ready within ${timeout_s}s and is left cordoned. On the node:"
    say "   journalctl -b -u nmstate-configuration -u nmstate | tail -40      (docs/TROUBLESHOOTING.md, balance-slb)"
    exit 1
  fi
  on_node "$addr" "$verify" || { say "❗$node is Ready but the balance-slb state is wrong; left cordoned"; exit 1; }
  oc adm uncordon "$node" >/dev/null && log "$node: on balance-slb, uncordoned"
  n=$((n + 1))
done
log "done: $n node(s) rebooted into balance-slb"
