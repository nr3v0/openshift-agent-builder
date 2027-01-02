# Troubleshooting

Ordered the way the flow runs. Most entries were learned the slow way.

## Rendering

**`render: <template>: not set: NAME`**
A variable the template uses is unset or empty. For `H_NAME`, the host block lacks `BMnn_NAME`
for the chosen layout (a bond layout needs `MAC_2`, `slb-vlan` needs `NIC_1`/`NIC_2`).

**Values with strange trailing spaces; `mkdir: cannot create directory '/ocp'`**
A line in `cluster.env` ends in blanks or has a comment after the value. Make keeps that
whitespace. `make validate` points at the lines.

**`TOPOLOGY=x needs ...; the BMnn blocks define ...`**
The declared topology and the roles disagree. Either a block is missing or has the wrong
`BMnn_ROLE`, or `TOPOLOGY` is wrong. See TOPOLOGIES.md.

**`by-id is not accepted as deviceName`**
`rootDeviceHints.deviceName` must be a kernel name. Use `BMnn_ROOT_SERIAL` or `BMnn_ROOT_WWN`.

**A password with `$` or `#` does not work**
It should be in `secrets.env`, which is read literally (no quoting, no escaping needed). In
`cluster.env` Make would have interpreted it.

## Building

**`openshift-install` version does not match `RELEASE_VERSION`**
`make clients`. A stray installer earlier on `PATH` is the usual cause; `bin/` wins inside make.

**`agent create image` complains that install-config.yaml is missing**
Something ran `agent create cluster-manifests` in `ocp/`, which consumes the configs. Run
`make agent-image` again; it restages them.

**The installer rejects `additionalTrustBundle`**
The file is not a PEM certificate (often a DER file or a chain with stray text).

## Booting

**The node boots the ISO but installs an old configuration**
The BMC kept the previous image. Eject, insert, check: `make bmc-media-status`.
`make bmc-boot-iso` does the eject itself. Also check that `ISO_URL` is not served from a cache.

**The image was rebuilt, but the BMC still serves the old one**
Some virtual-media implementations (KVM-over-IP devices and Redfish shims in front of them more
often than server BMCs) download the image once and skip the download when a file of the same name
and size is already stored. A rebuilt agent ISO keeps its name and very often its exact size, so
the insert "succeeds" and the old image boots. Compare checksums before booting: `sha256sum` of the
local ISO against what the device holds. If they differ, unmount and delete the stored image on the
device, then insert again. Publishing under a new file name (`ISO_URL`) for each build avoids it.

**The BMC refuses the one-time boot override**
Some BMCs reject boot settings while the host is in POST. Power the host off, set the override,
power on. Some also reject `BootSourceOverrideMode`; leave `BOOT_MODE` unset.

**Every `make bmc-*` or `make discover` fails with "the BMC's certificate was not accepted"**
BMC certificates are verified by default and a BMC ships with a self-signed one. Set
`BMC_CERT_VERIFICATION=false` in the env file (the same setting the fencing credentials get),
or point `BMC_CA_FILE` at the CA that signed the BMC's certificate.

**`redfish: BMnn_VMEDIA is not set`**
The virtual-media targets need the BMC's virtual CD resource and do not guess it.
`make discover NODE=<name>` prints the line to add.

**ssh to a node fails with `REMOTE HOST IDENTIFICATION HAS CHANGED`**
The node answers with another host key than the one recorded in `ocp/known_hosts`. Expected
after you reinstalled or replaced that one node, or booted it from the discovery ISO:
`make ssh-pin NODE=<name>` forgets the old key. Not expected otherwise: find out what is
answering on that address before you forget anything.

**The BMC cannot mount the image**
From the BMC's point of view: is `ISO_URL` reachable (routing, firewall, name resolution - use an
IP address), is it plain HTTP or a certificate the BMC accepts, does the server support range
requests? `make publish-iso` verifies the URL from the workstation only.

**The node never reaches the network (no ssh, nothing in the rendezvous host's log)**
Wrong MAC, wrong VLAN, LACP not negotiated, or wrong `MACHINE_PREFIX`/`GATEWAY`. Build a debug
ISO with `make iso-password`, boot it, log in as `core` on the console and look:
`ip -br addr`, `nmcli`, `journalctl -u NetworkManager`, `cat /proc/net/bonding/bond0`.

**Other machines on the same switch lose the network for 20 seconds or more while a node boots**
Ethernet flow control. A NIC that is powered but not yet driven (firmware, early boot, a hung OS)
can send pause frames continuously; a switch with flow control enabled honours them, its buffers
fill, and it stops forwarding for unrelated ports too. It looks like a switch or uplink failure
that coincides with a power-on. Disable flow control on the switch ports of the node (all of them,
before the node is first powered on), then repeat the boot while pinging the gateway from another
machine. Small NICs and USB adapters are the usual senders.

**LACP bond never comes up in the installer**
The switch suspends ports that send no LACPDUs. Enable LACP fallback / "no lacp suspend-individual"
on the port-channel, or the node cannot even PXE or reach the rendezvous host.

**The installer picked the wrong disk, or "no eligible disks"**
The serial/WWN does not match what the kernel reports (RAID controllers present virtual disks with
their own identifiers). Check with `lsblk -dno NAME,SERIAL,WWN,SIZE` from the debug ISO.

**A previous installation interferes (old LVM, Ceph or RAID signatures)**
Wipe the disks. From the debug ISO: `wipefs -af /dev/disk/by-id/...` and
`sgdisk --zap-all`. Ceph OSD disks additionally need their first megabytes zeroed
(`scripts/wipe-disk.sh` does all of it).

**The node keeps booting its old system instead of the virtual CD**
The BMC did not set a one-time boot device (a KVM-over-IP box behind a Redfish shim cannot), and
the firmware's boot order has the disk first. `make wipe-root NODE=<name> CONFIRM=yes` on the
running old system clears the disk's boot loader and partition tables and powers the node off;
with nothing to boot on the disk the firmware moves on to the virtual CD at the next start. After
the install the disk is bootable again and comes first, so the CD can stay attached until
`make bmc-media-eject`.

## Installing

**Small pings pass, but image pulls and API calls hang (`TLS handshake timeout`)**
Full-size packets are being dropped somewhere: a switch port or gateway interface at a smaller
MTU, or a NIC that cannot carry a VLAN-tagged full-size frame (seen with USB adapters on the
generic `cdc_ncm` driver). `make mtu-check` from the live ISO shows which node and which peer.
Run it before the last node boots; the install starts by itself once every host has registered.

**`NETDEV WATCHDOG: ... transmit queue 0 timed out` scrolling on the console**
The NIC's transmitter hangs and the driver resets it every few seconds; the API becomes unreliable
and the switch reports port flapping. See "NIC offload quirks" in
[NETWORK-LAYOUTS.md](NETWORK-LAYOUTS.md) (`NIC_TSO_SG_OFF`). `make nic-check` counts them per NIC. Runtime test on one node:
`ethtool -K <nic> tso off sg off`, then watch `journalctl -k | grep -c WATCHDOG`.

**A node drops off the network the moment an extra NIC is cabled**
NetworkManager activates "Wired connection 1" on any NIC without a profile: it takes a DHCP lease
and adds a second default route, and replies leave by the wrong interface. On the node:
`nmcli device disconnect <nic>; nmcli device set <nic> managed no` (until the next reboot). Give
every cabled NIC a profile, as a bond member or with addressing disabled, before it has link:
`NIC_UNUSED` (or `BMnn_NIC_UNUSED`) in `cluster.env` does that at install time.

**Login banner "MISPLACED FIRSTBOOT NETWORK CONFIGURATION DETECTED"**
Harmless. The installer in the agent ISO handed the network configuration to the first boot the
older way (`/boot/coreos-firstboot-network`); the installed RHCOS applied it and left the notice.
Remove `/etc/motd.d/coreos-warn-misplaced-network.motd` to silence it.

**Where to look**
`make agent-logs` follows the installer services on the rendezvous host. On any node:
`ssh core@<node>` then `journalctl -u agent`, `sudo crictl ps`. Once the API is up: `make status`.

**Hosts register but validation fails**
The agent UI/log lists the reason per host: NTP not synchronised (check `NTP_SERVERS`
reachability), DNS not resolving `api-int`, addresses not in `MACHINE_NETWORK_CIDR`, MTU
mismatch between hosts (a jumbo ping fails), duplicate hostname.

**`wait-for bootstrap-complete` times out**
Almost always DNS (`make dns-check`), time, or a VIP that is already in use on the network
(`arping` it before installing).

**Nodes stay `NotReady` after install-complete, or a node added later never joins**
Pending certificate requests: `make csr`. It approves the kubelet requests of the hosts in the
env file and lists anything else that is pending; if a node's name differs from its
`BMnn_HOSTNAME`, approve that one by hand (`oc adm certificate approve <name>`).

**`wait-for install-complete` times out with operators still progressing**
Often just slow hardware. `make status` and wait; the command can be re-run and resumes.

**`oc` talks to the wrong cluster / "certificate signed by unknown authority"**
Inside make, `KUBECONFIG` is this clone's. In your own shell:
`export KUBECONFIG=$PWD/ocp/auth/kubeconfig`.

## Two-node with fencing

**Fencing devices not created / `pcs stonith status` empty**
The credentials or address in the install config were wrong. Compare `BMnn_BMC_ADDRESS` with the
BMC's actual Redfish system path (`make bmc-status` proves address and credentials from the
workstation), and confirm the node can reach the *peer's* BMC:
`make ssh NODE=node1` then `curl -sk https://<peer bmc>/redfish/v1/`.

**`pcs` commands fail with a permission or "haclient" error right after boot**
Pacemaker is still starting. Retry after a minute.

**`fencing-test` fails: the node logged `Power key pressed` before it went down**
The BMC carries out power-off as a press of the power button, so the fenced node begins a clean
shutdown before power is cut, about four seconds on the hardware where this was seen. Look for a
BMC firmware update or a setting for the power button or power-off behaviour, then repeat the test.
By hand: `journalctl -b -1 | grep 'Power key pressed'` on the fenced node.

**`fencing-test` powers the node off and it does not come back**
Check the BMC's power-restore policy and that the stonith action is reboot, then power it on:
`make bmc-on NODE=...`. Find the cause before going to production.

**After a power outage neither node starts etcd**
Start the node that went down last first and give Pacemaker time. `make tnf-status` works over
ssh without the API.

**A recovered node shows as etcd learner**
Normal; it is promoted when caught up.

## balance-slb

**After the pivot a node has no network**
Console in. `ovs-vsctl show`, `nmcli con`, `journalctl -u nmstate-configuration` (the service
that applies `/etc/nmstate/openshift/*.yml`). Usual causes: a NIC name that does not exist, or the
wrong VLAN. With `SLB_PIVOT=day2` only the first node is affected; fix the env file, delete the
MachineConfig (`oc delete mc 10-br-ex-master`), and the node is reverted on its next reboot.

**`make slb-pivot` finished, the pool is Updated, and the nodes still run `bond0`**
The MachineConfig only places `/etc/nmstate/openshift/<host>.yml`; it is applied at boot, and
OpenShift 5.0 does not reboot for it (machine-config-daemon log: "post config change action: None").
`make slb-rollout CONFIRM=yes` reboots the nodes that have not applied it, one at a time.

**A node rebooted into the pivot and is NotReady with no `br-ex` at all**
`journalctl -b -u nmstate` on the node shows `VerificationError ... desire ..., current 'null'` and
"Rollbacked to checkpoint": nmstate applied the state, could not read one setting back, and undid
everything; `ovs-configuration` does not build the default `br-ex` once a per-node file exists.
Seen with an `ethtool` feature the driver does not allow to be changed. The Machine Config
Operator will not roll a corrected MachineConfig while that node is NotReady, so: fix the env
file, `make slb-machineconfig`, copy the node's corrected state out of the rendered MachineConfig
and `nmstatectl apply` it on the node; once the node is Ready, `oc apply -f tmp/<cluster>/slb/`
and reboot the node once more to prove it applies at boot.

**A bond member dropped out after a NIC was moved to another USB port or slot**
Its kernel name changed (`enp0s20f0u5` became `enp0s20f0u2`, say). `make node-check` shows the
name the NIC has now. Either correct `BMnn_NIC_x`, or set `SLB_MEMBER_MATCH=mac` so that the name
no longer matters; then `make slb-machineconfig` and apply. On the node, `nmcli con` shows the
moved NIC on a `Wired connection N` profile with a DHCP address until the corrected state is applied.

**Bond is up but one member is not a physical NIC**
`make slb-check` reports it. `BMnn_NIC_x` is misspelled; OVS created an internal port instead.
Correct the name, re-render, re-apply.

**Intermittent packet loss to some destinations**
The switch ports are in a port-channel. They must be independent.

**Switch log full of MAC-flap messages**
Expected with balance-slb. Make sure the switch does not err-disable the ports because of it.

## Storage

**StorageCluster stays `Progressing`, no OSD pods**
Nodes not labelled `cluster.ocs.openshift.io/openshift-storage` (the script labels them; a
hand-applied StorageCluster does not), or the disks are not empty (`make storage-wipe-check` shows what is on them; `make storage-wipe` needs the
StorageCluster deleted first, and `FORCE=yes` for old Ceph or LVM signatures), or `ODF_OSD_SIZE` is larger than the devices.

**Fewer `localblock` PVs than disks**
A device path is wrong or the disk has a filesystem signature. Check the diskmaker pods in
`openshift-local-storage`.

**Two-node ODF: `drbd-setup` times out**
The initial DRBD synchronisation of a large partition outlasts the wait. Watch
`make storage-status` until both sides are `UpToDate`, then `make storage` again.

**Two-node ODF: the DRBD module build fails to push its image**
The build pushes to the internal registry, which the setup puts on `emptyDir`. If you had already
moved the registry to a PVC that is not yet usable, the push fails. Run `storage` before `registry`.

**Two-node ODF: a drain never finishes; Ceph shows placement groups `down`**
A node was drained while its OSD held the only current copy of some data (the other node had just
rebooted). Volumes cannot unmap, so pods stay Terminating. What worked: pause the pool
(`oc patch mcp master --type merge -p '{"spec":{"paused":true}}'`), then let the drained node's OSD
and monitor run on the cordoned node by adding a toleration for
`node.kubernetes.io/unschedulable` (effect `NoSchedule`) to the `rook-ceph-osd-<n>` and
`rook-ceph-mon-<x>` Deployments that belong to it. The placement groups went active in about two
minutes, the volumes unmapped and the drain finished. Rook removes the tolerations again by itself.
Unpause the pool once Ceph is healthy. Prevention: "Rebooting nodes on two-node ODF" in DAY2.md.

**LVMCluster not Ready: device not found or in use**
The by-id path belongs to another node (fine with several nodes, the script uses optional paths)
or the disk has old signatures. `oc get lvmvolumegroupnodestatus -n openshift-lvm-storage -o yaml`
names the device and the reason.

**Registry pod Pending after `make registry`**
The PVC is unbound: with a `WaitForFirstConsumer` class that is normal until the pod schedules;
otherwise the StorageClass cannot provide the requested access mode. Set `REGISTRY_ACCESS_MODE`.

**Registry on S3 is Available but every push fails**
`oc logs deploy/image-registry -n openshift-image-registry | grep s3aws`. With
`SerializationError: failed to decode REST XML response` the S3 service is not compatible enough
for multipart uploads (seen with QNAP QuObjects). Use another S3 service, or `REGISTRY_STORAGE=pvc`.

**PVCs on `nfs-csi` stay Pending: `failed to make subdirectory ... read-only file system`**
The NFS server exports the share read-only to the node network. A mount succeeds and lists the
share, so test with `mkdir` on a node. Allow read-write for the machine network on the server.

## Working on a node

**ssh to a node hangs or ends with `Connection reset by peer`, ping works**
The path drops full-size packets: the nodes are at a larger MTU than a switch in between passes
(`make mtu-check` shows it). The default ssh key exchange is a post-quantum hybrid whose reply
does not fit in one standard packet, so the login never completes, and after a few stalled
attempts sshd on the node refuses the client for some minutes (`PerSourcePenalties`). A small key
exchange gets through, as long as the command's output stays small:

```sh
make node-check NODE_SSH_OPTS="-o KexAlgorithms=curve25519-sha256 -o HostKeyAlgorithms=ssh-ed25519"
```

Then fix the MTU. `make node-check` also prints the switch port each NIC reports over LLDP: when
NICs of several hosts report the same port, the switch you see is not the one the nodes are
plugged into, and the one in between is the place to look.

**Testing on a node changes what monitoring sees.** Tests that run tools on a node, not in a pod,
leave traces the cluster notices:
- `podman run` without `--network=host` creates a `cni-podman0` bridge at MTU 1500. ODF's
  `ODFNodeMTULessThan9000` alert counts it. Use `--network=host`, and remove a leftover bridge with
  `ip link delete cni-podman0`.
- Prefer `oc debug node/<name>` (a pod, cleaned up when you exit) over ssh plus podman, and remove
  test images and files afterwards: `/var` is also where the kubelet keeps images.

## Day 2 in general

**`no matches for kind ...` when applying an instance**
The operator's CRD is not there yet. The targets wait for it; if you apply by hand, wait for the
ClusterServiceVersion to reach `Succeeded`.

**An operator Subscription has no InstallPlan / "constraints not satisfiable"**
Two OperatorGroups in the namespace, a package name that does not exist in this release's
catalog, or (disconnected) a dependency missing from the mirror.
`oc get subscription,installplan,csv -n <namespace>` and the Subscription's status conditions.

**A MachineConfig change is "stuck"**
`oc get mcp`; a degraded pool names the node, and
`oc logs -n openshift-machine-config-operator -l k8s-app=machine-config-daemon --field-selector spec.nodeName=<node>`
names the reason. On two-node and single-node clusters check that a pod disruption budget is not
blocking the drain.

**Argo CD cannot create cluster-scoped resources**
`GITOPS_CLUSTER_ADMIN=yes` and `make gitops` again.

**Argo CD login does not show admin rights**
Group membership is read at login. `make cluster-admins`, then log out of Argo CD and in again.
