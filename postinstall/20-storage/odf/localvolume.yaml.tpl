# LocalVolume for STORAGE=odf: turns the BMnn_DATA_DEVICES into block PVs of class "localblock".
# A LocalVolume with named by-id paths, not a LocalVolumeSet: discovery by size and type would also
# claim any other empty disk in the node. scripts/day2-storage.sh fills devicePaths with every
# node's devices; a node simply ignores the paths it does not have.
apiVersion: local.storage.openshift.io/v1
kind: LocalVolume
metadata:
  name: localblock
  namespace: openshift-local-storage
spec:
  nodeSelector:
    nodeSelectorTerms:
      - matchExpressions:
          - key: cluster.ocs.openshift.io/openshift-storage
            operator: Exists
  storageClassDevices:
    - storageClassName: localblock
      volumeMode: Block
      devicePaths: []
