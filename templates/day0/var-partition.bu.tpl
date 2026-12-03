# var-partition.bu.tpl - a separate /var on the boot disk, one MachineConfig per role.
#
# Ignition creates the partition before the root filesystem grows, so root ends just before
# VAR_START_MIB. This can only be done at install time. VAR_SIZE_MIB=0 means "the rest of the disk".
# A MachineConfig is pool-wide: the same offsets apply to every node of the role, so choose them
# for the smallest boot disk in the pool. /dev/disk/by-id/coreos-boot-disk is whatever disk
# rootDeviceHints selected, so no device name appears here.
variant: openshift
version: ${BUTANE_SPEC}
metadata:
  name: 98-${MC_ROLE}-var-partition
  labels:
    machineconfiguration.openshift.io/role: ${MC_ROLE}
storage:
  disks:
    - device: /dev/disk/by-id/coreos-boot-disk
      wipe_table: false
      partitions:
        - label: var
          start_mib: ${VAR_START_MIB}
          size_mib: ${VAR_SIZE_MIB}
  filesystems:
    - device: /dev/disk/by-partlabel/var
      path: /var
      format: xfs
      mount_options: [defaults, prjquota]
      with_mount_unit: true
