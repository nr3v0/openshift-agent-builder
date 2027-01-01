# Discovering hardware

`cluster.env` needs facts per machine that only the hardware knows: the MAC addresses of the
cabled NICs and the identity of the install disk. There are two stages, and the second is optional:

| | Stage 1: `make discover` | Stage 2: `make discover-live` |
|---|---|---|
| Asks | the BMC (Redfish, IPMI) | the machine itself, booted from a RHCOS live ISO |
| Machine state | untouched | powered on or restarted, runs from RAM, powered off afterwards |
| Takes | seconds | 5 to 10 minutes per machine |
| MAC addresses, link state | yes | yes, plus negotiated speed |
| Kernel interface names | no | yes |
| Disk serial and WWN | as the controller reports them | as the operating system sees them |
| `/dev/disk/by-id` paths | derived from the WWN | observed |
| What is on each disk | no | empty, or partitions and signatures |
| Switch and port per NIC (LLDP) | no | yes, where the switch sends LLDP |
| Is LACP really on, and do both ports share a port-channel | no | yes, by negotiating with the switch |
| Which VLANs reach each port | no | those the switch names, those with traffic, those that answer |
| Does the network layout work | no | yes: the node comes up on it, then checks gateway, MTU and DNS |

Stage 1 is enough for most installs. Run stage 2 when you use `NET_LAYOUT=slb-vlan` (it needs the
interface names), when disks sit behind a RAID controller, when the BMC has no Redfish, or when
you want the bond, VLAN and MTU proven before the installation depends on them.

# Stage 1: the BMC

`make discover` asks the BMC, lets you choose, and prints the result in the forms you can paste.
It only reads; nothing on the BMC changes.

```sh
make discover BMC=198.51.100.11          # a machine not in cluster.env yet
make discover NODE=node1                 # a host block that has BMnn_BMC_ADDRESS
make discover BMC=198.51.100.11 LIST=yes # inventory only, no questions
make discover                            # asks for the address
```

## What happens

1. **Credentials.** `BMC_USER` / `BMC_PASS` from `secrets.env` (or the environment) are used when
   present. Whatever is missing is prompted for, the password without echo, and is not saved.
2. **Inventory.** Network ports with MAC, link state and speed; drives and RAID volumes with model,
   serial, WWN, size and bus; the BMC's virtual CD resource.
3. **Questions.** Host block (`BM01`..), hostname, role, first NIC, optional second NIC for a bond,
   install disk, optional data disks. Defaults in brackets: ports with link up are proposed, and
   the disk when there is only one.
4. **Output**, on screen and in `tmp/<cluster>/discover/<hostname>.*`:

| File | What it is |
|---|---|
| `<hostname>.env` | the `BMnn_*` block for `cluster.env`: `HOSTNAME`, `MAC_1`, `MAC_2`, `ROOT_SERIAL` or `ROOT_WWN`, `BMC_ADDRESS`, `VMEDIA`, `DATA_DEVICES` |
| `<hostname>.agent-config.yaml` | an `agent-config.yaml` `hosts:` entry: hostname, role, `rootDeviceHints`, `interfaces` |
| `<hostname>.install-config.yaml` | an `install-config.yaml` `platform.baremetal.hosts:` entry, and for Redfish a `controlPlane.fencing.credentials:` entry |

With this builder you only need the first: paste the block into `cluster.env`, add `BMnn_IP`, and
the two YAML files are what `make configs` will generate from it. They are printed for people who
maintain those files by hand. Passwords appear in none of them (`<BMC_PASS>` placeholders).

Answers can be given up front, for scripting or for repeating a choice across identical machines:

```sh
make discover BMC=198.51.100.12 ID=BM02 NAME=node2 ROLE=master NIC1=2 NIC2=3 DISK=4 DATA="5 6"
```

`NIC2=none` and `DATA=none` skip those questions.

## Protocols

| | What is read | Notes |
|---|---|---|
| Redfish, any vendor | `Systems/<id>/EthernetInterfaces`, `Storage/*/Drives` and `Volumes`, `Managers/*/VirtualMedia` | the default; tried first |
| HPE iLO | additionally `BaseNetworkAdapters` (link and speed per port, which iLO leaves empty in the standard resource) and `SmartStorage/ArrayControllers` (drives and logical drives behind a Smart Array on iLO 5) | detected by the resources existing, not by a vendor switch |
| Dell iDRAC | the standard resources | complete on iDRAC 9 |
| IPMI | model and serial (FRU), power state, the BMC's own MAC; host NIC MACs on Dell only (`delloem mac list`) | fallback when there is no Redfish service, or `PROTOCOL=ipmi`, or an `ipmi://` address. Needs `ipmitool` |

**IPMI cannot list disks, and has no standard way to list host NICs.** That is a limit of the
protocol, not of the script. On an IPMI-only machine, take the MACs from the BIOS or switch, and
the disk serial from a live boot: `lsblk -dno NAME,SERIAL,WWN,SIZE,MODEL`.

The address may be a bare host or IP (HTTPS assumed), a URL, or any form the installer accepts
(`redfish+https://host/redfish/v1/Systems/1`, `idrac-virtualmedia://...`, `ilo5-virtualmedia://...`,
`ipmi://host`). When it names a system path, that system is used; otherwise the first one listed.

## Reading the result

- **RAID volumes.** When a controller presents a volume, the operating system sees the volume and
  not the drives inside it. Pick the `volume` row; it is identified by WWN because a volume has no
  serial number. Picking a member drive gives a hint that matches nothing, and the install fails
  with "no eligible disks". Drives in HBA or pass-through mode appear to the OS as themselves.
- **Serial before WWN.** For a plain drive the serial number is emitted, since it identifies SATA,
  SAS and NVMe alike. A WWN is emitted when there is no serial.
- **`DATA_DEVICES` paths are derived, not observed**: `/dev/disk/by-id/wwn-0x...` from an NAA
  identifier, `/dev/disk/by-id/nvme-eui....` from an EUI. That is how udev names them, but confirm
  on the installed node (`ls -l /dev/disk/by-id`) before `make storage`. A disk for which the BMC
  reports no WWN is skipped with a warning.
- **Link state** is the BMC's view at that moment and is often unknown while the host is powered
  off. A port shown without link is still accepted, with a warning.
- **What a BMC does not know:** the node's IP address, and the kernel's interface names
  (`eno1`, `ens1f0np0`). The names only matter for `NET_LAYOUT=slb-vlan`; get them from the
  installed node or a live boot (`ip -br link`), matching by MAC.
- **`VMEDIA`** is the first virtual-media device that accepts CD or DVD images. Check it with
  `make bmc-media-status` once the block is in `cluster.env`.

## If it fails

| Message | Meaning |
|---|---|
| `refused the credentials (HTTP 401)` | wrong user or password, or the account lacks Redfish login rights |
| `no answer from https://...` | wrong address, BMC network not reachable from here, or the BMC serves plain HTTP (give `http://...`) |
| `no Redfish service ... trying IPMI` | old firmware, or Redfish disabled in the BMC settings |
| `Unable to establish IPMI v2 / RMCP+ session` | IPMI over LAN is disabled (the default on current iDRAC and iLO), or wrong credentials |
| no disks listed | storage inventory is collected by the BMC during POST; power the host on once and retry |

# Stage 2: the live system

```sh
make discover-live NODE=node1 CONFIRM=yes
```

boots the machine from a RHCOS live ISO built for it, collects over ssh, asks the same questions
as stage 1, prints the same three outputs, then ejects the ISO and powers the machine off.
The live system runs in RAM; nothing is written to the machine's disks.

## What it needs

No DHCP is assumed. The ISO carries the host's own network configuration, so the host block must
already say how to reach the machine:

- `BMnn_HOSTNAME`, `BMnn_MAC_1` (and `BMnn_MAC_2` for bond layouts): from stage 1, the BIOS, or
  the switch's MAC table;
- `BMnn_IP`, or a temporary address with `LIVE_IP=`;
- `NET_LAYOUT` and what it uses: `MACHINE_PREFIX`, `GATEWAY`, `NAMESERVERS`, `MACHINE_VLAN`,
  `MACHINE_MTU`, `BOND_MODE`;
- `SSH_PUB_KEY_FILE` (and `SSH_PRIVATE_KEY_FILE` if it is not your default key);
- to boot through the BMC: `BMnn_BMC_ADDRESS`, `BMnn_VMEDIA`, `ISO_PUBLISH_DIR`, `ISO_URL`
  (the discovery ISO is published next to the agent ISO, under its own name);
- `openshift-install` in `bin/` (`make clients`): it names the RHCOS live ISO matching the
  release, which is downloaded once to `tmp/rhcos/` (about 800 MB) and checksum-verified;
- `coreos-installer`, or `podman` to run it from its container image.

Interfaces are matched by MAC address, so the kernel's names need not be known beforehand: that
is what you are here to find out.

## Serving the ISO to the BMC

A BMC's virtual media cannot take a file from your workstation: it downloads the ISO from a URL.
So `make discover-live` needs a web server the BMC can reach, and two settings that tell the
builder where it is:

| Variable | What it is |
|---|---|
| `ISO_PUBLISH_DIR` | a directory on this workstation that the web server serves (a local docroot, or an NFS/SMB mount of one) |
| `ISO_URL` | the URL of the agent ISO in that directory, e.g. `http://192.0.2.2/isos/mycluster-agent.x86_64.iso` |

```sh
# cluster.env
ISO_PUBLISH_DIR=/srv/www/isos
ISO_URL=http://192.0.2.2/isos/mycluster-agent.x86_64.iso
```

The discovery ISO is copied into `ISO_PUBLISH_DIR` as `<cluster>-discover-<host>.x86_64.iso`
and served from the same directory as `ISO_URL` names, so `ISO_URL` may be set before the agent
ISO exists. After copying, the builder fetches the size from the URL and stops if it does not
match, so a path/URL mismatch is caught before the BMC is asked. `finish` deletes the published
copy. The same two settings are used later by `make publish-iso` and `make bmc-boot-iso`.

Without them, `make discover-live` stops before building anything. Either set them, or boot
the ISO yourself (next section).

Check the pair before the first run: a file you put in `ISO_PUBLISH_DIR` must be fetchable from
the BMC's network at the matching URL (`curl -sI <url>` from a host on that network). The
ISO holds your ssh public key and the host's network settings, nothing secret; the agent ISO
later served from the same place holds the pull secret, so keep that server inside the lab.

## The steps, separately

```sh
make discover-live-iso NODE=node1                   # build, and publish when ISO_PUBLISH_DIR is set
make discover-live-boot NODE=node1 CONFIRM=yes      # BMC: attach, one-time CD boot, power on / restart
make discover-live-gather NODE=node1                # wait for ssh, collect, choose, print
make discover-live-finish NODE=node1 CONFIRM=yes    # eject, power off, delete the ISO
```

- **No BMC, or no web server:** build with `discover-live-iso`, write
  `tmp/<cluster>/discover/<cluster>-discover-<host>.x86_64.iso` to a USB stick or attach it in
  the BMC's console, boot, then `discover-live-gather`.
- **Look around yourself:** `make discover-live NODE=node1 CONFIRM=yes KEEP=yes` leaves the
  machine running; `make ssh NODE=node1` logs in as `core`. Finish with `discover-live-finish`.
- **Answers up front** work as in stage 1: `NIC1= NIC2= DISK= DATA= LIST=yes`.
- The ISO is per host, because the address is. Several machines can be booted in parallel from
  several terminals.

The NetworkManager keyfiles that went into the ISO are kept in
`tmp/<cluster>/discover/live-<host>/net/` until `finish`, for when you need to see what the node
was told.

## What it reports

```
Network ports
   1) ens1f0np0   00:00:5e:00:53:a1  link=up   25000 Mb/s  ice Ethernet Controller E810-XXV [in bond0] <-> sw-a port Ethernet1/7
   2) ens1f1np1   00:00:5e:00:53:a2  link=up   25000 Mb/s  ice Ethernet Controller E810-XXV [in bond0] <-> sw-b port Ethernet1/7
   3) eno8303     00:00:5e:00:53:a0  link=down     - Mb/s  tg3 NetXtreme BCM5720
Disks
   1) disk  sda      PERC H755 Front    serial=00a1b2c3...  wwn=0x6f4ee080...   479 GB SSD  sas   empty
      /dev/disk/by-id/wwn-0x6f4ee0807a8b9c00deadbeef00000001
   2) disk  nvme0n1  Dell Ent NVMe      serial=PHAB1234     wwn=eui.0025385a... 1600 GB SSD nvme  not empty: 2 partition(s), LVM2_member
      /dev/disk/by-id/nvme-eui.0025385a11b2c3d4
Switch side, per port
  ens1f0np0
      LACP   LACP negotiated (from the bond0 bond): switch 00:00:5e:00:53:f0 key 32775 port 263, LACP active
      LLDP   untagged (native) VLAN 1; VLANs named by the switch: 100(ocp-machine) 200(storage)
      VLANs  tagged frames seen: 100 200 300
             answered when asked: 200
Checks from the node (layout bond-lacp-vlan)
  ✓ gateway 192.0.2.1 answers
  ✓ MTU 9000 passes unfragmented to the gateway
  ✓ DNS from the node: api.mycluster.example.com -> 192.0.2.5
  ✓ LACP: ens1f0np0 and ens1f1np1 are in the same port-channel (switch 00:00:5e:00:53:f0, key 32775): NET_LAYOUT=bond-lacp-vlan fits
  ✓ VLAN 100 (MACHINE_VLAN) is trunked to ens1f0np0
```

Everything shown, with the three output blocks, is also saved as
`tmp/<cluster>/discover/<host>.report.md`: tables that render in any Markdown viewer and can be
handed to the network team.

- Every physical port is brought up (without an address) so that carrier, speed and the LLDP
  neighbour are known for the ports the layout does not use, too. MAC addresses are the permanent
  ones, not the bond's.
- The env block now includes `BMnn_NIC_1` / `BMnn_NIC_2` with the real interface names and
  `BMnn_DATA_DEVICES` with observed paths.
- **"not empty"** disks need wiping before ODF or LVMS will take them. Nothing is wiped here.
- The ports proposed as defaults are the ones the env block already names.
- LLDP needs the switch to send it and about 30 seconds of listening (`LLDP_WAIT`, default 35).
  No neighbour shown means none was heard, not that the cable is wrong.
- The time check uses the live image's default NTP servers and is only a hint.

## LACP: is the port-channel really there

A bond in 802.3ad mode whose switch ports are not in an LACP port-channel comes up and passes
nothing, or works on one port only. Three sources, in order of authority:

1. **The live layout is an LACP bond** (`bond-lacp-vlan`, or `bond` with `BOND_MODE=802.3ad`):
   the kernel's own record of what the switch answered, per port.
2. **Idle ports with link:** they are put in a throw-away 802.3ad bond for fifteen seconds, without
   an address, and the answer is read the same way. This also gets an answer from a switch in
   LACP *passive* mode, which never speaks first. `LACP_PROBE=no` skips it.
3. **A port carrying the live connection in a non-LACP layout** is only listened on: a switch in
   LACP *active* mode is heard, a passive one stays silent and the report says so.

Two ports form one port-channel when the switch answers with the same system MAC and the same
key on both. The verdict after you choose the ports:

| Finding | Meaning |
|---|---|
| same switch MAC and key on both | one port-channel: an LACP bond fits. Across two switches this is MLAG / vPC, which presents one system MAC |
| partners differ | two separate port-channels, or two switches without MLAG: an LACP bond would only ever use one port |
| a partner on one port only | the port-channel is configured on one switch port |
| no partner on either | no LACP: use `NET_LAYOUT=bond` with `BOND_MODE=active-backup`, or `slb-vlan` |
| LACP on, layout is not an LACP bond | passes no traffic unless the switch has LACP fallback |

A **static** port-channel (`mode on`, no LACP) cannot be told from a plain port: it sends
nothing. No layout here uses one.

## VLANs: which reach the port

There is no way to ask a switch for its trunk configuration from the server side, so the report
gives three kinds of evidence and says which is which:

- **Named by the switch (LLDP):** the untagged (native) VLAN and the VLAN list, when the switch
  is configured to advertise them. Many are not; some advertise only part of the list.
- **Tagged frames seen:** every VLAN id that arrived on the port while listening (`LLDP_WAIT`
  seconds, default 35). Any broadcast will do: ARP, per-VLAN spanning tree, router
  advertisements. A VLAN with no traffic in that time is not listed although it may be trunked.
- **Answered when asked:** `PROBE_VLANS="200 300-310"` (at most 64 ids) creates a VLAN interface
  per id and sends an IPv6 all-nodes ping, which needs no address. An answer proves the VLAN
  reaches the port and something lives on it. Silence proves nothing: an empty VLAN, or one
  whose hosts and gateway have IPv6 off, looks the same.

For `MACHINE_VLAN` the proof is the gateway check, when the live layout uses the VLAN.

The untagged VLAN's id is only known from LLDP; frames on it carry no id.

## When the node does not answer

`gather` waits `LIVE_TIMEOUT` seconds (default 900) for ssh. If it gives up, the ISO booted but
the network did not come up as described, which is exactly the finding you wanted before an
install. Look on the node's console (`ip -br addr`, `nmcli device`, `cat /proc/net/bonding/bond0`).
The live ISO has no password, so the console shows a login prompt you cannot pass. Rebuild it with
one for this debugging boot only (the hash is in the ISO; `finish` deletes it):

```sh
make discover-live-iso NODE=node1 LIVE_PASSWORD=yes     # prompts; then log in as core on the console
```

Or work it out by elimination from the workstation:

| Try | It works, so |
|---|---|
| `LIVE_LAYOUT=single-static-vlan` | VLAN and addressing are right; the bond is the problem (LACP not configured on the switch, or the two MACs are not the two bonded ports) |
| `LIVE_LAYOUT=single-static` | the port is an access port: the VLAN is untagged there, or the wrong VLAN id |
| the other port: swap `BMnn_MAC_1` and `BMnn_MAC_2` | the first port is not cabled or not in the VLAN |

LACP-only switch ports pass no traffic until the bond negotiates, so a single-port layout cannot
work there unless the switch has LACP fallback enabled; the installer needs that same fallback
only if you PXE boot.

With `NET_LAYOUT=single-dhcp` the address is not known in advance: read it from the node's
console and pass `LIVE_IP=<address>` to `discover-live-gather`.

## Disconnected sites

Set `RHCOS_LIVE_ISO=/path/to/rhcos-live.x86_64.iso` to use an ISO you carried in, and have the
`coreos-installer` binary on `PATH` (or its image in a registry `podman` can reach,
`COREOS_INSTALLER_IMAGE=`).

# Seen on real hardware

Differences between what the BMC says and what the machine says, from running both stages on a
Dell 14G (iDRAC 9, PERC) and an HPE Gen10 (iLO 5, Smart Array). They are the reason stage 2
exists, and the scripts handle each of them as described.

- **Link state from a powered-off machine means little.** iDRAC reports every port down; iLO
  reports `LinkUp` for ports with standby power, at speed 0. Stage 1 says so when the machine is
  off. Stage 2 reports the real state.
- **iLO lists drives only after the server has been through POST** since the iLO last restarted.
  Stage 1 prints a hint when a powered-off machine shows none. Smart Array drives carry no WWN at
  the BMC: use the serial, or stage 2.
- **A RAID controller's WWN is not the disk's.** MegaRAID-family controllers (PERC) invent an
  address of the form `0x44332211nn000000` for each SATA drive; stage 1 shows `-` instead. The
  kernel's own WWN field behind a Smart Array is the controller's too; stage 2 shows the WWN that
  `/dev/disk/by-id/wwn-*` carries, or `-` when there is no such link. The serial number agrees in
  both stages: prefer `BMnn_ROOT_SERIAL` behind a controller.
- **Pass-through (non-RAID) drives are listed twice by iDRAC**, once as a drive and once as a
  `RawDevice` volume without identifiers. Stage 1 drops the second listing.
- **Which serial is the machine's.** On Dell, Redfish `SerialNumber` is the system board's and the
  service tag is in `SKU`; the operating system reports the service tag. Stage 1 shows the service
  tag so both stages agree. A replaced system board can leave vendor and model blank in both the
  BMC and DMI: the header then falls back to the BMC's OEM name and the board name.
- **Stage 1 names ports by the BMC's ids**, in the BMC's order; only stage 2 knows `eno3`.
- **Idle ports of a port-channel pass no VLANs until LACP is up.** The switch keeps them
  suspended, so the tagged-frame capture runs until after the temporary LACP bond: the VLANs of a
  second, unused port-channel are then seen as well.
- **`LIST=yes` chooses nothing**, so the LACP and VLAN verdicts are given for the ports the env
  block already names (`BMnn_MAC_1`, `BMnn_MAC_2`).
- **Empty card readers** (0 GB) are left out of the disk list.
