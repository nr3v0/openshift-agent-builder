#!/usr/bin/env bash
#
# node-labels.sh - put the labels named in BMnn_LABELS on each node (space-separated key=value).
#
# The use that asked for it: topology.kubernetes.io/zone per node when the nodes sit in different
# networks or sites, so that the scheduler, pod topology spread and storage can tell them apart.
# Labels are applied with --overwrite, so a changed value in the env file is what the node gets;
# a label removed from the env file is not removed from the node (remove it with `oc label node <n> <key>-`).
# Hosts without BMnn_LABELS are left alone.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

n=0
for id in $(host_ids); do
  labels=$(hv "$id" LABELS); [ -n "$labels" ] || continue
  node=$(host_fqdn "$id")
  oc get node "$node" >/dev/null 2>&1 || node=$(host_short "$id")
  # shellcheck disable=SC2086  # one argument per label
  oc label node "$node" --overwrite $labels
  n=$((n + 1))
done
[ "$n" -gt 0 ] || echo "ℹ no BMnn_LABELS set: nothing to label"
oc get nodes -L topology.kubernetes.io/zone
