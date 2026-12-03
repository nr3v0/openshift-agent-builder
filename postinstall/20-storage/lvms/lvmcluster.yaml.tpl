# LVMCluster for STORAGE=lvms. scripts/day2-storage.sh sets deviceSelector from BMnn_DATA_DEVICES:
# `paths` on a single node, `optionalPaths` on several (each node has its own by-id names, and a
# path that does not exist on a node must not fail it). Devices are named, never auto-discovered,
# so LVMS cannot pick up a disk you meant for something else.
# Namespace openshift-lvm-storage, not openshift-storage: ODF owns that one.
apiVersion: lvm.topolvm.io/v1alpha1
kind: LVMCluster
metadata:
  name: lvmcluster
  namespace: openshift-lvm-storage
spec:
  storage:
    deviceClasses:
      - name: vg1
        default: true
        fstype: xfs
        deviceSelector:
          forceWipeDevicesAndDestroyAllData: false
        thinPoolConfig:
          name: thin-pool-1
          sizePercent: 90
          overprovisionRatio: ${LVMS_OVERPROVISION_RATIO}
