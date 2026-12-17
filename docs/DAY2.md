# Day 2

Two stages:

1. **A local baseline**, applied by this builder from `postinstall/`: what a cluster needs before a
   GitOps controller can take over.
2. **A hand-off** to Argo CD, which syncs everything else from *your* repository.

```sh
make day2             # runs the DAY2 list: nmstate storage registry gitops
```

`DAY2` in `cluster.env` changes the list; every entry is also a target on its own. All targets are
idempotent: re-running after a failure continues.

| Target | Directory | In default `DAY2` |
|---|---|---|
| `nmstate` | `10-nmstate/` | yes |
| `storage` | `20-storage/` | yes (does nothing with `STORAGE=none`) |
| `registry` | `30-registry/` | yes (does nothing without a StorageClass) |
| `virt` | `40-virt/` | no |
| `auth-htpasswd`, `cluster-admins` | `50-auth/` | no |
| `gitops` | `90-gitops/` | yes |

The numbers are the apply order; gaps leave room for your own.

Finish with `make smoke-test`. The operators report Available without using what they manage: a
registry on S3 can be "ready" while every push fails, and a StorageClass exists whether or not the
server behind it accepts writes. The smoke test binds a PVC and writes to it, builds and pushes an
image, and pulls it on every other node, in a namespace it removes again.

### MachineConfigs and reboots

Do not assume a MachineConfig reboots the nodes. The Machine Config Operator decides per change,
and OpenShift 5.0 applies a MachineConfig that only adds or changes files outside its known list
with no reboot ("post config change action: None" in the machine-config-daemon log): the pool goes
Updated within a minute or two and the file is on disk, but anything that reads it only at boot has
not happened. That is the case for `/etc/nmstate/openshift/*.yml` (the balance-slb pivot, handled
by `make slb-pivot`), and for kernel arguments or systemd units only when they are delivered as
plain files. After applying such a MachineConfig, check the effect on a node, not the pool status,
and reboot one node at a time (drain, reboot, verify, uncordon) when it is needed.

## nmstate

Installs the Kubernetes NMState operator and an `NMState` instance. Nothing is configured with it
here; it is the tool for additional node networks (`NodeNetworkConfigurationPolicy`), which belong
in your GitOps repository.

## storage

Selected by `STORAGE`, on the disks listed in `BMnn_DATA_DEVICES` (`/dev/disk/by-id/...`, several
per node separated by spaces).

**Disks must be empty.** If they were used before, look first: `make storage-wipe-check` shows
each listed device with its model, serial, size and what is on it. Then
`make storage-wipe CONFIRM=yes` (through `oc debug`: signatures plus the first and last 32 MiB),
for all nodes or `NODE=<name>`. It refuses once a StorageCluster or LVMCluster exists, always
refuses a mounted disk, and refuses a disk the kernel is using or that carries an LVM, Ceph,
MD RAID or DRBD signature unless you add `FORCE=yes`. Such a disk may be the leftover you want
gone or a disk something else still owns; the check output is how you tell.

### `lvms`

LVM Storage operator in `openshift-lvm-storage`, one `LVMCluster` with a thin pool on the named
devices, StorageClass `lvms-vg1` made default. Volumes are node-local: a pod is tied to the node
its volume is on, and nothing is replicated. Right for single node; acceptable for small clusters
whose workloads replicate themselves.

A device may be a partition: add `spare-partition` to `DAY0_MANIFESTS` and use
`BMnn_DATA_DEVICES=/dev/disk/by-partlabel/spare` to run LVMS on the rest of the boot disk.

### `odf`

For three or more storage nodes. Local Storage operator and a `LocalVolume` turn the named disks
into `localblock` PVs; the ODF operator and a replica-3 `StorageCluster` consume them. The number
of data devices must be a multiple of three, spread over at least three nodes. `ODF_OSD_SIZE` is
the size of the smallest device. Default StorageClass becomes `ocs-storagecluster-ceph-rbd`;
CephFS (`ocs-storagecluster-cephfs`) provides shared volumes.

### `nfs-csi`

[csi-driver-nfs](https://github.com/kubernetes-csi/csi-driver-nfs) v4.13.6 against an NFS export
you already have: `NFS_SERVER` and `NFS_SHARE`. No disks on the nodes are involved, so there is
nothing in `BMnn_DATA_DEVICES` and nothing to wipe. The driver runs in namespace `csi-driver-nfs`
(the upstream manifests, plus the privileged SCC its service accounts need on OpenShift).
StorageClass `nfs-csi` becomes the default, with a `VolumeSnapshotClass` `csi-nfs-snapclass`.

- Each volume is a directory: `<NFS_SHARE>/<NFS_SUBDIR>/<namespace>/<pvc name>`. `NFS_SUBDIR`
  defaults to the cluster name, so several clusters can share one export.
- `NFS_CSI_IMAGE` replaces the driver image. The default is upstream
  `registry.k8s.io/sig-storage/nfsplugin`; Red Hat's build of the same driver is
  `registry.redhat.io/openshift5/ose-csi-driver-nfs-rhel9` (same flags, RHEL base, pulled with the
  cluster pull secret). Pin it by digest: `skopeo inspect docker://<image>:v5.0 | jq -r .Digest`.
  It is an image, not a supported operator.
- The five sidecars can be replaced the same way: `NFS_CSI_PROVISIONER_IMAGE`,
  `NFS_CSI_RESIZER_IMAGE`, `NFS_CSI_SNAPSHOTTER_IMAGE`, `NFS_CSI_LIVENESS_IMAGE`,
  `NFS_CSI_REGISTRAR_IMAGE`. Red Hat's builds are `registry.redhat.io/openshift5/ose-csi-external-provisioner-rhel9`,
  `ose-csi-external-resizer-rhel9`, `ose-csi-external-snapshotter-rhel9`, `ose-csi-livenessprobe-rhel9`
  and `ose-csi-node-driver-registrar-rhel9`; they accept the arguments the manifests pass. With all
  six set nothing is pulled from `registry.k8s.io`, which is what a disconnected cluster needs.
  The v4.13.6 manifests were run on a cluster (OpenShift 5.0.1) with the six Red Hat builds only;
  the upstream default images were not run there.
- `NFS_MOUNT_OPTIONS` defaults to `nfsvers=4.1,hard`. The same options are stored in a Secret the
  driver uses when it deletes a volume.
- `mountPermissions` is `0`: the driver does not chmod; the export's permissions apply. The export
  must let the nodes write as root (`no_root_squash`) or provisioning fails with permission denied.
- The upstream snapshot CRDs and snapshot controller are **not** installed: OpenShift has its own.
- **With `hard` mounts, a pause of the NFS server is a pause of every pod using it.** Reads and
  writes wait instead of failing, on every node at once. Changing the export's access list on the
  server can do that for a minute or two while it applies the change (the node logs
  `nfs: server ... not responding`, then `... OK`). Plan export changes like a short storage outage.
- The provisioner can run on any node and moves when it is rescheduled, so the export must allow
  read-write from every node address, not only from the node where it happened to start.
- StorageClass parameters are immutable. To point at another export, delete the class and re-run.
- The driver images come from `registry.k8s.io`, which the mirror configuration here does not
  include: for a disconnected cluster add them to `additionalImages` and map the registry.
- Volumes are only as available as the NFS server, and there is no replication. Suits labs and
  workloads that keep their own copies; not a replacement for ODF.

### `odf-tnf`

For two-node with fencing. Steps, in the order the script takes them:

1. ODF operator (channel pinned with `ODF_CHANNEL`).
2. StorageClass `localblock` and one static PV per data device. No Local Storage operator.
3. DRBD for the floating Ceph monitor: the script extracts `drbd-setup` from a ConfigMap the
   operator ships, prints its path and checksum, and stops: it is a program from the cluster that
   would run on your workstation. Read it, then re-run `make storage CONFIRM=yes` (or put the
   checksum in `DRBD_SETUP_SHA256` to accept exactly that script from then on). It runs against `ODF_MON_DEVICE`, a partition of equal size on both nodes
   (create it at install time with the `spare-partition` day-0 manifest). The setup installs the
   Kernel Module Management operator, builds the DRBD module in-cluster, and waits for the initial
   synchronisation. **This can take longer than the script's patience on large partitions**; if it
   times out, wait for the sync (`make storage-status`) and run `make storage` again.
4. Node labels, then the `StorageCluster` (two-way replication, flexible scaling, object storage
   off: it is not supported on two nodes).

`make storage-status` shows the StorageCluster, mons and OSDs, and the DRBD state on both nodes.

#### Rebooting nodes on two-node ODF

Two-node ODF has no PodDisruptionBudgets, so nothing stops a drain from evicting the only OSD that
holds current data. While one node reboots, Ceph writes to the other node's OSD alone. Drain that
other node before the first one's OSD has caught up, and placement groups go `down`, RBD volumes
cannot unmap, the pods using them never terminate, and the drain never finishes. Uncordoning does
not help: the Machine Config Operator cordons the node again while its drain is pending.

- Before draining or rebooting a node, wait until every placement group is `active+clean`. Quick
  check: `oc get cephcluster -n openshift-storage -o jsonpath='{.items[0].status.ceph.details}'`
  must show no `PG_`, `OSD_` or `MON_DOWN` entry. `make slb-rollout` waits for this itself.
- The Machine Config Operator does not wait for Ceph. A MachineConfig that reboots nodes (a kernel
  argument, an update) drains one node right after the other came back. Pause the pool
  (`oc patch mcp master --type merge -p '{"spec":{"paused":true}}'`), let the first node finish,
  wait for Ceph as above, then unpause.
- Recovery when it happened: "Two-node ODF: a drain never finishes" in TROUBLESHOOTING.md.

### `none`

Nothing is installed. Bring a CSI driver through GitOps and set `REGISTRY_STORAGE_CLASS`, or
leave the registry removed.

## registry

Puts the internal image registry on a PVC and sets it `Managed`.

Two backends, chosen by `REGISTRY_STORAGE`:

**`pvc`** (default)

- StorageClass: `REGISTRY_STORAGE_CLASS`, else CephFS if ODF is there, else the default class.
- Shared (RWX) volume: two replicas, rolling updates. RWO volume: one replica, `Recreate`.
  RWX is the default for a CephFS or csi-driver-nfs class; otherwise set `REGISTRY_ACCESS_MODE`.
- Switching from `s3`: set `REGISTRY_STORAGE=pvc` and run `make registry` again. It clears the S3
  settings and deletes the key Secret and CA ConfigMap. Images in the bucket are not copied.
- No StorageClass at all: prints a note and changes nothing.

**`s3`**: an existing bucket on an S3-compatible store (a NAS, MinIO, Ceph RGW, AWS).

- `S3_ENDPOINT` and `S3_BUCKET_NAME` in `cluster.env`; `S3_ACCESS_KEY_ID` and
  `S3_SECRET_ACCESS_KEY` in `secrets.env`. The keys go straight into the Secret the registry
  operator reads (`image-registry-private-configuration-user`), not through a rendered file.
- Path-style addressing (`virtualHostedStyle: false`), region `S3_REGION` (default `us-east-1`),
  no server-side encryption: what non-AWS stores expect.
- `S3_CA_FILE`: the CA for an endpoint with a private certificate. It becomes ConfigMap
  `image-registry-s3-bundle` in `openshift-config`.
- Storage is set `Unmanaged`: the operator neither creates nor deletes the bucket.
- **Test with a real push** (`oc new-build ...`) before relying on it. The operator reports
  Available without ever pushing. QNAP QuObjects fails every blob upload with
  `s3aws: SerializationError ... parsing "b'00000001'"`: its reply to the registry's "list the
  parts of this upload" request has a malformed part number.
- `REGISTRY_REPLICAS` (default 2) with rolling updates, since a bucket is shared by nature.
- Needs no StorageClass, so it works with `STORAGE=none` and in any order relative to `storage`.

## virt (optional)

OpenShift Virtualization operator and a default `HyperConverged`. With ODF, waits for the
virtualization-tuned RBD StorageClass and marks it the default for VM disks. Run it after
`storage`. Not in the default list because not every cluster hosts VMs.

**It reboots every node once, some time after it is installed.** Its `virt-platform-autopilot`
creates the MachineConfigs `99-openshift-machineconfig-master-psi-karg` and `...-worker-psi-karg`
(kernel argument `psi=1`), and the Machine Config Operator rolls them out one node at a time. To
avoid that, install the cluster with `cnv-psi` in `DAY0_MANIFESTS`: the same MachineConfigs are then
part of the install, the autopilot adopts them, and nothing changes when Virtualization arrives.
Without it, expect the rollout and, on two-node ODF, follow "Rebooting nodes on two-node ODF" above.

## auth-htpasswd, cluster-admins (optional)

```sh
htpasswd -c -B users.htpasswd alice              # *.htpasswd is gitignored
make auth-htpasswd HTPASSWD_FILE=users.htpasswd
make cluster-admins CLUSTER_ADMIN_USERS="alice"
```

A local identity provider and a `cluster-admins` group bound to `cluster-admin`. The same group is
given Argo CD admin by the `gitops` target. The OAuth patch replaces the list of identity
providers: do not run it on a cluster that already has others. `kubeadmin` is left in place;
remove it yourself once another admin login is proven.

## gitops: the hand-off

1. Installs OpenShift GitOps and waits for the default Argo CD instance.
2. Maps the OpenShift group `cluster-admins` to Argo CD admin.
3. `GITOPS_CLUSTER_ADMIN=yes`: grants the Argo CD application controller `cluster-admin`, which a
   repository that manages operators, MachineConfigs or CRDs needs.
4. `GITOPS_REPO_KEY_FILE`: creates a repository credential (SSH deploy key) for a private repo.
5. `GITOPS_REPO_URL`: creates the root Application `<cluster>-root`, pointing at
   `GITOPS_REPO_PATH` @ `GITOPS_REPO_REVISION`, automated sync with self-heal, **prune off**.

Without `GITOPS_REPO_URL`, Argo CD is installed and nothing else happens.

### What belongs in your repository, not here

Everything after the baseline: more operators, NodeNetworkConfigurationPolicies and VM networks,
`HyperConverged` tuning, identity providers, monitoring and logging configuration, alert routing,
certificates, backup, your applications. A common shape is an "app of apps": the path the root
Application points at contains `Application` or `ApplicationSet` manifests, one per component.

Avoid managing the same object from both sides. If your repository takes over something the
baseline created (the `StorageCluster`, the registry config), stop using the corresponding make
target for that cluster.

## After day 2

- Back up `ocp/auth/`.
- Replace the default ingress and API certificates.
- Configure alert receivers; a cluster that cannot tell you it is unhealthy is not finished.
- Schedule etcd backups.
- `make status` should print no ❗ lines.
