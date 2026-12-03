# Registry storage, rendered by scripts/day2-registry.sh.
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: image-registry-storage
  namespace: openshift-image-registry
spec:
  accessModes:
    - ${REG_ACCESS_MODE}
  storageClassName: ${REG_STORAGE_CLASS}
  resources:
    requests:
      storage: ${REGISTRY_SIZE}
