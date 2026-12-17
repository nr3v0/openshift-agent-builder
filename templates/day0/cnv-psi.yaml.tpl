# cnv-psi.yaml.tpl - the kernel argument psi=1 at install time, for clusters that will run
# OpenShift Virtualization.
#
# A plain manifest, rendered once. Virtualization's virt-platform-autopilot creates these two
# MachineConfigs, with these names and this content, after the operator is installed; the Machine
# Config Operator then reboots every node in turn to add the kernel argument. Shipped at install
# time, the argument is already in the rendered configs, the autopilot takes over the existing
# objects (it adds its platform.kubevirt.io/managed-by label) and nothing is rolled out.
# On two nodes that rollout is the risky kind (see "Two-node ODF" in docs/DAY2.md).
# Leave it out on clusters that will not run Virtualization: it is harmless there, but unexplained.
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  name: 99-openshift-machineconfig-master-psi-karg
  labels:
    machineconfiguration.openshift.io/role: master
spec:
  kernelArguments:
    - psi=1
---
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  name: 99-openshift-machineconfig-worker-psi-karg
  labels:
    machineconfiguration.openshift.io/role: worker
spec:
  kernelArguments:
    - psi=1
