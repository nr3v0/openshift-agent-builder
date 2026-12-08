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

- BMC certificates are verified unless `BMC_CERT_VERIFICATION=Disabled` (S2). A BMC with its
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
| S2 | med | `redfish.sh` rf(), `discover.sh` | `curl -k` always; `BMC_CERT_VERIFICATION` only reaches the fencing stanza; `http://` BMC accepted | honour the setting, `BMC_CA_FILE`, warn on http | checked | fixed: `BMC_CERT_VERIFICATION` and `BMC_CA_FILE` honoured by every BMC call; http warned. BEHAVIOUR CHANGE: self-signed BMCs now need `Disabled` |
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
