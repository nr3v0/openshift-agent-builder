# Assumptions

What the builder takes for granted. If one of these is not true for you, expect to adapt.

## About the target

- **OpenShift 5.0, agent-based installer, bare metal** (or virtual machines that look like bare
  metal). `agent-config.yaml` is `v1beta1`. Field names used for the arbiter pool, fencing
  credentials, `imageDigestSources` and the customised `br-ex` were checked against the 5.0
  documentation.
- **x86_64 nodes.** `ARCHITECTURE=arm64` is plumbed through (client download, ISO name, install
  config) but has not been exercised.
- **IPv4 single-stack.** IPv6 is switched off on node interfaces. Dual-stack would need a second
  set of network variables, VIP pairs and address blocks in every host layout; it is future work.
- **One machine network, unless you run the load balancer.** By default all nodes and both VIPs are
  in `MACHINE_NETWORK_CIDR` with one gateway: platform `baremetal` with its own load balancer needs
  the VIPs and the control-plane nodes in one layer-2 segment. With `LOAD_BALANCER=UserManaged`
  (or `PLATFORM=none`) nodes may be in different routed networks, each with its own VLAN, gateway
  and resolver (`BMnn_VLAN`, `BMnn_GATEWAY`, `BMnn_NAMESERVERS`); see "Nodes in different networks"
  in [NETWORK-LAYOUTS.md](NETWORK-LAYOUTS.md). Rendered, validated by the installer and built into
  an ISO; not installed from here yet ([TODO.md](../TODO.md) T22).
- **At most two uplinks per node are described** for the install. More NICs, storage networks and
  VM bridges are day-2 work (NMState).
- **Up to 32 hosts**, `BM01` to `BM32`. The limit is `MAX_HOSTS` in `defaults.mk`.
- **The install disk is identifiable** by serial or WWN and is the same partition layout for all
  nodes of a role when day-0 partition manifests are used.

## About your site

- **DNS exists first**: `api`, `api-int`, `*.apps`, and forward plus reverse records for nodes.
  Nodes take their hostname from `agent-config.yaml`, but several components still do reverse
  lookups.
- **NTP is reachable from the nodes** at first boot.
- **The workstation can reach the node network** (ssh to nodes for `agent-logs`, `tnf-status`;
  the API for everything after install) and, for `bmc-*` targets, the BMC network.
- **BMCs speak Redfish** and can fetch an ISO over HTTP(S) from a URL (`ISO_URL`). All BMCs of a
  cluster share one username and password (`BMC_USER`/`BMC_PASS`).
- **For two-node with fencing, each node can reach the *other* node's BMC** from the machine
  network. The workstation reaching the BMCs proves nothing about that.
- **Connected installs reach `quay.io` and `registry.redhat.io`** directly. A proxy is not
  templated; add it with `INSTALL_CONFIG_PATCH` (a YAML file merged into the install config).
- **Disconnected installs have a registry already running** with a CA you can provide. Installing
  the mirror registry itself is out of scope.

## About the workstation

- Linux, GNU Make 4+, bash 4.4+, GNU coreutils and gettext, curl 7.76 or later (what RHEL 9
  ships). macOS will need GNU tools at least.
- `yq` is mikefarah/yq v4 (the Python `yq` has a different language; `make validate` checks).
- The clone lives on a filesystem with normal permissions (`tmp/` is made mode 700).

## What has and has not been tested

Verified while building this repository, without hardware:

- every example env file, once its `CHANGEME` placeholders are filled in, renders, passes
  `check-config`, and is accepted by `openshift-install agent create cluster-manifests` from
  release 5.0.1. As shipped, four of the five stop at `check-config` on those placeholders, which
  is what they are for;
- every host network layout passes `nmstatectl gc`; the balance-slb state does too;
- every day-0 Butane template transpiles with `butane --strict`;
- every `postinstall/` kustomization builds; the templated resources render;
- broken env files fail with a message naming the problem (unset variable, wrong host count for
  the topology, by-id as `deviceName`, MTU too large, duplicate address, leftover placeholder,
  rendezvous address not a master, mirror missing from the pull secret);
- `make clients` downloads the 5.0 tools.

Run from this repository on real hardware (a Dell 14G with iDRAC 9 and an HPE ProLiant Gen10 with
iLO 5, each with two 10 Gb ports in an LACP port-channel carrying a tagged machine VLAN at MTU 9000):

- `make discover`: MAC addresses, drives and the virtual CD on both, with the gaps listed in
  DISCOVERY.md ("Seen on real hardware");
- `make discover-live`, all four steps through the BMC: ISO build and publish, virtual-media boot,
  static network by MAC on `bond-lacp-vlan`, collection, eject and power-off. LLDP neighbours,
  LACP partner (existing bond and the temporary probe bond on idle ports), tagged VLANs seen, and
  the LACP / VLAN / gateway / MTU / DNS / time checks all reported correctly. About 5 to 8 minutes
  per machine, most of it POST;
- not covered by that run: other layouts, a switch without LACP, LLDP VLAN lists (that switch
  sends none), `PROBE_VLANS`, IPMI, and BMCs other than those two. Expect to adjust `BMnn_VMEDIA`,
  and possibly `BOOT_MODE`. Those cases were run only against a KVM guest with a simulated switch
  and a mock Redfish service.

A full install from a clone of this repository: a three-node compact cluster on OpenShift 5.0.1,
small machines with one onboard and one USB network port each, machine VLAN tagged, MTU 9000:

- ISO build and publish, boot from the published ISO as virtual media on a KVM-over-IP device
  (boot entry picked by hand, not by `make bmc-boot-iso`), `make wait` to install-complete, on the `slb-vlan` layout with `NIC_TSO_SG_OFF` set for one port;
- the balance-slb pivot as a day-2 MachineConfig (`make slb-pivot`, rolling reboot of all three
  nodes), then `make nic-check` and `make slb-check`;
- `make day2` with `STORAGE=nfs-csi` (the vendored driver with the Red Hat images) and the registry
  on an RWX volume from it; `make smoke-test` (volume write and read, registry push and pull);
- `make dns-check` with a load balancer in front of the VIPs and node names in another domain.

Redfish power and virtual media on Dell iDRAC 9 and HPE iLO 5 were exercised from this repository
by the discovery runs above (insert, boot once from the virtual CD, eject, power off), not by an
install.

Carried over from clusters built with the predecessors of this builder, but **not re-run from this
repository**:

- ISO boot and a full install for single-node and two-node with fencing;
- the two-node ODF flow (static PVs, DRBD, StorageCluster), LVMS.

Not tested at all, written from the documentation:

- two-node with arbiter beyond config validation;
- `SLB_PIVOT=day0` (documented as an install-time manifest, not tried here);
- `NIC_UNUSED`, and `NIC_TSO_SG_OFF` at MTU 1500;
- in `make slb-rollout`: resuming after an interruption (uncordoning a node left cordoned), and
  stopping on a failed drain. The plain reboot path ran on the compact cluster above, before those
  two were added;
- the virtual-media targets after their rework onto one Redfish transport: the read-only ones
  (`bmc-status`, `bmc-media-status`, `inventory`, `cpus`) ran against iDRAC 9 and iLO 5, the ones
  that act (`bmc-boot-iso`, insert, eject, power) did not;
- `make storage-wipe` with its new in-use checks, and `make csr`, against a cluster;
- the `cnv-psi` day-0 manifest through an install (its two objects match, field for field, the ones
  Virtualization 5.0 created on a 5.0.4 cluster);
- the Ceph wait in `make slb-rollout` during a real rollout (the check itself ran read-only against a
  5.0.4 cluster with ODF); `make fencing-test`'s power-button check against a BMC (fake ssh only);
- `NIC_UNUSED` interfaces at `MACHINE_MTU` on a node (the rendered config passes `nmstatectl gc`);
- `REGISTRY_STORAGE=s3` against a store that accepts registry pushes;
- `STORAGE=odf` through this script (Local Storage `LocalVolume` then StorageCluster);
- PXE boot end to end; `make iso-password` against a 5.0 ISO;
- `make mirror` / `make mirror-apply` against a real registry; the operator list in
  `templates/mirror/imageset-config.yaml.tpl` comes from a 4.x mirror and package names may have
  changed in 5.0;

Treat the first install from a fresh clone as the test it is: `make validate-manifests`, read the
rendered configs, and keep a console on the first node.
