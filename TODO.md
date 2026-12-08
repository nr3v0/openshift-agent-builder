# TODO

Outstanding items. IDs starting with S or Q are from the review in [FINDINGS.md](FINDINGS.md),
where each has its detail; T items are tests that have not been run.

## Open findings

| ID | Item | Note |
|---|---|---|
| S4 | `oc-mirror`, `butane` and `yq` are downloaded without a checksum; `yq` and `butane` are "latest"; the `coreos-installer` image is an unpinned tag | verify `oc-mirror` against the sum file already fetched; pin the others |
| S12 | the vendored NFS CSI manifests name upstream images by tag | decision pending: pin by digest in the manifests |
| Q4 | day-2 Subscriptions name the `redhat-operators` catalog; after `make mirror-apply` the mirrored catalog may have another name | unverified; needs a disconnected test |
| Q5 | an exact `RELEASE_VERSION` such as 5.0.1 makes the mirror config ask for channel `stable-5.0.1` and catalog tag `v5.0.1` | confirmed bug; use `5.0` for mirroring until fixed |
| Q6 | a `NIC_TSO_SG_OFF` name that matches no interface is ignored without a warning | names must be the agent-config interface names (`BMnn_NIC_1` / `_NIC_2`) |
| Q7 | `make dns-check` may end without a message when the DNS server is unreachable | not reproduced |

## Not tested yet

| ID | Item | Needs |
|---|---|---|
| T1 | `bmc-boot-iso`, `bmc-media-insert`, `bmc-media-eject` and the power targets since they moved to the shared Redfish transport | a machine that may be power-cycled |
| T2 | `make discover-live` end to end since the same rework (the ISO build was run; boot, gather and finish were not) | the same |
| T3 | `make slb-rollout`: resuming after an interruption, and stopping on a failed drain | a cluster on the `slb-vlan` layout |
| T4 | `make storage-wipe` and `storage-wipe-check` with the in-use checks | a cluster with spare disks |
| T5 | `make csr` | a cluster with pending node CSRs |
| T6 | `make nmstate`, `virt`, `gitops` since they moved into `scripts/day2-operator.sh` | a cluster |
| T13 | ssh host key checking against real nodes: `make wait` creating `ocp/known_hosts`, and `make ssh-pin NODE=x` after a single-node reinstall (tested against a local ssh server only) | a cluster |
| T7 | `NIC_UNUSED`; `NIC_TSO_SG_OFF` at MTU 1500 | hardware with spare ports; a cluster at MTU 1500 |
| T8 | two-node with arbiter beyond config validation; `SLB_PIVOT=day0`; `STORAGE=odf` | an install |
| T9 | PXE boot end to end; `make iso-password` against a 5.0 ISO | a test machine |
| T10 | `make mirror` / `make mirror-apply`; `REGISTRY_STORAGE=s3` | a mirror registry; an S3 store that accepts registry pushes |
| T11 | discovery cases seen only in simulation: other layouts, a switch without LACP, `PROBE_VLANS`, IPMI, other BMC types | other hardware |
| T12 | single-node and two-node-with-fencing installs, two-node ODF and LVMS, re-run from this repository | hardware |

## Not planned

- Dual-stack and IPv6-only networking (see docs/ASSUMPTIONS.md).
