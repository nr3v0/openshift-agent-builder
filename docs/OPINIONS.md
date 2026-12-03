# Opinions

Choices in this builder that are judgement, not necessity. Each has a reason, and each can be
changed; this page says where.

| # | Opinion | Why | To change it |
|---|---|---|---|
| 1 | **Disks are named by serial, WWN or `/dev/disk/by-*`, never `sdX`/`nvmeXnY`.** | Kernel names follow probe order and change across boots and firmware updates. A wrong root disk destroys data. | `BMnn_ROOT_DEVICE=/dev/sda` is accepted as a last resort for the install disk. Data devices must be `by-*` paths; the check is in `scripts/day2-storage.sh`. |
| 2 | **No defaults for site values.** | A default hides a typo until the cluster is up with the wrong value. | Add `VAR ?= value` to the Makefile's tool-defaults block if you run many similar clusters. |
| 3 | **`cluster.env` is committed; secrets are not.** | The env file is the cluster's record. Secrets in git stay in git forever. | Nothing to change; keep secrets in `secrets.env` or point `SECRETS_FILE` at a file from your secret manager. |
| 4 | **Destructive targets need `CONFIRM=yes`.** | Shell history and tab completion make destructive commands too easy to repeat. | Remove `require_confirm` from a target. Please do not. |
| 5 | **Operator Subscriptions do not pin a channel.** | OLM then follows the package's default channel for the cluster's release, so the same file works across releases. A pinned channel is the first thing to break on upgrade. | Add `channel:` to the Subscription. ODF can be pinned with `ODF_CHANNEL` because its two-node guide asks for it. |
| 6 | **Operators from Red Hat catalogs update automatically; anything else should be `Manual`.** | The baseline operators are tested with the platform. A third-party operator updating itself under a storage or network stack is how clusters break at 3 a.m. | `installPlanApproval` in each `subscription.yaml`. This builder installs no third-party operators; apply the rule in your GitOps repository. |
| 7 | **The Argo CD root Application auto-syncs and self-heals, but does not prune.** | Removing a file from git should not delete a StorageCluster or an operator until a person has decided so. | `prune: true` in `postinstall/90-gitops/root-app.yaml.tpl`. |
| 8 | **Argo CD is not cluster-admin unless you say so** (`GITOPS_CLUSTER_ADMIN=yes`). | It makes everyone with write access to the repository a cluster administrator. That is usually the intent, but it should be a decision. | Set the variable. |
| 9 | **The local day-2 baseline is small on purpose.** | Two sources of truth for cluster configuration diverge. The baseline is what GitOps needs in order to start; the rest belongs in your repository. | Add directories to `postinstall/` and targets to the Makefile if you do not use GitOps. |
| 10 | **`HyperConverged` and `NMState` are created with empty specs.** | Tuning is site-specific and belongs with the workload definition. | Edit the instance files, or better, manage them from GitOps. |
| 11 | **LVMS lives in `openshift-lvm-storage`, ODF in `openshift-storage`.** | Each operator expects to own its namespace; sharing one breaks OperatorGroups. | Do not. |
| 12 | **LVMS and Local Storage get named devices, not discovery.** | Auto-discovery claims every empty disk, including the one you meant for something else. | `LocalVolumeSet` / remove `deviceSelector` in the templates. |
| 13 | **Static addressing is the main path; DHCP is supported, not recommended, for control planes.** | The rendezvous address, etcd members and DNS records all assume addresses that do not change. | `NET_LAYOUT=single-dhcp` with reservations. |
| 14 | **IPv6 is disabled on node interfaces.** | Dual-stack is not implemented here; half-configured IPv6 (router advertisements on a v4-only design) causes address and DNS surprises. | Edit `templates/hosts/*.yaml.tpl`. |
| 15 | **Jumbo frames are opt-in** (`MACHINE_MTU=9000`). | One switch port in the path at 1500 produces failures that look like anything but MTU. | Set `MACHINE_MTU` and `CLUSTER_NETWORK_MTU`, add `cluster-network-mtu` to `DAY0_MANIFESTS`. |
| 16 | **balance-slb defaults to a day-2 pivot** (`SLB_PIVOT=day2`). | The cluster first proves itself on a plain active-backup bond; if the pivot goes wrong you still have a cluster and a console. Day 0 is supported and saves a reboot round. | `SLB_PIVOT=day0`. |
| 17 | **BMC TLS certificates are not verified by the workstation scripts; for fencing it is your explicit choice.** | BMCs ship self-signed. For fencing the setting is part of the cluster's configuration, so it defaults to `Enabled` and you must write `Disabled`. | `BMC_CERT_VERIFICATION`; install real certificates on BMCs for production. |
| 18 | **`ocp/` is never deleted by a target.** | It contains the only kubeconfig. `make clean` removes `tmp/<cluster>` only. | `rm -rf ocp ocp-*` by hand when you mean it. |
| 19 | **The tools are downloaded per clone.** | Installer and release must match; two clusters on two releases need two installers. | Symlink your own binaries into `bin/`. |
| 20 | **htpasswd is offered as the first identity provider, and `kubeadmin` is left in place.** | You need a way in that does not depend on an external IdP being reachable. Removing `kubeadmin` before another admin login is proven locks you out. | Configure your IdP through GitOps; remove `kubeadmin` once it works. |
