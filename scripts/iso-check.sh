#!/usr/bin/env bash
#
# iso-check.sh <agent ISO>
#
# With LOAD_BALANCER=UserManaged: read the ignition config embedded in the agent ISO and prove that
# the AgentClusterInstall the node will register carries loadBalancer.type: UserManaged. The setting
# is lost silently when the installer regenerates the manifests (scripts/aci-loadbalancer.sh says
# why), and an ISO without it only fails on the node. Needs coreos-installer or podman.
# Without LOAD_BALANCER=UserManaged there is nothing to check.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
iso=$(realpath "${1:?usage: iso-check.sh <agent ISO>}")
user_lb || exit 0
[ -r "$iso" ] || die "iso-check: no ISO at $iso"
# shellcheck disable=SC2034  # read by coreos_installer
CI_DIRS=("$(dirname "$iso")")

src=$(coreos_installer iso ignition show "$iso" |
  jq -r '.storage.files[] | select(.path | endswith("/agent-cluster-install.yaml")) | (.contents.compression // "") + " " + .contents.source' | head -1)
[ -n "$src" ] || die "iso-check: the ISO's ignition config has no agent-cluster-install.yaml"
comp=${src%% *}; data=${src#* }
decode() {
  case "$data" in
    data:*\;base64,*) base64 -d <<<"${data#*;base64,}" ;;
    data:,*) python3 -c 'import sys, urllib.parse; sys.stdout.write(urllib.parse.unquote(sys.argv[1]))' "${data#data:,}" ;;
    *) die "iso-check: unexpected encoding of agent-cluster-install.yaml in the ignition config" ;;
  esac
}
if [ "$comp" = gzip ]; then aci=$(decode | gunzip); else aci=$(decode); fi
lb=$(yq '.spec.loadBalancer.type // ""' <<<"$aci")
[ "$lb" = UserManaged ] || die "iso-check: the ISO registers loadBalancer.type '${lb:-unset}', not UserManaged. Do not boot it (see scripts/aci-loadbalancer.sh)"
echo "✓ ISO: the cluster is registered with loadBalancer.type UserManaged, VIPs $(yq '[.spec.apiVIPs[]?, .spec.ingressVIPs[]?] | unique | join(" ")' <<<"$aci"), machine networks $(yq '[.spec.networking.machineNetwork[].cidr] | join(" ")' <<<"$aci")"
