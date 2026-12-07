#!/usr/bin/env bash
#
# smoke-test.sh
#
# Proves that day 2 works by using it, because the operators report Available without doing so:
# a registry on S3 can be "ready" and fail every push, and a StorageClass exists whether or not the
# server behind it accepts writes.
#
#   storage   a PVC on the default StorageClass binds and a pod (restricted, random uid) writes to it
#   registry  an in-cluster build pushes an image; a pod on every other node pulls and runs it
#
# Each part is skipped with a note when the cluster has no default StorageClass / no managed
# registry. Everything happens in one throwaway namespace, deleted at the end (pass or fail).
#
#   SMOKE_IMAGE     base image, default registry.access.redhat.com/ubi9/ubi-minimal (set it to a
#                   mirrored image on a disconnected cluster)
#   SMOKE_TIMEOUT   seconds per step, default 300
#   SMOKE_KEEP=1    leave the namespace behind for inspection

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
img="${SMOKE_IMAGE:-registry.access.redhat.com/ubi9/ubi-minimal}"
tmo="${SMOKE_TIMEOUT:-300}"
ns="smoke-test-$(date +%H%M%S)"
rc=0
sec='{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}'

cleanup() {
  if [ "${SMOKE_KEEP:-0}" = 1 ]; then
    say "namespace $ns kept (SMOKE_KEEP=1)"
  else
    oc delete namespace "$ns" --wait=false >/dev/null 2>&1
  fi
}
trap cleanup EXIT

# wait_phase <kind/name> <jsonpath> <seconds> <done-regex> - print the final value
wait_phase() {
  local end=$(( $(date +%s) + $3 )) v=""
  while [ "$(date +%s)" -lt "$end" ]; do
    v=$(oc -n "$ns" get "$1" -o jsonpath="$2" 2>/dev/null)
    if [[ "$v" =~ ^($4)$ ]]; then break; fi
    sleep 4
  done
  echo "$v"
}
fail() { echo "❗$*"; rc=1; }
events() { oc -n "$ns" get events --sort-by=.lastTimestamp 2>/dev/null | tail -5 | cut -c1-220 | sed 's/^/    /'; }

oc create namespace "$ns" >/dev/null || die "smoke-test: cannot create namespace $ns"

# --- storage -----------------------------------------------------------------------------------
sc=$(oc get sc -o json | jq -r '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true") | .metadata.name][0] // ""')
if [ -z "$sc" ]; then
  echo "ℹ storage: no default StorageClass, skipped"
else
  case "$(oc get sc "$sc" -o jsonpath='{.provisioner}')" in *cephfs*|nfs.csi.k8s.io) mode=ReadWriteMany ;; *) mode=ReadWriteOnce ;; esac
  oc -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: smoke}
spec: {accessModes: [$mode], resources: {requests: {storage: 1Gi}}}
---
apiVersion: v1
kind: Pod
metadata: {name: smoke-pvc}
spec:
  restartPolicy: Never
  containers:
  - name: c
    image: $img
    command: ["sh", "-c", "echo written > /d/f && cat /d/f && df -h /d | tail -1"]
    volumeMounts: [{name: d, mountPath: /d}]
    securityContext: $sec
  volumes: [{name: d, persistentVolumeClaim: {claimName: smoke}}]
YAML
  p=$(wait_phase pod/smoke-pvc '{.status.phase}' "$tmo" 'Succeeded|Failed')
  if [ "$p" = Succeeded ]; then
    echo "✓ storage: PVC on $sc ($mode) bound, pod wrote and read a file: $(oc -n "$ns" logs smoke-pvc 2>/dev/null | tail -1 | awk '{print $1}')"
  else
    fail "storage: StorageClass $sc, PVC is $(oc -n "$ns" get pvc smoke -o jsonpath='{.status.phase}'), pod is ${p:-not created}"
    events
  fi
fi

# --- registry ----------------------------------------------------------------------------------
state=$(oc get configs.imageregistry.operator.openshift.io cluster -o jsonpath='{.spec.managementState}' 2>/dev/null)
if [ "$state" != Managed ]; then
  echo "ℹ registry: image registry is ${state:-absent}, skipped"
else
  printf 'FROM %s\nRUN echo pushed-and-pulled > /proof\n' "$img" | oc -n "$ns" new-build --name=smoke -D - >/dev/null 2>&1
  b=$(wait_phase build/smoke-1 '{.status.phase}' "$((tmo * 2))" 'Complete|Failed|Error|Cancelled')
  ref=$(oc -n "$ns" get is smoke -o jsonpath='{.status.tags[0].items[0].dockerImageReference}' 2>/dev/null)
  if [ "$b" != Complete ] || [ -z "$ref" ]; then
    fail "registry: build is ${b:-not created}; the push failed"
    oc -n "$ns" logs build/smoke-1 2>&1 | grep -iE 'error|fail' | tail -3 | cut -c1-220 | sed 's/^/    /'
    echo "    registry log: oc logs deploy/image-registry -n openshift-image-registry | grep -i error"
  else
    built=$(oc -n "$ns" get pod smoke-1-build -o jsonpath='{.spec.nodeName}')
    others=$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -vx "$built")
    [ -n "$others" ] || others=$built
    i=0; okn=""
    for node in $others; do
      i=$((i + 1))
      oc -n "$ns" run "pull-$i" --image="$ref" --restart=Never --overrides="{\"spec\":{\"nodeName\":\"$node\",\"tolerations\":[{\"operator\":\"Exists\"}],\"containers\":[{\"name\":\"c\",\"image\":\"$ref\",\"command\":[\"cat\",\"/proof\"],\"securityContext\":$sec}]}}" >/dev/null
    done
    i=0
    for node in $others; do
      i=$((i + 1)); p=$(wait_phase "pod/pull-$i" '{.status.phase}' "$tmo" 'Succeeded|Failed')
      if [ "$p" = Succeeded ] && [ "$(oc -n "$ns" logs "pull-$i" 2>/dev/null)" = pushed-and-pulled ]; then
        okn="$okn $node"
      else
        fail "registry: pull on $node is ${p:-not started}"
        events
      fi
    done
    [ -z "$okn" ] || echo "✓ registry: built and pushed on $built, pulled and ran on$okn"
  fi
fi
exit $rc
