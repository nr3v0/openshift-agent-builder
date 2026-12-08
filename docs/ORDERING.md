# Ordering: why each step comes before the next

Most install failures seen with this workflow were not wrong values; they were right steps in the
wrong order. This document walks the flow and gives the reason for each position.

## Before anything is built

1. **`make clients` before everything.** `openshift-install` embeds the release it installs. The
   binary on your `PATH` from last quarter builds last quarter's cluster. `bin/` comes first on the
   Makefile's `PATH`, and `make validate` compares the installer's version with `RELEASE_VERSION`.

2. **`make validate` and `make dns-check` before rendering.** They cost seconds and catch what
   otherwise fails late: the agent installer does not need DNS to *start*, it needs it when the
   control plane tries to find `api-int`, half an hour in.

3. **Disk identity before the env file is finished.** `rootDeviceHints` want a serial number or
   WWN. Collect them (`make discover`, or `lsblk` from a live boot) before the first build, or
   you will build twice.

## Rendering and building

4. **Render, then check, then let the installer validate** (`make validate-manifests`). Cheapest
   check first; each one explains the failure better than the one after it would.

5. **Move `ocp/` aside before staging new configs.** `ocp/` holds the installer's state file and,
   after an install, the only copy of the kubeconfig. Building into a used directory mixes two
   installs; deleting it loses credentials. So it is renamed to `ocp-<timestamp>/`.

6. **Install-time manifests go into `ocp/openshift/` directly; `agent create cluster-manifests`
   is not run in the build.** That command *consumes* `install-config.yaml` and `agent-config.yaml`
   (it deletes them after converting). Run it first and `agent create image` has lost its input.
   The installer picks up extra manifests from `openshift/` without that step.
   (`make validate-manifests` does run it, in a scratch copy, for its validation.)

7. **Decide day-0 manifests before the build, because some things exist only at day 0:**
   - *Partitions on the boot disk* (`var-partition`, `spare-partition`). Ignition creates them
     before the root filesystem grows to fill the disk. Afterwards there is no free space to carve.
   - *Chrony.* Nodes with a wrong clock fail certificate validation during bootstrap; time has to
     be right from first boot, not fixed later. A MachineConfig applied later also costs a reboot
     of every node.
   - *Cluster network MTU.* Changing it on a running cluster is a staged migration with reboots.
   - *Workload partitioning* (`CPU_PARTITIONING_MODE`). Cannot be enabled after installation.
   - *The balance-slb bridge*, optionally (`SLB_PIVOT=day0`); see NETWORK-LAYOUTS.md.

8. **Always rebuild the ISO.** The configuration is baked into it. There is no way to tell from
   the outside which `cluster.env` an ISO was built from.

## Booting

9. **Publish, verify the URL, then tell the BMC.** `make publish-iso` copies to a temporary name
   and renames, then compares the size the URL serves with the file. A BMC handed a half-copied or
   cached file boots it without complaint. The ISO holds the pull secret, so it is published late
   and `make wait` removes it again after install-complete.

10. **Eject before insert.** A BMC that already has an image attached refuses the new one, often
    without an error. The host then boots the *old* ISO, with the old configuration, and installs
    it. `make bmc-boot-iso` ejects first.

11. **One-time boot override, not a boot order change.** After the installer writes the disk and
    reboots, the node must come up from disk. A permanent CD-first order reinstalls in a loop.

12. **Boot all nodes close together; rendezvous node no later than the rest.** The others retry
    until the rendezvous host answers, but the install only starts when every expected host has
    registered.

## Waiting

13. **`wait-for bootstrap-complete`, then `install-complete`.** Two phases, two commands; the
    first failing tells you the problem is on the nodes (`make agent-logs`), the second that it is
    in the cluster (`make status`).

14. **CSRs only if nodes stay `NotReady`.** They are approved automatically during a normal
    install. `make csr` approves twice with a pause, because a node's serving certificate request
    appears only after its client request has been approved. It approves requests for the hosts
    of the env file only and lists any other.

15. **Eject the virtual media once nodes run from disk**, so a later reboot with a confused boot
    order cannot reinstall.

16. **Two-node with fencing: check and test fencing before anything else.**
    `make tnf-status fencing-status`, then `make fencing-test NODE=... CONFIRM=yes` for each node.
    Fencing that has never fired is a hypothesis. Find out now, with no workload, whether the BMC
    credentials and addresses work from *inside* the cluster.

## Day 2

The `DAY2` default is `nmstate storage registry gitops`. The order is a dependency chain:

17. **NMState first.** Additional node networks (storage VLANs, VM bridges) are declared through
    it, and storage may want them.

18. **Storage before the registry.** A bare-metal install leaves the image registry `Removed`
    because it has nowhere to store images. It can only be turned on once a StorageClass exists.

19. **Within storage:**
    - *Wipe before first use, never after.* ODF and LVMS both refuse or misbehave on disks with
      old signatures. `make storage-wipe` refuses to run once a StorageCluster or LVMCluster exists.
    - *Label nodes before creating a StorageCluster from YAML.* The console wizard labels the
      storage nodes for you; applying YAML does not, and an unlabelled cluster sits in
      `Progressing` with no pods and no error.
    - *Local volumes before the StorageCluster.* It claims PVs of class `localblock`; they have to
      exist first.
    - *Two-node ODF: operator, PVs, DRBD, then the StorageCluster.* The floating monitor needs the
      DRBD device. The DRBD setup builds a kernel module in-cluster and pushes it to the internal
      registry, which it therefore switches to `emptyDir` temporarily. That is why, on this path,
      the registry is touched during `storage` and moved to its permanent volume by `registry`
      afterwards. Do not "fix" the emptyDir registry in between.

20. **Registry after storage, on RWX if there is any.** With CephFS it runs two replicas with
    rolling updates; on an RWO volume one replica with `Recreate`, because a rolling update would
    wait forever for a volume the old pod still holds.

21. **Virtualization after storage** (not in the default list; `make virt`). VM disks need a
    default StorageClass, and ODF creates its virtualization-tuned class only once it sees the
    virtualization operator, so the target waits for that class and marks it default for VMs.

22. **GitOps last.** Argo CD starts syncing the moment its root Application exists. Whatever your
    repository deploys will ask for storage, networks and a registry; they should be there. It is
    also the hand-off: after this step, changes belong in the repository, not in this builder.

## MachineConfigs after install

23. **Batch them, and expect a rolling reboot per batch.** Every MachineConfig change drains and
    reboots each node of the pool in turn. Three changes applied separately are three rolling
    reboots. If a change is known to need no reboot (a config file some service re-reads), declare
    that in a node disruption policy *before* applying the MachineConfig; the policy is consulted
    at apply time.

24. **Two-node clusters: one node at a time, and wait.** With two control-plane nodes there is no
    quorum to spare. Let a node come fully back (`make tnf-status`, and storage resynchronised if
    you run ODF) before anything touches the other. Shut down for maintenance in the reverse order
    you intend to start, and start the node that was stopped last first.
