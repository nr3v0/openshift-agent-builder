#!/usr/bin/env bash
#
# slb-rollout.sh [--wait-mcp]
#
# Makes sure every NET_LAYOUT=slb-vlan node has actually booted into the balance-slb state.
#
# The MachineConfig from gen-slb-machineconfig.sh only places /etc/nmstate/openshift/<host>.yml; the
# node applies that file at boot. Whether the Machine Config Operator reboots the node for it depends
# on the release: OpenShift 5.0 writes the file and reports the pool Updated without rebooting, so
# nothing changes until something else reboots the node. This script closes that gap and is a no-op
# for a node that already runs br-phy.
#
# Per node, one at a time: wait until the cluster is settled (and, when the cluster runs Ceph, until
# Ceph reports no placement-group, OSD or monitor problem - see ceph_settled in lib.sh), drain, reboot, wait for Ready, check
# that br-phy exists and both bond members are physical NICs, uncordon. It stops at the first node
# that does not come back right and leaves that node cordoned, so the rest of the cluster stays as it is.
#
# Resuming: run it again. A node that is already on balance-slb is checked and, when it was left
# cordoned by an interrupted run, uncordoned; cordoned nodes do not count against "settled".
# A drain that fails or times out (a PodDisruptionBudget that cannot be met, for example) stops the
# run before the reboot: fix what blocks it, or set SLB_DRAIN_FORCE=yes to reboot the node anyway.
#
# --wait-mcp (used by `make slb-pivot` right after applying the MachineConfigs): first wait until a
# pool has taken a 10-br-ex-* MachineConfig into its rendered config and every pool has finished
# rolling that config out, so the files are on the nodes before any of them is rebooted.
#
#   SSH_PRIVATE_KEY_FILE key for user core (host keys: see node_ssh in lib.sh)
#   NODE_DOMAIN          for hosts without BMnn_IP
#   SLB_REBOOT_TIMEOUT   seconds to wait for a rebooted node to be Ready (default 900)
#   SLB_DRAIN_FORCE      yes = reboot a node even when its drain did not finish
#   SLB_CEPH_TIMEOUT     seconds to wait for Ceph to settle before each drain (default 1800)
#   SLB_CEPH_WAIT        no = do not wait for Ceph (only when you have checked it yourself)

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
timeout_s="${SLB_REBOOT_TIMEOUT:-900}"
on_node() { node_ssh "$@"; }
log() { echo "$(date +%T) $*"; }

settled() {
  for _ in $(seq 1 60); do
    if [ "$(oc --request-timeout=15s get nodes --no-headers 2>/dev/null | awk '$2 !~ /^Ready(,|$)/' | wc -l)" = 0 ] &&
       [ "$(oc --request-timeout=15s get co etcd kube-apiserver --no-headers 2>/dev/null | awk '$3=="True" && $4=="False" && $5=="False"' | wc -l)" = 2 ]; then return 0; fi
    sleep 15
  done
  return 1
}

verify() { on_node "$1" sudo bash -c "$(printf '%q' "$SLB_VERIFY")" slb-verify "${MACHINE_MTU:-}"; }

wait_mcp() { # up to 45 min
  local end=$(( $(date +%s) + 2700 )) j
  echo "waiting for the MachineConfigPools to take the 10-br-ex MachineConfigs and finish"
  while [ "$(date +%s)" -lt "$end" ]; do
    j=$(oc --request-timeout=15s get mcp -o json 2>/dev/null) || { sleep 10; continue; }
    if jq -e '([.items[] | select(any(.spec.configuration.source[]?; .name | startswith("10-br-ex-")))] | length > 0)
        and all(.items[]; .spec.configuration.name == .status.configuration.name
                          and (.status.updatedMachineCount // 0) == (.status.machineCount // 0)
                          and (.status.degradedMachineCount // 0) == 0)' <<<"$j" >/dev/null; then return 0; fi
    sleep 10
  done
  oc get mcp >&2 || true
  die "slb-rollout: the MachineConfigPools did not finish within 45 min"
}
case "${1:-}" in
  --wait-mcp) wait_mcp ;;
  "") ;;
  *) die "usage: slb-rollout.sh [--wait-mcp]" ;;
esac

drainlog=$(mktemp); trap 'rm -f "$drainlog"' EXIT
n=0
for id in $(host_ids); do
  [ "$(host_layout "$id")" = slb-vlan ] || continue
  short=$(host_short "$id"); addr=$(host_addr "$id")
  node=$(oc get nodes -o name | sed 's|^node/||' | grep -E "^${short}(\\.|\$)" | head -1)
  [ -n "$node" ] || die "slb-rollout: no cluster node matches $short"
  if on_node "$addr" 'sudo ovs-vsctl br-exists br-phy' 2>/dev/null; then
    if [ "$(oc get node "$node" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)" = true ]; then
      # left cordoned by a run that was interrupted between the reboot and the uncordon
      verify "$addr" >/dev/null || { say "❗$node is on br-phy but the balance-slb state is wrong; left cordoned (make slb-check)"; exit 1; }
      oc adm uncordon "$node" >/dev/null && log "$node: already on balance-slb, was still cordoned: uncordoned"
    else log "$node: already on balance-slb"; fi
    continue
  fi
  on_node "$addr" "test -s /etc/nmstate/openshift/$short.yml" 2>/dev/null ||
    die "slb-rollout: $node has no /etc/nmstate/openshift/$short.yml yet (is the MachineConfigPool Updated?)"
  settled || die "slb-rollout: cluster not settled (all nodes Ready, etcd and kube-apiserver steady); not touching $node"
  if [ "${SLB_CEPH_WAIT:-}" != no ]; then
    log "$node: waiting for Ceph to settle"
    ceph_settled "${SLB_CEPH_TIMEOUT:-1800}" ||
      die "slb-rollout: not draining $node while Ceph still recovers (a drain now can deadlock two-node ODF). Check: oc get cephcluster -n openshift-storage -o jsonpath='{.items[0].status.ceph.details}'"
  fi
  log "$node: drain"
  if ! oc adm drain "$node" --ignore-daemonsets --delete-emptydir-data --force --timeout=300s >"$drainlog" 2>&1; then
    tail -5 "$drainlog" | sed 's/^/    /' >&2
    if [ "${SLB_DRAIN_FORCE:-}" = yes ]; then log "$node: drain did not finish; SLB_DRAIN_FORCE=yes, rebooting anyway"
    else
      say "❗$node: drain did not finish, so it was not rebooted. It is cordoned: fix what blocks the drain and re-run,"
      say "   or re-run with SLB_DRAIN_FORCE=yes to reboot it anyway, or: oc adm uncordon $node"
      exit 1
    fi
  fi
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
  verify "$addr" || { say "❗$node is Ready but the balance-slb state is wrong; left cordoned"; exit 1; }
  oc adm uncordon "$node" >/dev/null && log "$node: on balance-slb, uncordoned"
  n=$((n + 1))
done
log "done: $n node(s) rebooted into balance-slb"
