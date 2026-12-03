# StorageCluster for STORAGE=odf (three or more storage nodes, replica 3).
# ODF_DEVICE_SETS = number of data devices / 3, computed by scripts/day2-storage.sh.
# The requested size is a lower bound for matching local PVs: set ODF_OSD_SIZE at or just below
# the size of the smallest data device.
apiVersion: ocs.openshift.io/v1
kind: StorageCluster
metadata:
  name: ocs-storagecluster
  namespace: openshift-storage
spec:
  monDataDirHostPath: /var/lib/rook
  storageDeviceSets:
    - name: ocs-deviceset
      count: ${ODF_DEVICE_SETS}
      replica: 3
      portable: false
      dataPVCTemplate:
        spec:
          accessModes:
            - ReadWriteOnce
          resources:
            requests:
              storage: ${ODF_OSD_SIZE}
          storageClassName: localblock
          volumeMode: Block
