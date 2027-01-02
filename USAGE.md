# Usage

Every `make` target, what it needs and what it leaves behind, in the order you would run them.
For a first cluster follow [QUICKSTART.md](QUICKSTART.md); for the reasons behind the order see
[docs/ORDERING.md](docs/ORDERING.md).

`make help` prints the same targets in one screen.

## Conventions

- **Two files describe a cluster.** `cluster.env` (Make syntax, no secrets, meant to be
  committed) and `secrets.env` (BMC credentials, gitignored). Every variable is documented in
  [cluster.env.example](cluster.env.example).
- **Env file rules:** no quotes, no trailing blanks, comments on their own line. `make validate`
  rejects a line that breaks them, and a host name, address or MAC that is not shaped like one.
- **The env file is code.** Make includes it, so `$(shell ...)` in it runs on every target. Read
  one you were given before using it.
- **Tool defaults** (`STORAGE`, `DAY2`, `BMC_CERT_VERIFICATION`, ...) are in `defaults.mk`, read by
  the Makefile and by the scripts alike.
- **Hosts** are blocks `BM01_*` to `BM32_*`. Wherever a target takes `NODE=`, it accepts the
  hostname (`BMnn_HOSTNAME`) or the block name (`BM01`).
- **`CONFIRM=yes`** is required by anything that powers a machine off or restarts it, changes
  what it boots from or its virtual CD, wipes a disk, or changes node networking. Without it the
  target stops and says what it would have done. Not guarded: `bmc-on` (powering on), and the
  day-2 targets that only add to a cluster.
- **BMC certificates** are verified unless `BMC_CERT_VERIFICATION=false`; give a private CA in
  `BMC_CA_FILE`. Every virtual-media target needs `BMnn_VMEDIA` (`make discover` prints it).
- **Nothing is cached.** Configs are re-rendered and the ISO rebuilt on every run.
- **Every target says what comes next.** A target that succeeds ends with `▶ next: ...`, the
  command that most often follows it (it is printed for the last target on the command line only,
  not for its prerequisites). The table is the `NEXT_<target>` lines in the Makefile;
  `make check-next` fails when a target in `make help` has none.
- **ssh host keys** of the nodes are checked once the install is complete, against
  `ocp/known_hosts` (a key is recorded at the first connection). Before that, and for the
  discovery live ISO, they are not: those systems get a new key at every boot.
- **`KUBECONFIG`** is pinned to `ocp/auth/kubeconfig`; the one in your shell is ignored.

### Command-line variables

| Variable | Used by | Meaning |
|---|---|---|
| `ENVFILE=<file>` | all | env file to use instead of `cluster.env` |
| `SECRETS_FILE=<file>` | all | secrets file to use instead of `secrets.env` |
| `NODE=<hostname\|BMnn>` | `ssh`, `bmc-*`, `discover*`, `fencing-test`, `storage-wipe*`, `wipe-root` | the host to act on; must be a host of the env file |
| `NODE=all` | `bmc-on`, `bmc-off`, `bmc-restart`, `bmc-boot-cd`, `bmc-media-insert`, `bmc-media-eject`, `bmc-boot-iso`, `wipe-root` | every host with a BMC (`wipe-root`: every host). The BMC calls run at the same time, each output line prefixed with the host block |
| `FROM=<stage>` `RESTART=yes` `REINSTALL=yes` | `cluster` | start at a stage (`build boot wait eject pivot day2 verify`); forget the finished stages; go ahead although the cluster in `ocp/` is running |
| `MEMBERS=yes` | `mtu-check` | test through each bond member in turn instead of whichever member the bond picks |
| `NODE_SSH_OPTS="..."` | everything that uses ssh to a node | extra ssh options, e.g. a small key exchange for a path that drops large packets ([TROUBLESHOOTING](docs/TROUBLESHOOTING.md)) |
| `CONFIRM=yes` | destructive and power targets | go ahead |
| `FORCE=yes` | `storage-wipe` | also wipe disks that are in use by the kernel or carry LVM, Ceph, MD RAID or DRBD signatures |
| `KEEP_ISO=yes` | `wait` | do not remove the published ISO after install-complete |
| `EXAMPLE=<name>` | `init` | `sno`, `tnf`, `tna`, `compact`, `standard` |
| `CLIENTS="..."` | `clients` | what to download, e.g. `"ocp butane yq oc-mirror"` |
| `BMC=<address>` | `discover` | a BMC that is not in the env file yet |
| `NIC1= NIC2= DISK= DATA= LIST=yes` | `discover`, `discover-live`, `discover-live-gather` | answers given up front instead of prompts |
| `ID= NAME= ROLE= PROTOCOL=` | `discover` | identity for a BMC that has no host block yet; `auto`, `redfish` or `ipmi` |
| `RF_PROBE_TIMEOUT=30` | `discover` | seconds to wait for the Redfish service root before giving up (retried once on a timeout). With `PROTOCOL=auto`, only a bare host with no port falls back to IPMI |
| `KEEP=yes` | `discover-live` | leave the node running the live ISO |
| `LIVE_LAYOUT= LIVE_IP= LIVE_SSH_HOST= LIVE_SSH_PORT= LIVE_TIMEOUT=` | `discover-live*` | discovery-only network overrides |
| `LIVE_PASSWORD=yes` | `discover-live`, `discover-live-iso` | prompt for a console password for user `core` on the discovery ISO, to debug a node that boots but cannot be reached; only the hash is stored, in the ISO |
| `LLDP_WAIT= PROBE_VLANS= LACP_PROBE=no` | `discover-live-gather` | how long to listen, VLANs to ask for, skip the LACP probe |

Any variable of the env file can also be overridden on the command line for one run, for
example `make storage STORAGE=lvms`.

## 1. Configuration and preflight

| Target | Does | Needs |
|---|---|---|
| `make init EXAMPLE=sno` | copies `examples/<name>.env` to `cluster.env` and creates `secrets.env` (mode 600). Refuses to overwrite | |
| `make showconfig` | prints what the Makefile sees: cluster, network, one line per host, day-2 choices. No secret is read or printed | |
| `make validate` | env file syntax, required variables, credential files readable, tools present and matching `RELEASE_VERSION`. No network access | |
| `make clients` | downloads `openshift-install`, `oc`, `butane`, `yq` for `RELEASE_VERSION` into `bin/` | internet |
| `make dns-check` | `api`, `api-int`, a `*.apps` name and every node (A and PTR) against the first of `NAMESERVERS`. Expects the VIPs, or `DNS_API_IP` / `DNS_INGRESS_IP` when a load balancer sits in front of them. A wrong or missing `api`, `api-int` or `*.apps` record fails; node records only warn (⚠). `NODE_DOMAIN` says where the node names live | `dig` |
| `make nic-check` | from every node over ssh: per physical NIC the driver, speed, MTU, TSO and scatter-gather state, error and drop counters, and transmit watchdogs since boot (any watchdog fails the check) | node addresses, `SSH_PRIVATE_KEY_FILE` |
| `make node-check` | from every node over ssh, read-only: `BMnn_NIC_1/2` exist under that name with `BMnn_MAC_1/2` and have link (a NIC that changed its name is reported with the new one), the root disk hint matches exactly one disk, and the switch port each NIC reports over LLDP. The same port reported by NICs of several hosts means another switch sits in between. Run it before a reinstall | nodes booted, ssh |
| `make mtu-check` | from every node over ssh: full-size, don't-fragment pings (`MACHINE_MTU`) to the gateway and the other nodes. Works on nodes running the agent ISO and on installed nodes. A bond carries a node's own traffic on one member; `MEMBERS=yes` repeats the pings through each member (moves the bond's traffic to that member for a few seconds, then puts it back) | nodes booted, ssh as `core` |

## 2. Find out what the hardware is (optional)

Both stages show the ports and disks, ask which to use and print three blocks: the `cluster.env`
lines, an `agent-config.yaml` host entry and `install-config.yaml` fragments. They are also
written to `tmp/<cluster>/discover/<host>.*`. Details: [docs/DISCOVERY.md](docs/DISCOVERY.md).

**Stage 1, from the BMC.** Read-only, seconds, the machine is not touched.

```sh
make discover BMC=bmc1.example.com              # a machine not in the env file yet
make discover NODE=master1                      # a host that has BMnn_BMC_ADDRESS
make discover NODE=master1 LIST=yes             # tables only, no questions
make discover BMC=192.0.2.50 PROTOCOL=ipmi      # no Redfish: MACs only, no disks
```

Credentials come from `secrets.env`; what is missing is asked for and not stored.

**Stage 2, from the machine itself**, booted from a RHCOS live ISO that runs in RAM. No DHCP
needed: the ISO carries the host's static network configuration, matched by MAC address.
Needs `BMnn_MAC_1` (and `_MAC_2` for bonds) and `BMnn_IP`, which stage 1 and you provide.

```sh
make discover-live NODE=master1 CONFIRM=yes     # build ISO, boot via BMC, collect, power off
```

The BMC boot needs `ISO_PUBLISH_DIR` and `ISO_URL` (the BMC fetches the ISO over http from a web
server you run; the discovery ISO is published next to `ISO_URL`). Without a web server:

```sh
make discover-live-iso NODE=master1             # boot the printed ISO file by hand (USB, BMC console)
make discover-live-gather NODE=master1          # collect once it is up
make discover-live-finish NODE=master1 CONFIRM=yes
```

It adds what no BMC knows: kernel interface names, observed `/dev/disk/by-id` paths, whether
each disk is empty, the switch and port per NIC (LLDP), **whether LACP is really negotiated and
whether both ports share one port-channel**, **which VLANs reach each port**, and whether the
gateway, MTU and DNS work on the layout you chose. The whole report is saved as
`tmp/<cluster>/discover/<host>.report.md`.

| Variation | Command |
|---|---|
| One step at a time | `make discover-live-iso NODE=x`, `make discover-live-boot NODE=x CONFIRM=yes`, `make discover-live-gather NODE=x`, `make discover-live-finish NODE=x CONFIRM=yes` |
| No BMC or no web server | `make discover-live-iso NODE=x`, boot the ISO from USB or the BMC console, then `make discover-live-gather NODE=x` |
| Stay logged in afterwards | add `KEEP=yes`; `make ssh NODE=x`; later `make discover-live-finish NODE=x CONFIRM=yes` |
| The bond or VLAN does not come up | `LIVE_LAYOUT=single-static-vlan` or `single-static` to boot on one port |
| The final address is not usable yet | `LIVE_IP=<temporary address>` |
| Ask for specific VLANs | `PROBE_VLANS="200 300-310"` (at most 64) |
| Do not send LACP on idle ports | `LACP_PROBE=no` |
| Listen longer for LLDP and VLAN traffic | `LLDP_WAIT=90` |

## 3. Render and check

| Target | Does | Output |
|---|---|---|
| `make configs` | renders `install-config.yaml` and `agent-config.yaml`, then checks them: host count against `TOPOLOGY`, duplicate addresses and MACs, leftover placeholders, rendezvous address, MTU arithmetic, disk hints | `tmp/<cluster>/ocp/` |
| `make validate-manifests` | `configs`, then `openshift-install agent create cluster-manifests` in a scratch directory. `ocp/` is not touched | pass or the installer's error |

Read the two rendered files once before building. They contain the pull secret; `tmp/` is
mode 700 and gitignored.

## 4. Build the boot media

| Target | Does | Needs |
|---|---|---|
| `make agent-image` | moves the old `ocp/` to `ocp-<timestamp>/`, stages fresh configs and the `DAY0_MANIFESTS`, builds `ocp/agent.<arch>.iso` | |
| `make publish-iso` | copies the ISO to `ISO_PUBLISH_DIR` as `ISO_NAME` and checks that `ISO_URL` serves it. The ISO holds the pull secret: serve it only where the BMCs can reach it | `ISO_PUBLISH_DIR`, optionally `ISO_URL` |
| `make unpublish-iso` | removes the published ISO (and published PXE files) again | |
| `make agent-pxe` | builds kernel, initrd and rootfs instead of an ISO; copies them to `PXE_PUBLISH_DIR` | `BOOT_ARTIFACTS_BASE_URL` |
| `make iso-password` | a copy of the ISO with a console password for `core`, to debug a boot that never reaches the network | `podman` or `coreos-installer` |
| `make prepare` | the first half of `agent-image`: preflight, render, move the old `ocp/` aside, stage configs and day-0 manifests, without building. For inspecting `ocp/` before the installer consumes it | |
| `make backup-ocp-folder` | copies `ocp/` to `ocp-<timestamp>/` | |
| `make install` | `validate dns-check agent-image publish-iso` in one go | |

## 5. Boot and watch the installation

Boot every node from the same ISO within a few minutes of each other.

```sh
make bmc-boot-iso NODE=all CONFIRM=yes       # insert ISO_URL, one-time CD boot, power on or restart (NODE=master1 for one)
make wait                                    # bootstrap-complete, then install-complete
```

Or everything from the build to the checks in one command:

```sh
make cluster CONFIRM=yes
```

`make cluster` runs the stages `build` (`make install`), `boot` (`bmc-boot-iso NODE=all`), `wait`,
`eject` (`bmc-media-eject NODE=all`), `pivot` (`slb-pivot`, only for `slb-vlan` hosts with
`SLB_PIVOT=day2`), `day2` and `verify` (`status`, `slb-check`, `mtu-check`, `nic-check`,
`smoke-test`). It prints how long each stage took. A stage that fails stops the run; the same
command continues at that stage, because every finished stage leaves a marker in
`tmp/<cluster>/run/`. `FROM=<stage>` starts at a stage (the earlier ones count as done, for when you did them by hand;
that stage and the later ones run again), `RESTART=yes` starts over, and building
an ISO by hand (`make agent-image`, `make install`) starts over too: a new ISO is a new cluster.
When some host has no `BMnn_BMC_ADDRESS` the run stops after `build` and asks you to boot the
nodes; run it again afterwards. It refuses to start a new run while the cluster in `ocp/` still
answers, unless `REINSTALL=yes`.

Reinstalling nodes that still boot their old system: a BMC that cannot set a one-time boot device
(a KVM-over-IP box behind a Redfish shim, for example) leaves the firmware booting the disk.
`make wipe-root NODE=all CONFIRM=yes` clears the boot loader and partition tables of each node's
install disk (the one the root disk hint names) over ssh and powers the node off; with nothing
bootable on the disk the firmware moves on to the virtual CD at the next start. Run
`make node-check` first: `wipe-root` refuses a node whose hint matches no disk or several.

| Target | Does |
|---|---|
| `make cluster CONFIRM=yes` | the whole run, resumable and timed (above) |
| `make wipe-root NODE=x\|all CONFIRM=yes` | clear the install disk of a node that is to be reinstalled and power it off (above) |
| `make wait` | waits for both milestones and prints the console URL and where the password is; then removes the published ISO (`KEEP_ISO=yes` keeps it) |
| `make agent-logs` | follows the installer services on the rendezvous host over ssh; works before an API exists |
| `make ssh NODE=x` | ssh to the node as `core` |
| `make ssh-pin` | start checking the nodes' ssh host keys (`make wait` does this after install-complete): each node's key is recorded in `ocp/known_hosts` at its first connection and a different key later is refused. `NODE=x` forgets that node's key, for a node that was reinstalled or replaced |
| `make status` | cluster version, nodes, machine config pools, unhealthy cluster operators |
| `make csr` | approves the pending kubelet CSRs of this cluster's hosts, twice (serving CSRs appear after client CSRs); any other pending request is listed and left alone |
| `make bmc-media-eject NODE=x CONFIRM=yes` | eject the virtual CD once the node has installed to disk |

When `make wait` finishes, copy `ocp/auth/` somewhere safe. It is the only copy of the
kubeconfig and the kubeadmin password.

## 6. BMC targets

For hosts with `BMnn_BMC_ADDRESS`; credentials from `secrets.env`.

| Read-only | |
|---|---|
| `make bmc-status` | power state of every node; proves address and credentials |
| `make inventory` | per node: model, serial, BIOS, health, CPU and memory totals, NICs, drives and volumes (the same collector as `make discover LIST=yes`) |
| `make cpus` / `memory` | sockets / DIMMs of every node |
| `make bmc-media-status` | what is in each virtual CD |

| Acts on `NODE=x`, or `NODE=all` for every host with a BMC | |
|---|---|
| `make bmc-on` | power on |
| `make bmc-off CONFIRM=yes` | force power off |
| `make bmc-restart CONFIRM=yes` | force restart |
| `make bmc-boot-cd CONFIRM=yes` | one-time boot from virtual CD at the next start |
| `make bmc-media-insert CONFIRM=yes` / `bmc-media-eject CONFIRM=yes` | insert `ISO_URL` / eject |
| `make bmc-boot-iso CONFIRM=yes` | insert, one-time CD boot, power on or restart |

## 7. Two-node with fencing (`TOPOLOGY=tnf`)

| Target | Does |
|---|---|
| `make tnf-status` | nodes, etcd operator and pacemaker status, over ssh so it works while the API is down |
| `make fencing-status` | pacemaker fencing devices (BMC password masked) |
| `make fencing-test NODE=x CONFIRM=yes` | has the peer fence the node: a real power cycle. Waits for it to boot again (`FENCE_TIMEOUT`, 1200 s) and fails if the node logged a power-button press before it went down (a BMC whose power-off is not a hard off). Do it once per node before you rely on it |

## 8. Day 2

`make day2` runs the `DAY2` list in order (default `nmstate storage registry gitops`). Each
piece is also a target of its own. Details: [docs/DAY2.md](docs/DAY2.md).

| Target | Does | Needs |
|---|---|---|
| `make nmstate` | NMState operator and instance | |
| `make storage` | the backend named by `STORAGE`: `lvms`, `odf`, `odf-tnf`, `nfs-csi`, or `none` | `BMnn_DATA_DEVICES` as `/dev/disk/by-id/...`; for `nfs-csi` instead `NFS_SERVER` and `NFS_SHARE` |
| `make storage-status` | health of that backend | |
| `make storage-wipe-check` | shows every `BMnn_DATA_DEVICES` disk (model, serial, size, what is on it) and whether `storage-wipe` would take it; `NODE=x` for one node. Changes nothing | |
| `make storage-wipe CONFIRM=yes` | wipes the `BMnn_DATA_DEVICES` disks, all nodes or `NODE=x`. Refuses mounted disks always, and disks in use or with LVM, Ceph, MD RAID or DRBD signatures unless `FORCE=yes` | disks you mean to lose |
| `make registry` | image registry on a PVC, or in an S3 bucket with `REGISTRY_STORAGE=s3` | PVC: a StorageClass (`REGISTRY_STORAGE_CLASS`; default CephFS when present, else the cluster's default), `REGISTRY_ACCESS_MODE`, `REGISTRY_SIZE`. S3: `S3_ENDPOINT`, `S3_BUCKET_NAME`, optional `S3_REGION`, `S3_CA_FILE`, `REGISTRY_REPLICAS`; `S3_ACCESS_KEY_ID` and `S3_SECRET_ACCESS_KEY` in `secrets.env` |
| `make smoke-test` | proves storage and registry by using them: a PVC on the default StorageClass that a pod writes to, an image built and pushed, then pulled and run on every other node; one throwaway namespace, removed afterwards | `SMOKE_IMAGE` (default `registry.access.redhat.com/ubi9/ubi-minimal`), `SMOKE_TIMEOUT` (300), `SMOKE_KEEP=1` |
| `make node-labels` | labels each node with its `BMnn_LABELS` (for example `topology.kubernetes.io/zone=az1`); `--overwrite`, never removes a label | `BMnn_LABELS` |
| `make virt` | OpenShift Virtualization | |
| `make auth-htpasswd` | htpasswd identity provider | `HTPASSWD_FILE` |
| `make cluster-admins` | group `cluster-admins` bound to `cluster-admin` | `CLUSTER_ADMIN_USERS` |
| `make gitops` | OpenShift GitOps and a root Application for your repository; skipped with a message when the URL is empty | `GITOPS_REPO_URL` |

**OVS balance-slb uplink** (`NET_LAYOUT=slb-vlan`), see [docs/NETWORK-LAYOUTS.md](docs/NETWORK-LAYOUTS.md):

| Target | Does |
|---|---|
| `make slb-machineconfig` | renders the MachineConfigs into `tmp/<cluster>/slb/` for review |
| `make slb-pivot CONFIRM=yes` | applies them, waits for the pools, then drains, reboots and verifies one node at a time (`scripts/slb-rollout.sh`). The switch ports must not be in a LAG |
| `make slb-rollout CONFIRM=yes` | only the per-node reboot step, for nodes that are not on balance-slb yet; resumes an interrupted pivot (a node left cordoned is checked and uncordoned). A drain that does not finish stops the run before the reboot; `SLB_DRAIN_FORCE=yes` reboots anyway. On a cluster with Ceph it also waits, before each drain, until Ceph reports no placement-group, OSD or monitor problem (`SLB_CEPH_TIMEOUT`, 1800 s; `SLB_CEPH_WAIT=no` skips) |
| `make slb-check` | verifies on every node that both bond members are real NICs, that they and `br-ex` carry `MACHINE_MTU`, and that `br-ex` has the node address |

`NIC_UNUSED` (space-separated interface names, or `BMnn_NIC_UNUSED` for one host) gives spare NICs a profile with no addressing and `MACHINE_MTU` (a cabled port at 1500 on a jumbo-frame network counts every jumbo frame as an error, and ODF alerts on any interface under 9000; list the BMC's virtual USB network card too), so NetworkManager does not take a DHCP lease on them when they get link.

**Nodes in different networks** (`BMnn_VLAN`, `BMnn_PREFIX`, `BMnn_GATEWAY`, `BMnn_NAMESERVERS`, a list in `MACHINE_NETWORK_CIDR`) and **`LOAD_BALANCER=UserManaged`** (platform `baremetal` behind a load balancer you run; `make agent-image` then patches the cluster manifests and checks the ISO, `scripts/aci-loadbalancer.sh` and `scripts/iso-check.sh`): see "Nodes in different networks" in [docs/NETWORK-LAYOUTS.md](docs/NETWORK-LAYOUTS.md).

`NIC_TSO_SG_OFF` (space-separated interface names) turns TSO and scatter-gather off on those NICs in the install config and the pivot; see "NIC offload quirks" in [docs/NETWORK-LAYOUTS.md](docs/NETWORK-LAYOUTS.md).

**Disconnected**, see [docs/DISCONNECTED.md](docs/DISCONNECTED.md):

| Target | Does |
|---|---|
| `make clients CLIENTS="ocp butane yq oc-mirror"` | adds `oc-mirror` |
| `make mirror-config` | renders the ImageSetConfiguration into `tmp/` for review |
| `make mirror` | mirrors release and operators to `MIRROR_REGISTRY` (run where the internet is reachable) |
| `make mirror-apply` | applies the generated IDMS, ITMS and CatalogSources and disables the default catalog sources |

## 9. Utilities

| Target | Does |
|---|---|
| `make update-pull-secret` | replaces the cluster's global pull secret with `PULL_SECRET_FILE`; the old one is saved in `tmp/` |
| `make generate-password` | prints a SHA-512 password hash (prompts) |
| `make clean` | removes `tmp/<cluster>` only. `ocp/`, `tmp/mirror` and `tmp/rhcos` are kept. Refuses without a `CLUSTER_NAME` or when `TMP_DIR` is outside `tmp/` |

## Recipes

**Change something and reinstall.** Edit `cluster.env`, then:

```sh
make validate-manifests && make agent-image publish-iso
make bmc-boot-iso NODE=<each node> CONFIRM=yes && make wait
```

Disks that held ODF or LVMS data must be wiped first.

**A node hangs before it joins.** `make agent-logs` while the installer runs; if the node never
reaches the network, `make iso-password`, boot that ISO and log in on the console. See
[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

**Nodes stay NotReady after install.** `make csr`.

**Check a host's switch ports before installing.**

```sh
make discover-live NODE=master1 CONFIRM=yes PROBE_VLANS="100 200"
less tmp/<cluster>/discover/master1.report.md
```

**More than one cluster.** The intended way is one clone per cluster. For a quick second
configuration in the same clone, `make ENVFILE=other.env <target>` works, but `ocp/` is shared:
finish or move one before building the other.

## Where output goes

| Path | Contents |
|---|---|
| `tmp/<cluster>/ocp/` | rendered configs (contain the pull secret); disposable |
| `tmp/<cluster>/discover/` | discovery output per host: `.env`, `.agent-config.yaml`, `.install-config.yaml`, `.report.md`, the live ISO |
| `tmp/<cluster>/slb/`, `tmp/mirror/` | rendered MachineConfigs; oc-mirror workspace |
| `tmp/rhcos/` | cached RHCOS live ISO (about 800 MB) |
| `ocp/` | installer state, the agent ISO, `auth/`. **Back it up** |
| `ocp-<timestamp>/` | the previous `ocp/` |
| `bin/` | downloaded clients |

All of these are gitignored.
