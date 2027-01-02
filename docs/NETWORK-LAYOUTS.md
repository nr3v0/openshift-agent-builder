# Network layouts

`NET_LAYOUT` chooses how a node's uplinks are configured, both for the installer environment and
for the installed node. It selects one file in `templates/hosts/`. Set it globally and override per
host with `BMnn_NET_LAYOUT` where a node differs.

| `NET_LAYOUT` | NICs | Switch ports | Needs |
|---|---|---|---|
| `single-static` | 1 | access port | `MAC_1`, `IP` |
| `single-static-vlan` | 1 | trunk, tagged | `MAC_1`, `IP`, `MACHINE_VLAN` |
| `single-dhcp` | 1 | access port | `MAC_1`, a DHCP reservation |
| `bond` | 2 | per `BOND_MODE`; untagged | `MAC_1`, `MAC_2`, `IP`, `BOND_MODE` |
| `bond-lacp-vlan` | 2 | LACP port-channel (MLAG across two switches), tagged | `MAC_1`, `MAC_2`, `IP`, `MACHINE_VLAN` |
| `slb-vlan` | 2 | **independent** trunk ports, no LAG; tagged | `MAC_1`, `MAC_2`, `NIC_1`, `NIC_2`, `IP`, `MACHINE_VLAN` |

Common to all static layouts: `MACHINE_PREFIX`, `GATEWAY`, `NAMESERVERS`, `MACHINE_MTU`.

## How a host is matched

The installer identifies a machine by the MAC addresses in its `interfaces` list and names the
NICs as written there for the duration of the network config. `BMnn_NIC_1/2` (default `eno1`,
`eno2`) are therefore labels for most layouts and need not match the kernel's names. The exception
is `slb-vlan`, below.

## Choosing

- **One NIC, or a lab:** `single-static`.
- **Two NICs, switch team will configure LACP:** `bond-lacp-vlan`. Best throughput and fastest
  failover, at the price of matching switch configuration (and LACP fallback or "no suspend
  individual" if you PXE boot).
- **Two NICs, no switch-side configuration at all:** `bond` with `BOND_MODE=active-backup`. One
  link carries traffic.
- **Two NICs, no switch-side LAG, but you want both links used, typically for virtual machines:**
  `slb-vlan`.
- **DHCP:** only with reservations, and preferably not for control-plane nodes.

## MTU

`MACHINE_MTU` is set on the physical NICs, the bond and the VLAN interface. The pod network
(Geneve overlay) needs 100 bytes of headroom:

```
CLUSTER_NETWORK_MTU <= MACHINE_MTU - 100        9000 -> 8900,  1500 -> 1400
```

With `MACHINE_MTU=1500` leave `CLUSTER_NETWORK_MTU` unset; the default is right. With jumbo frames
set both and add `cluster-network-mtu` to `DAY0_MANIFESTS`. `check-config` enforces the
arithmetic; it cannot verify your switches. Test the path (`ping -M do -s 8972 <peer>`) from a
live system before trusting 9000.

## slb-vlan: OVS balance-slb

### What it is

Source-load-balancing in Open vSwitch: each source MAC and VLAN is hashed to one of the two
uplinks and periodically rebalanced by load. Both links carry traffic and either can fail, and the
switches need **no** LAG, LACP or MLAG configuration, just two ordinary trunk ports. It suits
nodes that host many virtual machines, since every VM is a source MAC to spread.

It is a mode of an **OVS bond**, not of the kernel bonding driver. That has a consequence for
installation: the installer environment has no OVS bridge to put it on. Hence two stages.

### Stage 1: install on an active-backup bond

`templates/hosts/slb-vlan.yaml.tpl` configures a kernel bond in `active-backup` mode with the
machine VLAN on top. active-backup also needs no switch configuration, so the same switch ports
work for both stages.

### Stage 2: pivot br-ex to the OVS bond

`scripts/gen-slb-machineconfig.sh` renders `templates/nmstate-balance-slb.yml.tpl` for every
`slb-vlan` host and packs the results into one MachineConfig per role, placing each as
`/etc/nmstate/openshift/<short hostname>.yml`. A node that finds its file there applies it at boot
before OVN-Kubernetes sets up `br-ex` (the documented "customised br-ex" mechanism). The result:

```
br-ex (node IP, VLAN access port) ── patch ── br-phy ── ovs-bond [balance-slb] ── NIC_1
                                                                               └─ NIC_2
```

`br-phy` is the bridge to attach VM networks to: set `SLB_LOCALNET=<name>` and the rendered state
also maps that OVN localnet to `br-phy`, so VLANs for virtual machines ride the same bond.

When the pivot happens is `SLB_PIVOT`:

| | `day2` (default) | `day0` |
|---|---|---|
| How | `make slb-pivot CONFIRM=yes` on the running cluster | the MachineConfig ships in the ISO |
| Reboots | one extra rolling reboot | none extra |
| If the state is wrong | the first node fails to come back; the rest are untouched and the cluster is up | nodes come up without network during install; you debug from the console |
| Status | the proven variant | documented, not tried from this repository |

`make slb-machineconfig` renders into `tmp/<cluster>/slb/` for review in either case.

**The MachineConfig alone does not pivot a node.** It only places the file; the node applies it at
boot. OpenShift 5.0 writes the file and reports the pool Updated *without* rebooting, so
`make slb-pivot` follows the MachineConfig with `scripts/slb-rollout.sh`: one node at a time it
waits for a settled cluster, drains, reboots, checks that `br-phy` exists with both members
physical, and uncordons. A node that already runs `br-phy` is skipped, so the target is safe to
re-run and `make slb-rollout CONFIRM=yes` resumes after an interruption: a node that was left
cordoned between its reboot and the uncordon is checked and uncordoned (so is a node on `br-phy`
that you cordoned yourself: uncordon is the script's last step for every node). If a node does not
come back right it is left cordoned and the script stops; the other nodes are untouched. A drain
that does not finish (a PodDisruptionBudget that cannot be met, usually) also stops the run,
before the reboot; `SLB_DRAIN_FORCE=yes` reboots the node regardless. On a cluster with Ceph (ODF),
"settled" also means Ceph reports no placement-group, OSD or monitor problem in a fresh health
check: the next node is drained only once the data written while the previous one was away has been
copied back (see "Rebooting nodes on two-node ODF" in DAY2.md).

### Requirements and caveats

- **`BMnn_NIC_1` and `BMnn_NIC_2` must be the real kernel interface names** (`ens1f0`, `eno12399np0`,
  ...). If a name does not exist, OVS does not fail: it creates an *internal* port by that name,
  and the bond runs on one real uplink until someone notices. `make slb-check` tests exactly this
  on every node. Get the names from `ip -br link` on the installed node (stage 1 is useful for
  that) or from a live boot.
- **A NIC whose name can change should be matched by MAC: `SLB_MEMBER_MATCH=mac`.** The kernel
  name of a USB NIC contains the USB port it is plugged into, and a PCI card's name contains its
  slot. Move the NIC and the name in the state file matches nothing: the bond runs on one member,
  and NetworkManager gives the renamed NIC a DHCP profile of its own, which can add a second
  default route. With `mac` the state file names the members `uplink1` and `uplink2` and finds
  them by `BMnn_MAC_1` / `BMnn_MAC_2` (nmstate `identifier: mac-address`), whatever the kernel
  calls them. The default stays `name`, so a replaced NIC (a new MAC under the old name) still
  joins the bond without an env file change; pick the one that fits the hardware.
  `make node-check` compares names and MACs on the nodes with the env file.
- **The switch ports must not be in a port-channel.** With a LAG on the switch side, balance-slb
  traffic is black-holed intermittently.
- **MAC-flap log messages on the switches are expected** when a source rebalances from one uplink
  to the other. Tell the network team beforehand; some switches rate-limit or err-disable on flaps
  and need that relaxed for these ports.
- **Live migration pause.** After a VM moves to another node, upstream switches learn its new
  location from a gratuitous ARP, and OVS bonds hold back such packets for a few seconds after a
  topology change. Expect a short connectivity gap (seconds) for a migrated VM beyond the usual.
- Unicast is balanced per source MAC, so a single VM never exceeds one link's bandwidth.
- Hostnames in the file names are the short names the nodes report. If your nodes use FQDN
  hostnames the short form is still what is matched.

### Checking

```sh
make slb-check        # bond mode, members enabled, members are physical NICs, br-ex has the address
```

On a node: `ovs-appctl bond/show ovs-bond` should show `bond_mode: balance-slb` and two members
with `may_enable: true`.

## Nodes in different networks

A stretched or multi-zone cluster: every node (or group of nodes) in its own routed network, with
its own VLAN, gateway and resolver. Works with every static layout, including `slb-vlan` and its
pivot.

```
MACHINE_NETWORK_CIDR=192.0.2.0/26 192.0.2.64/26 192.0.2.128/26 198.51.100.0/24
LOAD_BALANCER=UserManaged
VIP_API=198.51.100.10
VIP_INGRESS=198.51.100.10

BM01_IP=192.0.2.11
BM01_VLAN=101
BM01_GATEWAY=192.0.2.1
BM01_NAMESERVERS=192.0.2.1
BM01_LABELS=topology.kubernetes.io/zone=az1
BM02_IP=192.0.2.75
BM02_VLAN=102
BM02_GATEWAY=192.0.2.65
...
```

What each part is for, and why:

- **`BMnn_VLAN`, `BMnn_PREFIX`, `BMnn_GATEWAY`, `BMnn_NAMESERVERS`** replace `MACHINE_VLAN`,
  `MACHINE_PREFIX`, `GATEWAY` and `NAMESERVERS` for one node, in the install config and in the
  balance-slb pivot file. Leave the cluster-wide `GATEWAY` and `MACHINE_VLAN` unset: a node block
  that forgets its own then fails to render by name instead of landing in another node's network.
  `make configs` also checks that every address is inside a listed network and every gateway inside
  its node's subnet.
- **`MACHINE_NETWORK_CIDR`** lists every network, separated by spaces.
- **`LOAD_BALANCER=UserManaged`**. The cluster's own load balancer is a pair of VIPs moved between
  nodes by keepalived (VRRP), which only works inside one layer-2 segment, so the installer refuses
  VIPs outside the first machine network. `UserManaged` keeps platform `baremetal` (Redfish host
  management, the on-node resolver for `api-int`) and drops keepalived and haproxy: a load balancer
  you run is the only way in. `PLATFORM=none` is the other way to get there; it gives up the
  bare-metal platform integration.
- **`VIP_API` / `VIP_INGRESS` are the load balancer's address**, and may be the same one. The
  nodes' resolver answers `api-int` and `*.apps` with them, so they must be where the balancer
  really listens.
- **The load balancer's network goes into `MACHINE_NETWORK_CIDR`** although no node lives there. The
  install service on the node accepts a user-managed VIP only inside one of the machine networks
  (assisted-service `VerifyVipWithMachineNetworkList`); `openshift-install` itself does not check
  this, so without the entry the ISO builds and the install then waits forever on
  `api vip <address> does not belong to machine-network-cidr`. `make configs` fails on it instead.
- **`openshift-install` 5.0 drops the setting.** It accepts `loadBalancer.type: UserManaged` in
  `install-config.yaml` and does not copy it into the AgentClusterInstall that the node registers
  (openshift/installer issue 10108; fixed in 5.1, AGENT-626). `make agent-image` therefore runs
  `scripts/aci-loadbalancer.sh` (create the cluster manifests, set `spec.loadBalancer.type`, let
  `agent create image` read them back) and `scripts/iso-check.sh`, which reads the finished ISO's
  ignition config and refuses an ISO that does not carry the setting. With a 5.1 installer the
  first step finds the field already there and changes nothing.
- **`BMnn_LABELS`** with `make node-labels` (put it first in `DAY2`) labels each node, normally
  with `topology.kubernetes.io/zone`.

The load balancer has to do what the VIPs did: check each control-plane node with `GET /readyz`
on 6443 over TLS, forward 6443 and 22623 to the healthy ones, and 80/443 to the nodes whose router
port answers. During the install the rendezvous host answers on 6443 and 22623 first. It is a
single point of failure unless you run two.

The networks must route to each other without a firewall between them (etcd 2379-2380, kubelet
10250, OVN Geneve UDP 6081, and the rest of the node-to-node list in the product documentation),
with the same MTU everywhere: `make mtu-check` pings each node's own gateway and the other nodes
with full-size packets.

## NIC offload quirks (`NIC_TSO_SG_OFF`)

Some NICs hang their transmitter with TCP segmentation offload and scatter-gather on: the kernel logs
`NETDEV WATCHDOG: ... transmit queue 0 timed out` every few seconds and the node drops packets. Seen with
the onboard Realtek RTL8168h/8111h on the in-kernel `r8169` driver once cluster traffic starts.

Set `NIC_TSO_SG_OFF` in `cluster.env` to the affected kernel interface names, space-separated
(`NIC_TSO_SG_OFF=enp2s0`). `make configs` then adds nmstate `ethtool.feature`
(`tx-tcp-segmentation`, `tx-tcp6-segmentation`, `tx-scatter-gather`: false) to those ethernet interfaces of
every host, and `make slb-machineconfig` adds the same to the pivot file, so the setting holds on the ISO,
on the installed node and after the balance-slb pivot. Interfaces not named keep the driver defaults.

With `MACHINE_MTU` above 1500 the pivot file leaves the block out: `r8169` then turns these features
off by itself and does not allow them to be set, and nmstate would fail its verification and roll the
whole pivot back.

Check on a node: `ethtool -k enp2s0 | grep -E 'scatter-gather|tcp-segmentation'`.

## Adding a layout

Copy the closest file in `templates/hosts/`, name it `<layout>.yaml.tpl`, use `${H_...}` for
per-host values (`H_HOSTNAME`, `H_IP`, `H_MAC_1`, `H_MAC_2`, `H_NIC_1`, `H_NIC_2`, `H_ROOT_HINT`,
`H_ROLE`, `H_ID`) and any global variable. Keep `dns-resolver.config.server: []` if the layout is
static; the script fills it. Then `make configs` and run the result through `nmstatectl gc`.
