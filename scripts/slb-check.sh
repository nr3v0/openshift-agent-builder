#!/usr/bin/env bash
#
# slb-check.sh - on every cluster node, through `oc debug`: the bond is balance-slb, both members
# are real NICs, br-ex and the members carry MACHINE_MTU, and br-ex has the node address.
# The check itself is lib.sh SLB_VERIFY, the one slb-rollout.sh runs after each reboot.

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
rc=0
for n in $(oc get nodes -o name); do
  echo "== $n"
  oc debug -q "$n" -- chroot /host bash -c "$SLB_VERIFY" slb-verify "${MACHINE_MTU:-1500}" </dev/null || rc=1
done
exit $rc
