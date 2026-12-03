# StorageCluster for STORAGE=odf-tnf (two-node with fencing), as the console wizard creates it for
# backing storage "localblock" on a two-node cluster: flexible scaling, one replica per device set,
# one device set per data device (ODF_DEVICE_SETS, computed by scripts/day2-storage.sh).
# Object storage (MCG, RGW) is not supported on two-node ODF and is switched off.
apiVersion: ocs.openshift.io/v1
kind: StorageCluster
metadata:
  name: ocs-storagecluster
  namespace: openshift-storage
spec:
  flexibleScaling: true
  monDataDirHostPath: /var/lib/rook
  managedResources:
    cephObjectStoreUsers:
      reconcileStrategy: ignore
    cephObjectStores:
      reconcileStrategy: ignore
  multiCloudGateway:
    reconcileStrategy: ignore
  storageDeviceSets:
    - name: ocs-deviceset
      count: ${ODF_DEVICE_SETS}
      replica: 1
      portable: false
      dataPVCTemplate:
        spec:
          accessModes:
            - ReadWriteOnce
          resources:
            requests:
              storage: "1"
          storageClassName: localblock
          volumeMode: Block
