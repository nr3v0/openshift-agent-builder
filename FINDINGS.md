# Findings

Things found in this repository and what was done about each. IDs are stable: an item keeps its ID
when it is fixed or dropped. What is still open is also listed in [TODO.md](TODO.md).

## Review of 2026-12-08: security, duplicates, bad patterns

Scope: every tracked file of `main` at commit `59f3511`, and the history of all 16 commits. Two
independent read-only reviews (one for security, one for duplicated logic, bad patterns and stale
docs), then the findings were checked against the code.

How to read the tables:

- **Check**: "checked" = confirmed against the code after the review; "reported" = the reviewer's
  finding, not re-checked before fixing; "not reproduced" = tried, and it did not happen.
- **Status**: "fixed" = changed in the pull request that added this file; "open" = not changed.

No secret was found: no credential, key, private hostname or address, real MAC or serial number
in any tracked file or anywhere in the history.

Fixes that change behaviour for an existing clone:

- BMC certificates are verified unless `BMC_CERT_VERIFICATION=false` (S2; the value was `Disabled` before it became true/false, and `Enabled`/`Disabled` are still read). A BMC with its
  factory self-signed certificate needs that line, or `BMC_CA_FILE`.
- `BMnn_VMEDIA` is required by the virtual-media targets; the guessed default is gone (Q23).
- `bmc-boot-cd`, `bmc-media-insert` and `bmc-media-eject` need `CONFIRM=yes` (S5).
- `make wait` removes the published ISO after install-complete; `KEEP_ISO=yes` keeps it (S1).
- `make csr` approves only the kubelet requests of the hosts in the env file (S13).
- `make storage-wipe` needs `FORCE=yes` for a disk in use or with LVM, Ceph, MD RAID or DRBD
  signatures (S6).
- With `STORAGE=odf-tnf`, `make storage` needs `CONFIRM=yes` (or `DRBD_SETUP_SHA256`) before it
  runs the operator's DRBD setup script on the workstation (S3).
- After install-complete, ssh to a node refuses a host key that differs from the one recorded in
  `ocp/known_hosts`; `make ssh-pin NODE=x` after reinstalling a single node (S8).
- A `TMP_DIR` inherited from the shell environment is ignored (S11).
- `make inventory` output comes from the discovery collector and looks different (Q17).

What the fixes were tested with, and what they were not, is in
[docs/ASSUMPTIONS.md](docs/ASSUMPTIONS.md) ("What has and has not been tested").

## Security (S)

| ID | Sev | Where | Finding | Fix | Check | Status |
|---|---|---|---|---|---|---|
| S1 | high | Makefile `publish-iso`, `agent-pxe`; examples | Agent ISO (pull secret inside) published world-readable, `http://` examples, never removed, not documented as a secret. Whether it also holds fencing BMC credentials is unverified. | `unpublish-iso`, tight mode, document, prefer https | checked | fixed: `unpublish-iso`, `make wait` removes the ISO (KEEP_ISO=yes), docs; example URLs still http with a warning |
| S2 | med | `redfish.sh` rf(), `discover.sh` | `curl -k` always; `BMC_CERT_VERIFICATION` only reaches the fencing stanza; `http://` BMC accepted | honour the setting, `BMC_CA_FILE`, warn on http | checked | fixed: `BMC_CERT_VERIFICATION` and `BMC_CA_FILE` honoured by every BMC call; http warned. BEHAVIOUR CHANGE: self-signed BMCs now need `false` (was `Disabled`; the old values are still accepted) |
| S3 | med | `day2-storage.sh:155-157` | odf-tnf: script from a cluster ConfigMap is executed on the workstation unchecked (may be the vendor procedure; unverified) | show sha256, require CONFIRM | checked | fixed: prints sha256, needs CONFIRM=yes or matching `DRBD_SETUP_SHA256` |
| S4 | med | `get-clients.sh:53-68`; coreos-installer image tag | oc-mirror, butane, yq not checksum-verified; yq/butane "latest"; image tag unpinned | verify oc-mirror from fetched sums; pin the rest | checked | open |
| S5 | med | Makefile `bmc-boot-cd`, `bmc-media-insert`, `bmc-media-eject`, `bmc-on` | no `CONFIRM=yes`; armed CD boot makes the next reboot start the installer | require CONFIRM on the first three | checked | fixed: CONFIRM=yes on bmc-boot-cd, bmc-media-insert, bmc-media-eject (bmc-on left unguarded, documented) |
| S6 | med | `storage-wipe`, `wipe-disk.sh` | no NODE scope; in-use check misses raw-consumed disks | NODE=, show model/serial, refuse holders/signatures | reported | fixed: NODE=, `storage-wipe-check`, host mount table, FORCE=yes for in-use / signature disks |
| S7 | low | Makefile:220 | `ocp/` mode 755 | chmod 700 | reported | fixed |
| S8 | low | Makefile:52 | ssh host key checking off for cluster nodes too | per-cluster known_hosts, accept-new | checked | fixed: `ocp/known_hosts`, created by `make wait` or `make ssh-pin`; keys recorded at first connection, a changed key refused; `make ssh-pin NODE=x` forgets one. Not checked: before install-complete, and the discovery live ISO |
| S9 | low | Makefile include; NODE=; `discover-common.sh:116-137` | env file is code; values and NODE unvalidated; BMC-reported strings written unescaped | strict validation, restrict characters, document | reported | fixed: validate.sh shapes, make-level NODE check, discovery output sanitised, documented |
| S10 | low | `check-config.sh:22-23` | placeholder check echoes matching lines (a password with `${`). Same as Q13. | line numbers only / strip secret fields | checked | fixed: secret fields stripped before the placeholder check |
| S11 | low | Makefile:41, 581 | `TMP_DIR` from environment reaches `rm -rf`; no env file -> `clean` removes all of `tmp/`. Same as Q11. | guard clean | checked | fixed: env TMP_DIR ignored, clean guarded |
| S12 | low | nfs-csi manifests | upstream images by tag, privileged (inherent) | pin by digest | reported | open: decision pending. A tag can be moved to another image, a digest cannot; pinning means six digests to update at every driver bump. The Red Hat images set through `NFS_CSI_*` are already pinned by digest in the env file |
| S13 | low | Makefile `csr` | approves every pending CSR | only this cluster's node names | checked | fixed: scripts/csr-approve.sh |

## Quality (Q)

| ID | Kind | Where | Finding | Check | Status |
|---|---|---|---|---|---|
| Q1 | bug | `slb-rollout.sh:33,51` | resume fails: `settled()` wants STATUS exactly `Ready`, a cordoned node is `Ready,SchedulingDisabled`; an already-pivoted node is skipped and never uncordoned | checked | fixed |
| Q2 | bug | Makefile | no `.NOTPARALLEL`; `-j` breaks prerequisite order (ISO can be built without day-0 manifests) | checked | fixed (.NOTPARALLEL) |
| Q3 | bug | `render-install-config.sh:104-108` | explicit `INSTALL_CONFIG_PATCH` that is unreadable is silently skipped | checked | fixed |
| Q4 | bug? | `postinstall/**/subscription.yaml` | `source: redhat-operators` hard-coded; after `mirror-apply` the catalog may have another name (unverified) | reported | open |
| Q5 | bug | `templates/mirror/imageset-config.yaml.tpl:12,15` | exact `RELEASE_VERSION` (5.0.1) gives channel `stable-5.0.1` and catalog tag `v5.0.1` | checked | fixed (after the review PR): the template uses `RELEASE_MINOR`; an exact version is pinned with `minVersion` / `maxVersion`. Rendered output checked; not run through `oc-mirror` (T10) |
| Q6 | bug | `render-agent-config.sh:44-47`, `gen-slb-machineconfig.sh:43-45` | `NIC_TSO_SG_OFF` name matching no interface is silent | reported | open |
| Q7 | bug? | `dns-check.sh:36,38` | unreachable DNS server may end the script with no message | not reproduced | open (not reproduced) |
| Q8 | bug | Makefile:254, `discover-live.sh:166` | `curl -w '%header{}'` needs curl >= 7.84 (RHEL 9 has 7.76; unverified from memory) | reported | fixed; confirmed in a RHEL 9.9 container: curl 7.76.1 prints `%header{content-length}` literally |
| Q9 | bug | `discover-live.sh:185-193` | `do_finish` prints success whatever eject / power-off returned | checked | fixed |
| Q10 | bug | Makefile `inventory`, `cpus`, `memory`, `bmc-media-status` | only the last node's exit status counts; no hosts -> silently nothing | reported | fixed (bmc_each) |
| Q11 | bug | = S11 | plus DISCONNECTED.md vs USAGE.md disagree on what clean removes | checked | fixed with S11 |
| Q12 | doc | README.md:49-52, QUICKSTART.md:73/82 | `make discover-live` listed before `make clients`, which it needs | checked | fixed |
| Q13 | bug | = S10 | | checked | fixed with S10 |
| Q14 | bug | = S4 | butane URL fixed to `openshift-v4` | checked | open (= S4) |
| Q15 | bug | `render-install-config.sh` | `PLATFORM=none` accepted for tnf | reported | fixed |
| Q16 | bug | `slb-rollout.sh:56` | failed drain is logged and the node rebooted anyway, undocumented | checked | fixed (stops; SLB_DRAIN_FORCE=yes) |
| Q17 | dup | `redfish.sh` / `discover.sh` | two Redfish clients, two URL parsers; `inventory` lacks the HPE Smart Array handling | reported | fixed: one transport in lib.sh; `make inventory` uses the discover collector |
| Q18 | dup | Makefile:251-255, 412-415 / `discover-live.sh:163-182` | publish and boot sequences twice | reported | fixed: `redfish.sh boot-iso`, lib `publish_iso` |
| Q19 | dup | Makefile / `day2-*.sh` | wait/retry helpers five times; `slb-check`, `validate` inline in the Makefile | reported | fixed: lib wait_for / wait_crd / apply_retry; validate.sh, slb-check.sh, day2-operator.sh |
| Q20 | dup | Makefile:65, mtu-check, nic-check, slb-rollout, dns-check | ssh address computed four ways; only dns-check handles an FQDN hostname | reported | fixed: lib host_addr / host_fqdn; ssh-node.sh |
| Q21 | dup | several | repeated yq/jq fragments; coreos-installer wrapper twice with different SELinux handling | reported | fixed |
| Q22 | dup | `templates/hosts/` | slb-vlan and bond-lacp-vlan nearly identical; `single-dhcp` sets no MTU (intended?) | reported | by design: the two bond templates are meant to be near-identical and stay separate; `single-dhcp` now sets MTU |
| Q23 | dup | several | divergent defaults: `BMC_CERT_VERIFICATION`, `REGISTRY_SIZE`, `STORAGE`, 32-host limit, discover out dir, guessed VMEDIA path | reported | fixed: defaults.mk; no guessed VMEDIA (BEHAVIOUR CHANGE: BMnn_VMEDIA required) |
| Q24 | doc | `cluster.env.example`, USAGE.md | variables read but not listed (`REGISTRY_ACCESS_MODE`, `DNS_CHECK_SERVER`, ...); trailing comment at line 225 | reported | fixed |
| Q25 | doc | Makefile:471, USAGE.md:178 | registry StorageClass default described three ways | reported | partly fixed with Q24/Q28 (Makefile help, USAGE, script header now agree) |
| Q26 | doc | USAGE.md:18 | "CONFIRM=yes for anything that powers a machine" is broader than the code (see S5) | checked | fixed with S5 |
| Q27 | doc | ASSUMPTIONS.md:51; `examples/compact.env:32` | four examples ship `CHANGEME` serials, so "every example passes check-config" is not literally true; compact example uses untested `SLB_PIVOT=day0` | checked | fixed: ASSUMPTIONS wording; compact example uses SLB_PIVOT=day2 |
| Q28 | doc | README, USAGE, Makefile help | small drifts (output tables, `uuidgen`, iso-password "needs podman", discover-live options) | reported | fixed |
| Q29 | cleanup | several | 2 shellcheck warnings, `p-%` in .PHONY, lib.sh mode, dead branch, `SSH_OPTS` word splitting, fixed `sleep 30`, jq used before checked | reported | fixed |

Found consistent: `.PHONY` and `make help` vs USAGE.md; every script, template and manifest is
referenced; no namespace conflicts; no channel pins; secrets never via envsubst or argv; `secrets.env`
never sourced; rendered configs under umask 077; power-off / restart / wipe need `CONFIRM=yes`; Argo CD
prune off.

## Lessons from other clusters, 2026-12-16

Things learned on clusters built from older copies of this tooling, checked against this
repository. Status "open" = not changed here yet; "fixed" = changed in the pull request that added the fix; "covered" = the repository already handles it;
"not applicable" = this repository does not do the thing that went wrong.

| ID | Kind | Lesson | Gap here | Status |
|---|---|---|---|---|
| L1 | bug | A cabled but unused port at MTU 1500 on a jumbo-frame network counts every jumbo frame as a receive error (`rx_oversize_pkts_phy`; `NodeNetworkReceiveErrs` goes pending in bursts), and ODF's `ODFNodeMTULessThan9000` alert fires for any interface under 9000, including the BMC's virtual USB network card (`cdc_ether`) | `NIC_UNUSED` gives spare ports a profile with no MTU (`scripts/render-agent-config.sh`), so they stay at 1500 | fixed: `NIC_UNUSED` profiles carry `MACHINE_MTU`; docs name the BMC USB NIC |
| L2 | bug | On two-node ODF, draining a node right after the other one rebooted can deadlock: Ceph wrote only to the drained node's OSD while the peer was down, the drain evicts that OSD, placement groups go `down`, RBD volumes cannot unmap, the drain never finishes. Uncordon alone does not help while the node's `desiredDrain` annotation is set | `slb-rollout.sh` `settled()` waits for nodes, etcd and the API server only, not for every placement group to be `active+clean`, before it drains the next node | fixed: `ceph_settled` in lib.sh; `slb-rollout` waits for Ceph before each drain (`SLB_CEPH_TIMEOUT`, `SLB_CEPH_WAIT=no`); DAY2 "Rebooting nodes on two-node ODF", TROUBLESHOOTING recovery |
| L3 | doc | OpenShift Virtualization's autopilot adds MachineConfigs with the kernel argument `psi=1` after install, which reboots every node in turn. On two nodes that rollout set off L2 | DAY2 `virt` does not mention it; no day-0 option to ship `psi=1` at install. Seen on 4.22; not yet checked for 5.0 | fixed: day-0 manifest `cnv-psi` (the autopilot's two MachineConfigs, same names and content); documented in DAY2 virt. Confirmed on 5.0.4 with Virtualization 5.0.0 |
| L4 | doc | With `hard` NFS mounts, every read and write on every node hangs (about two minutes seen) while the NFS server applies an export change; pods wait rather than fail | `docs/DAY2.md` nfs-csi section does not say so | fixed: DAY2 nfs-csi notes on `hard` mounts and server pauses |
| L5 | doc | The nfs-csi controller can move to any node, so the export must allow read-write from every node address, not only the one that ran it first | covered: `docs/TROUBLESHOOTING.md` (read-only file system) says to allow the machine network | covered |
| L6 | doc | `podman run` on a node without `--network=host` creates a `cni-podman0` bridge at MTU 1500, which trips the ODF MTU alert | no doc mention; the repository runs nothing with podman on nodes | fixed: TROUBLESHOOTING "Working on a node" |
| L7 | doc | A BMC whose Redfish `ForceOff` is carried out as a power-button press makes a fenced node start a graceful shutdown before power is cut. Check after a fencing test: the fenced node's previous boot journal must not contain `Power key pressed` | `make fencing-test` and `docs/TOPOLOGIES.md` do not mention the check | fixed: `scripts/fencing-test.sh` waits for the node and fails on `Power key pressed` in the previous boot; TOPOLOGIES, TROUBLESHOOTING |
| L8 | - | The web console's Alertmanager receiver form writes `slack_api_url` back and crash-loops Alertmanager when the config uses `slack_api_url_file` | the repository ships no Alertmanager config | not applicable |
| L9 | - | `coreos-installer` 0.21 rejects Ignition spec 3.5.0 | discovery writes spec 3.3.0; the container image is unpinned (S4). Relevant only if S4 pins an old version | not applicable |
| L10 | - | ODF's DRBD setup leaves the image registry on emptyDir | covered: `day2-registry.sh` clears `emptyDir` when it sets PVC or S3 storage | covered |
| L11 | - | Pruning rendered MachineConfigs strands a node that was installed but never joined | adding nodes is out of scope (docs/ASSUMPTIONS.md) | not applicable |

## Lessons from a rebuild, 2027-01-01

From rebuilding a three-node `slb-vlan` cluster on small machines with USB NICs and KVM-over-IP
boxes behind a Redfish shim. Status as in the table above; "written, not proven" = the change is
in the repository and its test is listed in [TODO.md](TODO.md).

| ID | Kind | Lesson | Gap here | Status |
|---|---|---|---|---|
| L12 | bug | USB NICs moved to another USB port came back under another kernel name. The balance-slb state names its members by kernel name, so each node ran on one uplink, and NetworkManager gave the renamed NIC a default DHCP profile on the untagged network: a second default route, and the nodes stopped answering on their own addresses from hosts on that network | members were matched by name only; nothing compared the env file with the nodes before an install | written, not proven: `SLB_MEMBER_MATCH=mac` (T18); `make node-check` (run against two nodes) |
| L13 | bug | Full-size packets were dropped by a small switch between the nodes and the switch the nodes appeared to be on. LLDP named the upstream switch and the same port for every NIC, because the one in between forwards LLDP frames. At MTU 9000 etcd and the API never came up after a cold start, while ping and short ssh commands worked | `mtu-check` proved one bond member per node; nothing pointed at a hidden switch | fixed: `node-check` warns when several NICs report one switch port; `mtu-check MEMBERS=yes` written, not proven (T19) |
| L14 | doc | On such a path ssh itself fails: the default key exchange does not fit in a standard packet, logins stall, and sshd then refuses the client for minutes. It looks like a dead node | every script used the default ssh options | fixed: `NODE_SSH_OPTS`, TROUBLESHOOTING "Working on a node" |
| L15 | bug | A Redfish shim in front of a KVM-over-IP box cannot set a one-time boot device, and the firmware boots the disk first, so `bmc-boot-iso` restarted the old system | no way to make an installed node boot the virtual CD without keystrokes on the console | written, not proven: `make wipe-root` (T20) |
| L16 | design | A rebuild was about fifteen commands typed one after the other, three of them once per node, with the order kept in the operator's head | only a few targets said what came next; BMC targets took one node; no single entry point | fixed: `▶ next:` on every target with `make check-next`; `NODE=all`; `make cluster` written, not proven end to end (T21) |

## Nodes in different networks, 2027-01-01

From preparing a three-node cluster with one node per routed network behind an external HAProxy.
Verified against `openshift-install` 5.0.1 and the assisted-service commit it pins
(`f50c5b20c7e1`); nothing here has been through a real install yet ([TODO.md](TODO.md) T22).

| ID | Kind | Lesson | Gap here | Status |
|---|---|---|---|---|
| L17 | design | Every network value was cluster-wide (`MACHINE_VLAN`, `MACHINE_PREFIX`, `GATEWAY`, `NAMESERVERS`, one `MACHINE_NETWORK_CIDR`), in the host templates, the balance-slb pivot, `mtu-check` and `discover-live` | `BMnn_VLAN`, `BMnn_PREFIX`, `BMnn_GATEWAY`, `BMnn_NAMESERVERS` replace them per node; `MACHINE_NETWORK_CIDR` takes a list; `check-config.sh` checks addresses against the networks and gateways against subnets | written; rendered and accepted by the installer, not installed |
| L18 | bug (installer) | `openshift-install agent` 5.0 accepts `platform.baremetal.loadBalancer.type: UserManaged` and drops it: the AgentClusterInstall gets the VIPs but no `spec.loadBalancer` (issue 10108, fixed in 5.1 by PR 10558). The node then registers a cluster with its own load balancer. Managed VIPs outside the first machine network are rejected by the installer, so there is no way to several networks without this | `LOAD_BALANCER=UserManaged`; `scripts/aci-loadbalancer.sh` creates the cluster manifests, sets the field, and `agent create image` reads them back (it keeps the field; host hints, roles and extra manifests survive, checked in the ISO); `scripts/iso-check.sh` refuses an ISO without it | written; proven up to the ISO |
| L19 | bug (late failure) | With a user-managed load balancer the install service wants each VIP inside one of the machine networks (`VerifyVipWithMachineNetworkList`); the installer does not check it. A balancer in its own network passes the ISO build and fails on the node | the balancer's network is listed in `MACHINE_NETWORK_CIDR`; `check-config.sh` fails otherwise, and allows `VIP_API` = `VIP_INGRESS` only for `UserManaged` | written; not installed |
| L20 | gap | Nothing labelled nodes, and zones are the point of separate networks | `BMnn_LABELS`, `make node-labels` | written; not run against a cluster |

## Testing a clone, 2026-12-16

Found while testing a clone at `v0.1.0`; pulled back here.

| ID | Kind | Where | Finding | Status |
|---|---|---|---|---|
| D1 | bug | `scripts/discover.sh` protocol probe | A BMC whose Redfish service root took 11 s, then more than 15 s, to answer after idling (0.02 s once warm) timed out against the 15 s probe. A timeout was taken to mean "no Redfish", so `make discover BMC=https://host:port` tried IPMI on port 623 and reported `Unable to establish IPMI v2 / RMCP+ session`, hiding the real cause | fixed: the probe waits `RF_PROBE_TIMEOUT` (30 s) and retries once on a timeout; an address with a scheme or a port no longer falls back to IPMI; curl's reason is printed |
| D2 | config | the clone's `secrets.env` | the BMC under test answered HTTP 401 to `BMC_USER` / `BMC_PASS` | not applicable here: a credential issue in that clone, not a builder bug |
| D3 | bug | `make discover-live` | With `ISO_PUBLISH_DIR` and `ISO_URL` unset, the ISO step built the ISO and said "boot it yourself, then discover-live-gather", then the boot step stopped with `ISO_URL is not set`: two contradicting messages, after a full ISO build. Nothing was powered | fixed: `discover-live-confirm` checks both before anything is built and names the manual path (`discover-live-iso`, boot by hand, `discover-live-gather`) |
| D4 | network | discovery ISO on a test clone, `slb-vlan` | Live ISO booted; the console showed `bond0` DOWN with both ports `disconnected`, later `vlan50` failing with `ip-config-unavailable` four times in a row as soon as `bond0` got carrier. Cause: the node's address (`BMnn_IP`, also `AGENT_RENDEZVOUS_IP`) was already in use on that VLAN by the workstation itself, so NetworkManager's IPv4 duplicate-address detection refused it. (While the bond had no carrier there was no one to conflict with, which is why the address showed up at first.) MTU 9000 was ruled out: the same hardware ran an installed cluster at 9000. Why both ports were `disconnected` on the first screen is not fully explained; they attached once retried | cause found: the clone's address plan. Builder gap: nothing checks that the planned node addresses are free (D5) |
| D5 | gap | `make validate` / `discover-live-iso` / `agent-image` | No check that `BMnn_IP`, `AGENT_RENDEZVOUS_IP` and the VIPs are unused before a boot. A conflict shows up only on the node's console as `ip-config-unavailable` | open: proposed check: fail if an address is local to the workstation (`ip route get` says `local`), warn if it answers ping/ARP before the node is booted |
