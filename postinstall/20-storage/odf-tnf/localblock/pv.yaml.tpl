# One OSD PV per data device, rendered by scripts/day2-storage.sh:
#   PV_NAME, PV_HOST (the node's hostname label), PV_DEVICE (a /dev/disk/by-* path), ODF_OSD_SIZE.
# The two-node guide wants matching sizes on both nodes, so every PV declares ODF_OSD_SIZE: use
# the size of the smallest data device.
apiVersion: v1
kind: PersistentVolume
metadata:
  name: ${PV_NAME}
  labels:
    app.kubernetes.io/part-of: odf-local-pv
spec:
  capacity:
    storage: ${ODF_OSD_SIZE}
  volumeMode: Block
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Delete
  storageClassName: localblock
  local:
    path: ${PV_DEVICE}
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values:
                - ${PV_HOST}
