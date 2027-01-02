# OpenShift agent-based install builder

A Makefile, a handful of scripts and a set of templates that take you from one environment file to
a running bare-metal OpenShift 5 cluster with its first day-2 components:

```
cluster.env ──▶ render + check ──▶ agent ISO / PXE ──▶ boot ──▶ monitor ──▶ day-2 baseline ──▶ Argo CD
 make init       make configs        make agent-image    make bmc-boot-iso   make wait   make day2
```

It is a **starter you clone once per cluster**. You describe the cluster in `cluster.env`; nothing
else needs editing for the supported cases.

New here? Go to [QUICKSTART.md](QUICKSTART.md). Looking for a particular target? [USAGE.md](USAGE.md).

## What it covers

| Area | Choices |
|---|---|
| Topology (`TOPOLOGY`) | `sno` single node · `tnf` two-node with fencing · `tna` two-node with arbiter · `compact` three nodes · `standard` control plane plus workers (the default) |
| Host networking (`NET_LAYOUT`) | `bond-lacp-vlan` · `bond` · `slb-vlan` (OVS balance-slb) · `single-static` · `single-static-vlan` · `single-dhcp`, selectable per host |
| Hardware discovery | from the BMC (Redfish, iLO, iDRAC, IPMI): MACs, disks, virtual media · from a RHCOS live boot with static networking: interface names, by-id disks, LLDP, LACP negotiation, VLANs per port, gateway/MTU/DNS proof, saved as a Markdown report |
| Boot delivery | ISO copied to a web directory · Redfish virtual media · PXE artifacts · ISO with a console password for debugging |
| Install-time manifests (`DAY0_MANIFESTS`) | chrony · cluster network MTU · separate `/var` · spare partition · `psi=1` for Virtualization · your own files in `custom-openshift/` |
| Storage (`STORAGE`) | `lvms` · `odf` (3+ nodes) · `odf-tnf` (two-node, DRBD) · `nfs-csi` (an existing NFS export) · `none` |
| Day 2 | NMState · storage · image registry (PVC or S3 bucket) · OpenShift Virtualization · htpasswd login · OpenShift GitOps with a root Application pointing at your repository |
| Disconnected | mirror with oc-mirror v2, `imageDigestSources` and CA in the install config, generated cluster resources applied at install time |

Not covered: dual-stack or IPv6-only networking, cloud platforms, the Assisted Installer service,
adding nodes to an existing cluster. See [docs/ASSUMPTIONS.md](docs/ASSUMPTIONS.md).

## Prerequisites

- A Linux workstation with `make` (GNU Make 4+), `bash`, `curl`, `jq`, `envsubst` (gettext), `dig`,
  `openssl`, `ssh`; `ipmitool` only for BMCs without Redfish; `nmstatectl` recommended (local validation of network configs); `podman` or
  `coreos-installer`, and `uuidgen`, only for `make iso-password` and `make discover-live`.
- `make clients` downloads the rest into `bin/`: `openshift-install`, `oc`, `butane`, `yq`.
- A pull secret from <https://console.redhat.com/openshift/install/pull-secret> and an SSH key pair.
- DNS records for `api`, `api-int` and `*.apps` (required), ideally also for every node, and unused
  addresses for the two VIPs (not for single node). `make dns-check` verifies them; missing node
  records are a warning, not a failure.
- Somewhere the machines can boot the ISO from: a web server the BMCs can reach, a PXE server, or
  a USB stick.

## The flow

```sh
make init EXAMPLE=compact      # cluster.env + secrets.env from examples/
make clients                   # release-matched tools into bin/
make discover BMC=<address>    # optional: read MACs and disk serials from a BMC, per machine
make discover-live NODE=<name> CONFIRM=yes   # optional: boot a live ISO for NIC names, by-id disks, LACP/VLAN and network proof
$EDITOR cluster.env            # every CHANGEME must go
make validate dns-check        # preflight: files, tools, DNS
make validate-manifests        # render, check, and let openshift-install judge the result
make agent-image publish-iso   # build the ISO, copy it to ISO_PUBLISH_DIR
make bmc-boot-iso NODE=all CONFIRM=yes         # or NODE=<name> per node - or boot them your own way
make wait                      # bootstrap-complete, then install-complete; removes the published ISO
make status
make day2                      # nmstate, storage, registry, gitops (the DAY2 list)

make cluster CONFIRM=yes       # or: everything from `make install` on in one resumable, timed run
```

`make help` lists every target, grouped in this order. `make showconfig` prints the configuration
the Makefile sees, without reading a secret.

## Layout

```
Makefile                 target graph and order of operations; logic is in scripts/
defaults.mk              tool defaults, read by the Makefile and by the scripts
cluster.env.example      reference for every variable
examples/                working env files: sno, tnf, tna, compact, compact-multinet, standard
secrets.env.example      BMC credentials (the real secrets.env is gitignored)
templates/
  install-config.yaml.tpl, agent-config.yaml.tpl   the parts every cluster shares
  hosts/                 one agent-config host stanza per network layout
  day0/                  opt-in install-time manifests (Butane and YAML)
  nmstate-balance-slb.yml.tpl                      br-ex on an OVS balance-slb bond
  mirror/                oc-mirror ImageSetConfiguration
custom-openshift/        your own install-time manifests, copied as they are
scripts/                 rendering, checks, client download, BMC and live discovery, Redfish, storage, registry;
                         lib.sh holds what they share
postinstall/             day-2 baseline, numbered in apply order
docs/                    why it is built and ordered this way
README.md QUICKSTART.md USAGE.md   overview, first cluster step by step, every target
FINDINGS.md TODO.md      what reviews found and what was done; what is open or untested
BRANCH_OR_BUNDLE.md      handing a tagged version or a tarball to someone to test
bin/ ocp/ tmp/           generated; gitignored
```

## Where things end up

| Path | Contents | Keep? |
|---|---|---|
| `tmp/<cluster>/ocp/` | rendered `install-config.yaml` and `agent-config.yaml` (with the pull secret) | disposable, re-rendered every time |
| `tmp/<cluster>/discover/` | per-host discovery output and `<host>.report.md` | until the values are in `cluster.env` |
| `tmp/<cluster>/slb/` | rendered balance-slb MachineConfigs | disposable |
| `tmp/mirror/` | oc-mirror workspace | yes, between mirror runs |
| `tmp/rhcos/` | cached RHCOS live ISO for `make discover-live` (about 800 MB) | disposable |
| `ISO_PUBLISH_DIR` | the published agent ISO. **It holds the pull secret** (and BMC credentials for two-node with fencing) | no: `make wait` removes it after install-complete, `make unpublish-iso` at any time |
| `ocp/` | installer state, the ISO, **`auth/kubeconfig` and `auth/kubeadmin-password`** | yes, it is the only copy; back it up outside the clone |
| `ocp-<timestamp>/` | the previous `ocp/`, moved aside when you rebuild | until you are sure |
| `bin/` | downloaded clients | disposable |

All of them are gitignored. `cluster.env` is not: it holds no secrets and is meant to be committed in
your per-cluster clone.

## Documentation

| Document | Answers |
|---|---|
| [QUICKSTART.md](QUICKSTART.md) | How do I get a cluster, step by step? |
| [USAGE.md](USAGE.md) | What does each target do, what does it need, where does its output go? |
| [docs/DESIGN.md](docs/DESIGN.md) | Why is it put together this way? |
| [docs/ORDERING.md](docs/ORDERING.md) | Why does each step come before the next? |
| [docs/ASSUMPTIONS.md](docs/ASSUMPTIONS.md) | What does it take for granted, and what has not been tested? |
| [docs/OPINIONS.md](docs/OPINIONS.md) | Which choices are opinions, and how do I change them? |
| [docs/TOPOLOGIES.md](docs/TOPOLOGIES.md) | What does each `TOPOLOGY` generate and require? |
| [docs/NETWORK-LAYOUTS.md](docs/NETWORK-LAYOUTS.md) | Which `NET_LAYOUT` fits my switch ports? What is balance-slb? |
| [docs/DISCOVERY.md](docs/DISCOVERY.md) | How do I get MACs, interface names and disk identities from a BMC or a live boot? Is LACP on, which VLANs reach a port? |
| [docs/DAY2.md](docs/DAY2.md) | What does each day-2 target do, and what is left to GitOps? |
| [docs/DISCONNECTED.md](docs/DISCONNECTED.md) | How do I install from a mirror registry? |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | It did not work. Now what? |
| [BRANCH_OR_BUNDLE.md](BRANCH_OR_BUNDLE.md) | How do I hand a fixed version to someone to test: a tagged clone or a tarball? |

## Safety rails

- Targets that power-cycle a machine, wipe a disk or reconfigure node networking refuse to run
  without `CONFIRM=yes` on the command line.
- `KUBECONFIG` is pinned to `ocp/auth/kubeconfig`. A kubeconfig exported in your shell for another
  cluster is ignored.
- Rebuilding never deletes `ocp/`; it is moved to `ocp-<timestamp>/`.
- Secrets are read from files at the moment they are needed and are never printed, templated or
  written outside `tmp/` and `ocp/`.

## License

Copyright 2026 The openshift-agent-builder authors. Apache License 2.0, see [LICENSE](LICENSE). Third-party files are listed in [NOTICE](NOTICE). Provided as is, without warranty: several targets
power-cycle machines and wipe disks, and what they act on is whatever your `cluster.env` names.
