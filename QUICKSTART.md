# Quickstart

The shortest path to a running cluster. Single-node OpenShift first, because it has the fewest
moving parts; the other topologies are deltas at the end.

Time: about 15 minutes of your attention, then 45 to 90 minutes of waiting.

## 0. Before you start

You need:

- one machine for the cluster (8 cores, 32 GB RAM, 120 GB disk is a sensible floor) and a way to
  boot it from an ISO;
- a Linux workstation on a network that can reach that machine;
- DNS records, all pointing at the node's address for a single-node cluster:
  `api.<cluster>.<domain>`, `api-int.<cluster>.<domain>`, `*.apps.<cluster>.<domain>`, and
  `<hostname>.<cluster>.<domain>` with a matching PTR (the node record is recommended, not
  required: `make dns-check` only warns about it);
- a pull secret saved to a file, and an SSH key pair.

## 1. Clone and initialise

```sh
git clone <this repository> mycluster && cd mycluster
make init EXAMPLE=sno
```

This creates `cluster.env` (from `examples/sno.env`) and `secrets.env` (mode 600, gitignored).

## 2. Describe the cluster

Edit `cluster.env`. For single node these are the lines that matter:

```make
CLUSTER_NAME=sno
BASE_DOMAIN=example.com
RELEASE_VERSION=5.0
PULL_SECRET_FILE=$(HOME)/.openshift/pull-secret.json
SSH_PUB_KEY_FILE=$(HOME)/.ssh/id_ed25519.pub

MACHINE_NETWORK_CIDR=192.0.2.0/24
MACHINE_PREFIX=24
GATEWAY=192.0.2.1
NAMESERVERS=192.0.2.1
NTP_SERVERS=192.0.2.1
AGENT_RENDEZVOUS_IP=192.0.2.10

BM01_HOSTNAME=sno
BM01_IP=192.0.2.10
BM01_MAC_1=00:00:5e:00:53:01
BM01_ROOT_SERIAL=<serial number of the install disk>
```

Two values come from the hardware:

- **MAC address** of the NIC that is cabled. From the BMC, the BIOS, or `ip link` on any live Linux.
- **Disk serial** of the install disk: `lsblk -dno NAME,SERIAL,WWN,SIZE`. Serial or WWN, not
  `/dev/sda`: kernel names change between boots, and the installer will happily write to whichever
  disk is `sda` that day.

If the machine has a BMC, let it tell you. This lists the ports and disks, asks which to use and
prints the block to paste (see [docs/DISCOVERY.md](docs/DISCOVERY.md)):

```sh
make discover BMC=<bmc address>
```

To have the machine itself confirm it before you install (interface names, disk paths, whether
the switch ports do LACP and carry your VLAN, whether the gateway answers), boot it once from a
live ISO. No DHCP needed; a report is saved under `tmp/<cluster>/discover/`. It needs
`openshift-install`, so fetch the tools first. The BMC downloads the ISO over http, so it also
needs a web server the BMC can reach: set `ISO_PUBLISH_DIR` (a directory that server serves) and
`ISO_URL` (the agent ISO's URL in it) in `cluster.env`, or the command stops before building
anything ([docs/DISCOVERY.md](docs/DISCOVERY.md#serving-the-iso-to-the-bmc)):

```sh
make clients
make discover-live NODE=sno CONFIRM=yes
```

No web server? Build the ISO, boot it yourself (USB stick or the BMC's console), then collect:

```sh
make discover-live-iso NODE=sno
make discover-live-gather NODE=sno
make discover-live-finish NODE=sno CONFIRM=yes
```

Rules of the file: Make syntax, no quotes, comments on their own line. Every variable is described
in `cluster.env.example`.

## 3. Tools and preflight

```sh
make clients           # openshift-install, oc, butane, yq -> bin/ (if not done above)
make validate          # env file, credential files, tool versions
make dns-check         # the records from step 0
```

Fix whatever is marked ❗ before going on. A DNS record that is missing now costs a minute; missing
during the install it costs the install.

## 4. Render and dry-run

```sh
make validate-manifests
```

Renders `install-config.yaml` and `agent-config.yaml` into `tmp/sno/ocp/`, checks them for the
mistakes that are cheap to catch (duplicate addresses, placeholders, MTU arithmetic, a rendezvous
address that is not a control-plane node), then has `openshift-install` itself validate them in a
scratch directory. Read the two files once; they are what you are about to install.

## 5. Build and boot

```sh
make agent-image       # -> ocp/agent.x86_64.iso
```

Boot the machine from it, one of:

| You have | Do |
|---|---|
| a web server the BMC can reach | set `ISO_PUBLISH_DIR`, `ISO_URL`, `BM01_BMC_ADDRESS`, `BM01_VMEDIA`, put `BMC_USER`/`BMC_PASS` in `secrets.env`; then `make publish-iso` and `make bmc-boot-iso NODE=sno CONFIRM=yes` |
| a BMC web console | attach `ocp/agent.x86_64.iso` as virtual media by hand, boot from it once |
| physical access | `sudo dd if=ocp/agent.x86_64.iso of=/dev/sdX bs=4M status=progress oflag=sync` to a USB stick |
| a PXE server | `make agent-pxe` instead of `agent-image`; see [USAGE.md](USAGE.md) |

With a BMC and a published ISO for every host, steps 5 to 7 are one command. It stops at the
first stage that fails and continues there when you run it again:

```sh
make cluster CONFIRM=yes   # build + publish, boot every node, wait, eject, day 2, checks; prints the time per stage
```

Every target ends by printing `▶ next:` and the command that usually follows, so you can also
walk through the steps below one at a time.

## 6. Watch

```sh
make wait              # bootstrap-complete, then install-complete; prints the console URL and password
```

In another terminal, while that runs:

```sh
make agent-logs        # installer services on the node, over ssh; works before there is an API
make status            # once the API answers
```

When `make wait` finishes, the credentials are in `ocp/auth/`. **Copy that directory somewhere
safe**; it is the only copy. If you booted from virtual media, `make bmc-media-eject NODE=sno CONFIRM=yes`.
`make wait` also removes the ISO it published: that file holds your pull secret.

## 7. Day 2

```sh
make day2              # nmstate, storage, registry, gitops - the DAY2 list in cluster.env
```

With the SNO example `STORAGE=lvms` and `BM01_DATA_DEVICES` names a second disk by
`/dev/disk/by-id/...`; the registry then lands on an LVMS volume. Set `GITOPS_REPO_URL` to have
Argo CD take over from your own repository. Individual targets (`make virt`, `make auth-htpasswd`,
...) are in `make help` and [USAGE.md](USAGE.md), explained in [docs/DAY2.md](docs/DAY2.md).

## Other topologies

Start from the matching example; the flow is the same.

| | `make init EXAMPLE=` | What changes |
|---|---|---|
| Compact, 3 nodes | `compact` | three `BMnn` blocks, `VIP_API` and `VIP_INGRESS`, DNS for `api`/`api-int` to the API VIP and `*.apps` to the ingress VIP. The example uses the `slb-vlan` layout: read [docs/NETWORK-LAYOUTS.md](docs/NETWORK-LAYOUTS.md) first or change `NET_LAYOUT` |
| Control plane + workers | `standard` | `BMnn_ROLE=worker` on the workers. The example also shows DHCP, PXE and a mirror registry; delete what you do not use |
| Two-node with arbiter | `tna` | two masters and one `BMnn_ROLE=arbiter` (a small third machine that only runs etcd and a few control-plane pods) |
| Two-node with fencing | `tnf` | two masters, each with `BMnn_BMC_ADDRESS`; BMC credentials in `secrets.env` are **required**, the cluster uses them to power-fence the peer. After install: `make tnf-status fencing-status`, and `make fencing-test NODE=<name> CONFIRM=yes` before you trust it |

Booting several nodes: boot them all from the same ISO within a few minutes of each other. The
node with `AGENT_RENDEZVOUS_IP` coordinates; the others find it.

## Starting over

Change `cluster.env`, run `make agent-image` again, boot again. Configs are always re-rendered and
the ISO always rebuilt; the previous `ocp/` is moved to `ocp-<timestamp>/`. To reuse disks that
held storage, wipe them first (`make storage-wipe-check` to see them, then `make storage-wipe CONFIRM=yes`, with `FORCE=yes` when they carry old LVM or Ceph signatures, on a running cluster, or from the
BMC/BIOS).
