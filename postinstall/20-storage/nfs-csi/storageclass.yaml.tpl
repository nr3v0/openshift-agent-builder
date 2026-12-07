# Rendered by scripts/day2-storage.sh (STORAGE=nfs-csi). StorageClass parameters are immutable:
# to change one, delete the class and run `make storage` again (existing volumes keep theirs).
---
# mountOptions for DeleteVolume / DeleteSnapshot: without it the driver mounts the share with
# defaults when it removes a volume's directory.
apiVersion: v1
kind: Secret
metadata:
  name: mount-options
  namespace: csi-driver-nfs
type: Opaque
stringData:
  mountOptions: "${NFS_MOUNT_OPTIONS}"
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: nfs-csi
provisioner: nfs.csi.k8s.io
parameters:
  server: "${NFS_SERVER}"
  share: "${NFS_SHARE}"
  # one directory per volume, grouped by cluster and namespace so several clusters can share an export
  subDir: "${NFS_SUBDIR}/${pvc.metadata.namespace}/${pvc.metadata.name}"
  # 0 = the driver does not chmod the directory; the export's own permissions apply
  mountPermissions: "0"
  csi.storage.k8s.io/provisioner-secret-name: mount-options
  csi.storage.k8s.io/provisioner-secret-namespace: csi-driver-nfs
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
mountOptions:
  - ${NFS_MOUNT_OPTIONS}
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: csi-nfs-snapclass
driver: nfs.csi.k8s.io
deletionPolicy: Delete
parameters:
  csi.storage.k8s.io/snapshotter-secret-name: mount-options
  csi.storage.k8s.io/snapshotter-secret-namespace: csi-driver-nfs
