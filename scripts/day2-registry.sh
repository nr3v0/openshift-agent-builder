#!/usr/bin/env bash
#
# day2-registry.sh - put the internal image registry on persistent storage.
#
# An agent-based (bare metal) install leaves the registry Removed, because there is no storage for
# it yet. That is why this runs after `make storage`.
#
#   REGISTRY_STORAGE         pvc (default) | s3
#   REGISTRY_REPLICAS        s3 only, default 2
#   S3_ENDPOINT              s3: https://host:port of an S3-compatible store (path-style addressing)
#   S3_BUCKET_NAME           s3: an existing bucket
#   S3_REGION                s3: default us-east-1 (what most non-AWS stores expect)
#   S3_CA_FILE               s3: PEM bundle the endpoint's certificate chains to, when it is not public
#   S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY   s3: from secrets.env, never from cluster.env
#   REGISTRY_STORAGE_CLASS   default: the cluster's default StorageClass
#   REGISTRY_ACCESS_MODE     default: ReadWriteMany for a CephFS or csi-driver-nfs class, otherwise ReadWriteOnce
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

wait_rollout() {
  echo "waiting for the image-registry deployment"; local t=0
  until oc get deploy/image-registry -n openshift-image-registry >/dev/null 2>&1; do
    t=$((t + 10)); [ "$t" -le 300 ] || die "no image-registry deployment after 5 min: oc get co image-registry"
    sleep 10
  done
  oc rollout status deploy/image-registry -n openshift-image-registry --timeout=900s
}

# S3: the registry keeps its blobs in a bucket, so it needs no StorageClass and can run before
# (or without) `make storage`. The keys go into the Secret the operator reads, through file
# descriptors: never on a command line, never in a rendered file.
registry_s3() {
  load_secrets
  : "${S3_ENDPOINT:?S3_ENDPOINT is not set}" "${S3_BUCKET_NAME:?S3_BUCKET_NAME is not set}"
  : "${S3_ACCESS_KEY_ID:?S3_ACCESS_KEY_ID not set (${SECRETS_FILE:-secrets.env})}" "${S3_SECRET_ACCESS_KEY:?S3_SECRET_ACCESS_KEY not set (${SECRETS_FILE:-secrets.env})}"
  local replicas="${REGISTRY_REPLICAS:-2}" region="${S3_REGION:-us-east-1}" ca=null nodes
  nodes=$(oc get nodes --no-headers | wc -l); [ "$nodes" -gt 1 ] || replicas=1
  oc create secret generic image-registry-private-configuration-user -n openshift-image-registry --dry-run=client -o yaml \
    --from-file=REGISTRY_STORAGE_S3_ACCESSKEY=<(printf %s "$S3_ACCESS_KEY_ID") \
    --from-file=REGISTRY_STORAGE_S3_SECRETKEY=<(printf %s "$S3_SECRET_ACCESS_KEY") | oc apply -f -
  if [ -n "${S3_CA_FILE:-}" ]; then
    [ -r "$S3_CA_FILE" ] || die "S3_CA_FILE $S3_CA_FILE is not readable"
    oc create configmap image-registry-s3-bundle -n openshift-config --dry-run=client -o yaml \
      --from-file=ca-bundle.crt="$S3_CA_FILE" | oc apply -f -
    ca='{"name":"image-registry-s3-bundle"}'
  fi
  echo "registry: S3 bucket $S3_BUCKET_NAME at $S3_ENDPOINT (region $region), $replicas replica(s)"
  # storage Unmanaged: the bucket is yours, the operator must not create or delete it.
  # pvc/emptyDir null: only one storage backend may be set.
  oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p "$(jq -cn \
    --arg b "$S3_BUCKET_NAME" --arg e "$S3_ENDPOINT" --arg r "$region" --argjson n "$replicas" --argjson ca "$ca" \
    '{spec:{managementState:"Managed",replicas:$n,rolloutStrategy:"RollingUpdate",storage:{managementState:"Unmanaged",pvc:null,emptyDir:null,
      s3:({bucket:$b,region:$r,regionEndpoint:$e,virtualHostedStyle:false,encrypt:false} + (if $ca == null then {} else {trustedCA:$ca} end))}}}')"
  wait_rollout
}

case "${REGISTRY_STORAGE:-pvc}" in
  s3) registry_s3; exit 0 ;;
  pvc) ;;
  *) die "REGISTRY_STORAGE=${REGISTRY_STORAGE} is not one of pvc, s3" ;;
esac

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
  case "$(oc get sc "$sc" -o jsonpath='{.provisioner}')" in *cephfs*|nfs.csi.k8s.io) mode=ReadWriteMany ;; *) mode=ReadWriteOnce ;; esac
fi
nodes=$(oc get nodes --no-headers | wc -l)
if [ "$mode" = ReadWriteMany ] && [ "$nodes" -gt 1 ]; then replicas=2; strategy=RollingUpdate; else replicas=1; strategy=Recreate; fi
echo "registry: StorageClass $sc, $mode, ${REGISTRY_SIZE:-100Gi}, $replicas replica(s), $strategy"

REG_STORAGE_CLASS="$sc" REG_ACCESS_MODE="$mode" REGISTRY_SIZE="${REGISTRY_SIZE:-100Gi}" "$here/render.sh" "$P/pvc.yaml.tpl" | oc apply -f -
# emptyDir: null drops any temporary emptyDir storage (the ODF two-node DRBD setup configures one);
# s3: null drops an earlier REGISTRY_STORAGE=s3 setup (only one storage type may be set), and the
# key Secret and CA bundle that went with it are removed below.
oc patch configs.imageregistry.operator.openshift.io cluster --type merge -p \
  "{\"spec\":{\"managementState\":\"Managed\",\"replicas\":$replicas,\"rolloutStrategy\":\"$strategy\",\"storage\":{\"managementState\":\"Managed\",\"emptyDir\":null,\"s3\":null,\"pvc\":{\"claim\":\"image-registry-storage\"}}}}"
wait_rollout
oc delete secret image-registry-private-configuration-user -n openshift-image-registry --ignore-not-found
oc delete configmap image-registry-s3-bundle -n openshift-config --ignore-not-found
