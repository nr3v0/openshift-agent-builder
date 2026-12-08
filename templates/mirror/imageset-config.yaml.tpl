# ImageSetConfiguration for oc-mirror v2 (make mirror). RELEASE_MINOR is the 5.0 of RELEASE_VERSION;
# with an exact RELEASE_VERSION (5.0.1) make mirror-config adds minVersion and maxVersion to the
# channel, so exactly that release is mirrored.
# The release channel plus the operators the
# local day-2 baseline can install. Add the packages your GitOps repository installs; an operator
# that is not mirrored cannot be installed on a disconnected cluster, and neither can one whose
# OLM dependencies are missing (ODF, for example, pulls in several packages - all listed here).
kind: ImageSetConfiguration
apiVersion: mirror.openshift.io/v2alpha1
mirror:
  platform:
    architectures:
      - ${ARCHITECTURE}
    channels:
      - name: ${RELEASE_CHANNEL}-${RELEASE_MINOR}
        type: ocp
  operators:
    - catalog: registry.redhat.io/redhat/redhat-operator-index:v${RELEASE_MINOR}
      packages:
        - name: kubernetes-nmstate-operator
        - name: lvms-operator
        - name: local-storage-operator
        - name: odf-operator
        - name: ocs-operator
        - name: rook-ceph-operator
        - name: mcg-operator
        - name: odf-csi-addons-operator
        - name: ocs-client-operator
        - name: odf-prometheus-operator
        - name: recipe
        - name: cephcsi-operator
        - name: odf-dependencies
        - name: odf-external-snapshotter-operator
        - name: ocs-tls-profiles
        - name: kubevirt-hyperconverged
        - name: openshift-gitops-operator
  additionalImages:
    - name: registry.redhat.io/ubi9/ubi:latest
