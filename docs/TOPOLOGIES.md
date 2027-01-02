# Topologies

`TOPOLOGY` in `cluster.env` declares what you are building; without it the cluster is `standard`.
The roles in the `BMnn` blocks must agree with it; `make configs` stops if they do not.

| `TOPOLOGY` | masters | arbiter | workers | platform | VIPs | Survives |
|---|---|---|---|---|---|---|
| `sno` | 1 | 0 | 0 | `none` | no | nothing; it is one machine |
| `tnf` | 2 | 0 | 0 | `baremetal` | yes | one node, by power-fencing the other |
| `tna` | 2 | 1 | 0 | `baremetal` | yes | one node, with the arbiter keeping quorum |
| `compact` | 3 | 0 | 0 or 1 | `baremetal` | yes | one node |
| `standard` | 3 to 5 | 0 | 2 or more | `baremetal` | yes | one control-plane node (two with five), plus workers |

`PLATFORM=none` may be set for `tna`, `compact` and `standard`: no VIPs are configured and you provide an
external load balancer for the API and ingress. `LOAD_BALANCER=UserManaged` does the same while keeping
platform `baremetal`; it is what nodes in different networks need (docs/NETWORK-LAYOUTS.md).

## sno: single-node OpenShift

- `platform: none`; the node's own address serves API and ingress. Point `api`, `api-int` and
  `*.apps` at it. `VIP_API`/`VIP_INGRESS` are not used.
- `AGENT_RENDEZVOUS_IP` is the node's address.
- Updates and MachineConfig changes mean downtime; there is no second node to drain to.
- Storage: `lvms` on a second disk, or on a `spare-partition` of the boot disk.

## tnf: two-node with fencing

Two control-plane nodes, no third machine. etcd runs under Pacemaker on the nodes. When the nodes
lose sight of each other, the survivor must be *certain* the peer is down before continuing alone,
so it powers the peer off through its BMC (fencing, STONITH). No fencing, no cluster.

Required beyond the common settings:

- `BMnn_BMC_ADDRESS` on both nodes, in the form the installer wants:
  `redfish+https://<bmc>/redfish/v1/Systems/<id>`.
- `BMC_USER` and `BMC_PASS` in `secrets.env`. They are written into the install config
  (`controlPlane.fencing.credentials`) and from there into the cluster. Use a BMC account with
  power-control rights, and expect to rotate it like any other credential the cluster holds.
- `BMC_CERT_VERIFICATION=false` unless the BMCs carry certificates the nodes trust. The same
  setting decides whether the workstation's `make bmc-*` and `make discover` verify them.
- **Each node must reach the other node's BMC** over the network. Verify from a node, not from the
  workstation.

After install, before any workload:

```sh
make tnf-status                               # nodes, etcd operator, pcs status
make fencing-status                           # stonith devices (password masked)
make fencing-test NODE=node2 CONFIRM=yes      # node1 power-cycles node2. Then the other way round.
```

`fencing-test` passes only if the fenced node went down hard. Some BMCs carry out a Redfish
`ForceOff` as a press of the power button: the node logs `Power key pressed` and starts a clean
shutdown in the seconds before power is cut, so a node that should have stopped keeps running.
Fix that on the BMC before relying on fencing.

Operating rules that differ from larger clusters:

- One node down means no redundancy. Do maintenance one node at a time and wait for full recovery
  (Pacemaker shows both nodes online, etcd has two voting members, and with `odf-tnf` every Ceph
  placement group `active+clean`) before touching the other. See "Rebooting nodes on two-node ODF"
  in DAY2.md, and add `cnv-psi` to `DAY0_MANIFESTS` if the cluster will run Virtualization.
- After a full shutdown, start the node that was shut down **last** first; it has the newest etcd
  data.
- A node that was fenced rejoins as a learner and is promoted when caught up. Give it minutes.
- Storage is `odf-tnf` (Ceph with two-way replication and a DRBD-backed floating monitor) or
  `lvms` per node without replication.

## tna: two-node with arbiter

Two full control-plane nodes plus a small **arbiter** node that runs etcd and a minimal set of
control-plane components, and no workloads. Quorum is ordinary three-member etcd; no fencing.

- Give the arbiter block `BMnn_ROLE=arbiter`. It can use a different network layout from the
  masters (`BMnn_NET_LAYOUT=single-static` in the example: the masters are bonded, the arbiter has
  one NIC).
- The arbiter may be much smaller than the masters, but it needs a real disk with etcd-grade
  latency and must sit in the same machine network.
- The install config gets an `arbiter` machine pool with one replica.
- Choose `tna` over `tnf` when a third small machine is cheaper than depending on BMC fencing;
  choose `tnf` when there are truly only two machines.

## compact: three nodes

Three control-plane nodes that also run workloads. The straightforward highly available cluster.
Zero or one worker blocks are accepted (more workers means you want `standard`).
Storage: `odf` with a data disk in each node, or `lvms`.

## standard: control plane plus workers

Three to five control-plane nodes (`BMnn_ROLE` unset or `master`) and two or more workers
(`BMnn_ROLE=worker`). Day-0 Butane manifests are rendered once per role present, so masters and
workers each get their chrony and partition MachineConfigs; `spare-partition` applies to masters
only.

## Rules common to all multi-node topologies

- `AGENT_RENDEZVOUS_IP` must be the address of a **master**. An arbiter or worker cannot host the
  install service.
- `VIP_API` and `VIP_INGRESS`: two unused addresses in the machine network, outside any DHCP
  range, with `api`/`api-int` and `*.apps` pointing at them.
- With a load balancer in front of the cluster, DNS points at the balancer instead. Keep the
  VIPs (the cluster still needs them) and set `DNS_API_IP` and `DNS_INGRESS_IP` to the balancer's
  addresses, so `make dns-check` compares against what you intend. `api-int` may resolve to
  either the balancer or `VIP_API`.
- Hostnames, MACs and addresses must be unique; `check-config` verifies.
