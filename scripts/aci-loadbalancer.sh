#!/usr/bin/env bash
#
# aci-loadbalancer.sh <installer directory>
#
# Carry platform.baremetal.loadBalancer.type: UserManaged from install-config.yaml into the
# cluster manifests, for LOAD_BALANCER=UserManaged.
#
# Why this exists: `openshift-install agent create image` up to 5.0 accepts the setting in
# install-config.yaml and then drops it. The agent installer turns install-config.yaml into an
# AgentClusterInstall for the install service on the node, and 5.0 copies the VIPs but not
# spec.loadBalancer (openshift/installer issue 10108; fixed in 5.1 by PR 10558, AGENT-626). The
# install service then registers a cluster with its own load balancer, and nodes in different
# networks fail its checks (VIPs outside "the" machine network, hosts not in one layer-2 group).
#
# What it does, in <installer directory> (holding install-config.yaml and agent-config.yaml):
#   1. openshift-install agent create cluster-manifests   (consumes the two configs; they stay in
#      the installer's state file, so rootDeviceHints, roles and BMC data are not lost)
#   2. set spec.loadBalancer.type: UserManaged in cluster-manifests/agent-cluster-install.yaml
# `agent create image` (or pxe-files) then reads the edited manifests from disk. When the installer
# already wrote the field (5.1 and later) nothing is changed.
#
# The check at the end is the point: if the field is not there, stop, because an ISO built
# without it looks fine and fails on the node an hour later.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
dir="${1:?usage: aci-loadbalancer.sh <installer directory>}"
user_lb || { echo "ℹ LOAD_BALANCER is not UserManaged: nothing to do"; exit 0; }

aci="$dir/cluster-manifests/agent-cluster-install.yaml"
if [ ! -r "$aci" ]; then
  [ -r "$dir/install-config.yaml" ] || die "aci-loadbalancer: no install-config.yaml and no cluster-manifests/ in $dir"
  openshift-install --dir="$dir" --log-level=warn agent create cluster-manifests
fi
[ -r "$aci" ] || die "aci-loadbalancer: the installer did not write $aci"

if [ "$(yq '.spec.loadBalancer.type // ""' "$aci")" = UserManaged ]; then
  echo "✓ the installer wrote loadBalancer.type UserManaged itself"
else
  yq -i '.spec.loadBalancer.type = "UserManaged"' "$aci"
  echo "✓ set spec.loadBalancer.type: UserManaged in $aci (openshift-install $(openshift-install version | awk 'NR==1{print $2}') does not copy it from install-config.yaml)"
fi
[ "$(yq '.spec.loadBalancer.type' "$aci")" = UserManaged ] || die "aci-loadbalancer: $aci still has no loadBalancer.type"
[ "$(yq '.spec.platformType' "$aci")" = BareMetal ] || die "aci-loadbalancer: $aci is platform $(yq '.spec.platformType' "$aci"), expected BareMetal"
