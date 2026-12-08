#!/usr/bin/env bash
#
# day2-operator.sh nmstate | virt | gitops
#
# The day-2 operators that are "a Subscription, wait for its CRD, then the instance". An operator's
# webhook lags its CRD, so the instance is applied with retries rather than after a fixed sleep.
#
#   nmstate   Kubernetes NMState operator and its NMState instance
#   virt      OpenShift Virtualization and the HyperConverged instance; with an ODF backend, the
#             virtualization-tuned RBD class becomes the default for VM disks
#   gitops    OpenShift GitOps, then the hand-off: a root Application from GITOPS_REPO_URL
#             (GITOPS_REPO_PATH, GITOPS_REPO_REVISION; GITOPS_REPO_KEY_FILE for a private ssh
#             repository; GITOPS_CLUSTER_ADMIN=yes lets Argo CD manage cluster-scoped resources)

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
P="${POSTINSTALL_DIR:-$here/../postinstall}"

case "${1:?usage: day2-operator.sh nmstate|virt|gitops}" in
  nmstate)
    oc apply -k "$P/10-nmstate/operator"
    wait_crd nmstates.nmstate.io
    apply_retry -k "$P/10-nmstate/instance" ;;
  virt)
    oc apply -k "$P/40-virt/operator"
    wait_crd hyperconvergeds.hco.kubevirt.io
    apply_retry -k "$P/40-virt/instance"
    oc wait hyperconverged/kubevirt-hyperconverged -n openshift-cnv --for condition=Available --timeout=1800s
    # ODF adds a virtualization-tuned RBD class once it sees CNV; make it the default for VM disks
    case "$STORAGE" in odf*)
      sc=ocs-storagecluster-ceph-rbd-virtualization
      if (wait_for 600 "StorageClass $sc" oc get sc "$sc"); then
        oc annotate sc "$sc" --overwrite storageclass.kubevirt.io/is-default-virt-class=true
      else echo "ℹ $sc is not there after 10 min - re-run make virt later"; fi ;;
    esac ;;
  gitops)
    oc apply -k "$P/90-gitops/operator"
    wait_crd argocds.argoproj.io
    wait_for 900 "ArgoCD openshift-gitops" oc get argocd openshift-gitops -n openshift-gitops
    oc patch argocd openshift-gitops -n openshift-gitops --type merge --patch-file "$P/90-gitops/instance/rbac-patch.yaml"
    oc wait argocd openshift-gitops -n openshift-gitops --for=jsonpath='{.status.phase}'=Available --timeout=600s
    if [ "${GITOPS_CLUSTER_ADMIN:-}" = yes ]; then oc apply -f "$P/90-gitops/instance/cluster-admin-binding.yaml"; fi
    if [ -n "${GITOPS_REPO_KEY_FILE:-}" ]; then
      [ -r "$GITOPS_REPO_KEY_FILE" ] || die "GITOPS_REPO_KEY_FILE not readable"
      oc create secret generic repo-root -n openshift-gitops --from-literal=type=git --from-literal=url="${GITOPS_REPO_URL:?GITOPS_REPO_URL is not set}" \
        --from-file=sshPrivateKey="$GITOPS_REPO_KEY_FILE" --dry-run=client -o yaml | oc apply -f -
      oc label secret repo-root -n openshift-gitops --overwrite argocd.argoproj.io/secret-type=repository
    fi
    if [ -n "${GITOPS_REPO_URL:-}" ]; then
      "$here/render.sh" "$P/90-gitops/root-app.yaml.tpl" | oc apply -f -
      echo "✓ root Application '${CLUSTER_NAME}-root' -> $GITOPS_REPO_URL $GITOPS_REPO_PATH @ $GITOPS_REPO_REVISION"
    else echo "ℹ GITOPS_REPO_URL is not set: Argo CD is installed, no root Application created"; fi
    echo "Argo CD: https://$(oc get route openshift-gitops-server -n openshift-gitops -o jsonpath='{.spec.host}')" ;;
  *) die "usage: day2-operator.sh nmstate|virt|gitops" ;;
esac
