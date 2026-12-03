#!/usr/bin/env bash
#
# day2-registry.sh - put the internal image registry on persistent storage.
#
# An agent-based (bare metal) install leaves the registry Removed, because there is no storage for
# it yet. That is why this runs after `make storage`.
#
#   REGISTRY_STORAGE_CLASS   default: the cluster's default StorageClass
#   REGISTRY_ACCESS_MODE     default: ReadWriteMany for a CephFS class, otherwise ReadWriteOnce
#   REGISTRY_SIZE            default 100Gi
#
# ReadWriteMany -> one replica per node (at most 2), rolling update.
# ReadWriteOnce -> one replica, Recreate: two pods cannot share the volume, and a rolling update
#                  would deadlock waiting for the old pod to release it.
# With no default StorageClass at all (STORAGE=none) nothing is changed.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
P="${POSTINSTALL_DIR:-$here/../postinstall}/30-registry"

sc="${REGISTRY_STORAGE_CLASS:-}"
if [ -z "$sc" ] && oc get sc ocs-storagecluster-cephfs >/dev/null 2>&1; then sc=ocs-storagecluster-cephfs; fi
if [ -z "$sc" ]; then
  sc=$(oc get sc -o json | jq -r '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true") | .metadata.name][0] // ""')
fi
if [ -z "$sc" ]; then
  echo "ℹ no REGISTRY_STORAGE_CLASS and no default StorageClass: the image registry is left as it is"
  echo "  (run make storage first, or set REGISTRY_STORAGE_CLASS)"
  exit 0
fi
oc get sc "$sc" >/dev/null || die "StorageClass $sc does not exist"

mode="${REGISTRY_ACCESS_MODE:-}"
if [ -z "$mode" ]; then
  case "$(oc get sc "$sc" -o jsonpath='{.provisioner}')" in *cephfs*) mode=ReadWriteMany ;; *) mode=ReadWriteOnce ;; esac
fi
nodes=$(oc get nodes --no-headers | wc -l)
if [ "$mode" = ReadWriteMany ] && [ "$nodes" -gt 1 ]; then replicas=2; strategy=RollingUpdate; else replicas=1; strategy=Recreate; fi
echo "registry: StorageClass $sc, $mode, ${REGISTRY_SIZE:-100Gi}, $replicas replica(s), $strategy"

REG_STORAGE_CLASS="$sc" REG_ACCESS_MODE="$mode" REGISTRY_SIZE="${REGISTRY_SIZE:-100Gi}" "$here/render.sh" "$P/pvc.yaml.tpl" | oc apply -f -
# emptyDir: null drops any temporary emptyDir storage (the ODF two-node DRBD setup configures one)
oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p \
  "{\"spec\":{\"managementState\":\"Managed\",\"replicas\":$replicas,\"rolloutStrategy\":\"$strategy\",\"storage\":{\"managementState\":\"Managed\",\"emptyDir\":null,\"pvc\":{\"claim\":\"image-registry-storage\"}}}}"
echo "waiting for the image-registry deployment"; t=0
until oc get deploy/image-registry -n openshift-image-registry >/dev/null 2>&1; do
  t=$((t + 10)); [ "$t" -le 300 ] || die "no image-registry deployment after 5 min: oc get co image-registry"
  sleep 10
done
oc rollout status deploy/image-registry -n openshift-image-registry --timeout=900s
