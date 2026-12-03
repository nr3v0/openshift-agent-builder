# roles: master
# spare-partition.bu.tpl - an unformatted partition labelled "spare" on each master's boot disk.
#
# Needed by STORAGE=odf-tnf: it backs the DRBD device that carries the floating Ceph monitor, and
# drbd-setup wants a 10-50 GiB leaf device of identical size on both nodes (ODF_MON_DEVICE,
# normally /dev/disk/by-partlabel/spare). Like /var it can only be carved out at install time.
# One offset for both masters, because a MachineConfig is pool-wide: compute it from the smaller
# boot disk (disk size in MiB - SPARE_SIZE_MIB - 1 for the backup GPT header).
variant: openshift
version: ${BUTANE_SPEC}
metadata:
  name: 98-${MC_ROLE}-spare-partition
  labels:
    machineconfiguration.openshift.io/role: ${MC_ROLE}
storage:
  disks:
    - device: /dev/disk/by-id/coreos-boot-disk
      wipe_table: false
      partitions:
        - label: spare
          start_mib: ${SPARE_START_MIB}
          size_mib: ${SPARE_SIZE_MIB}
