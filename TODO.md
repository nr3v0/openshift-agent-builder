# TODO

Outstanding items. IDs starting with S or Q are from the review in [FINDINGS.md](FINDINGS.md),
where each has its detail; T items are tests that have not been run; E items are features not
built yet.

## Open findings

| ID | Item | Note |
|---|---|---|
| S4 | `oc-mirror`, `butane` and `yq` are downloaded without a checksum; `yq` and `butane` are "latest"; the `coreos-installer` image is an unpinned tag | verify `oc-mirror` against the sum file already fetched; pin the others |
| S12 | the vendored NFS CSI manifests name upstream images by tag | decision pending: pin by digest in the manifests |
| Q4 | day-2 Subscriptions name the `redhat-operators` catalog; after `make mirror-apply` the mirrored catalog may have another name | unverified; needs a disconnected test |
| Q6 | a `NIC_TSO_SG_OFF` name that matches no interface is ignored without a warning | names must be the agent-config interface names (`BMnn_NIC_1` / `_NIC_2`) |
| Q7 | `make dns-check` may end without a message when the DNS server is unreachable | not reproduced |

## Features

| ID | Item | Note |
|---|---|---|
| E1 | `ISO_SERVE=yes`: the builder serves the ISO itself, with a temporary web server on this workstation for as long as the BMC needs it, so no NAS or docroot is needed (`ISO_PUBLISH_DIR` / `ISO_URL` stay the default) | Proposed 2026-12-17. Removes the hardest prerequisite for a one-machine test. Catches: the BMC network must reach this workstation; for an install it must stay up until the ISO has been read; plain http unless a certificate is supplied (the agent ISO holds the pull secret, so bind to the BMC-facing address only and stop the server after boot). Publishing stays in the builder, not in a Redfish shim: BMCs take a URL through `InsertMedia`, whatever implements it |

## Not tested yet

| ID | Item | Needs |
|---|---|---|
| T1 | `bmc-boot-iso`, `bmc-media-insert`, `bmc-media-eject` and the power targets since they moved to the shared Redfish transport | a machine that may be power-cycled |
| T2 | `make discover-live` end to end since the same rework (the ISO build was run; boot, gather and finish were not); `LIVE_PASSWORD=yes` console login (the ignition change was checked, not a boot) | the same |
| T3 | `make slb-rollout`: resuming after an interruption, and stopping on a failed drain | a cluster on the `slb-vlan` layout |
| T4 | `make storage-wipe` and `storage-wipe-check` with the in-use checks | a cluster with spare disks |
| T5 | `make csr` | a cluster with pending node CSRs |
| T6 | `make nmstate`, `virt`, `gitops` since they moved into `scripts/day2-operator.sh` | a cluster |
| T13 | ssh host key checking against real nodes: `make wait` creating `ocp/known_hosts`, and `make ssh-pin NODE=x` after a single-node reinstall (tested against a local ssh server only) | a cluster |
| T14 | the Ceph wait in `make slb-rollout` during a real rollout on ODF (two-node and 3+ nodes) | a cluster with ODF on `slb-vlan` |
| T15 | `cnv-psi` through an install, then Virtualization installed: no MachineConfig rollout should follow | an install that will run Virtualization |
| T16 | `make fencing-test` with the power-button check, against a BMC that powers off hard and, if available, one that does not | a two-node with fencing cluster |
| T17 | `NIC_UNUSED` at `MACHINE_MTU` on a node, including a BMC virtual USB network card | hardware with spare ports at MTU 9000 |
| T18 | `SLB_MEMBER_MATCH=mac` applied on a node (rendering and `nmstatectl gc` pass): both members join the bond, and still do after a NIC is moved to another port | a node on the `slb-vlan` layout |
| T19 | `make mtu-check MEMBERS=yes` on an OVS balance-slb bond and on the install-time active-backup bond, including a member whose path is dead | nodes on a bond |
| T20 | `make wipe-root`: the firmware falls through to the virtual CD at the next start | a node that may be reinstalled |
| T21 | `make cluster` end to end, a resume after a failed stage, and `NODE=all` on the BMC targets | an install |
| T22 | Nodes in different networks with `LOAD_BALANCER=UserManaged` (L17-L20): an install, the balance-slb pivot with per-node VLANs, `make node-labels`, `make mtu-check` with per-node gateways, `discover-live` on a node with its own VLAN | an install behind an external load balancer |
| T7 | `NIC_UNUSED`; `NIC_TSO_SG_OFF` at MTU 1500 | hardware with spare ports; a cluster at MTU 1500 |
| T8 | two-node with arbiter beyond config validation; `SLB_PIVOT=day0`; `STORAGE=odf` | an install |
| T9 | PXE boot end to end; `make iso-password` against a 5.0 ISO | a test machine |
| T10 | `make mirror` / `make mirror-apply`, including an exact `RELEASE_VERSION` (the `minVersion` / `maxVersion` pin from Q5); `REGISTRY_STORAGE=s3` | a mirror registry; an S3 store that accepts registry pushes |
| T11 | discovery cases seen only in simulation: other layouts, a switch without LACP, `PROBE_VLANS`, IPMI, other BMC types | other hardware |
| T12 | single-node and two-node-with-fencing installs, two-node ODF and LVMS, re-run from this repository | hardware |

## Not planned

- Dual-stack and IPv6-only networking (see docs/ASSUMPTIONS.md).
