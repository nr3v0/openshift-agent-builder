# OpenShift agent-based install builder.
#
#   cluster.env  ->  make configs  ->  make agent-image  ->  boot  ->  make wait  ->  make day2
#
# One clone of this repository is one cluster. Everything site-specific lives in cluster.env
# (ENVFILE) and secrets.env; nothing below carries a site default. The Makefile holds the target
# graph and the order of operations; the logic is in scripts/. See README.md and docs/.

SHELL := bash
.SHELLFLAGS := -o pipefail -c
# Prerequisites are steps in an order (render, check, move ocp/ aside, stage, build). Run with -j
# they would overlap, and an ISO could be built from half-staged inputs.
.NOTPARALLEL:

ENVFILE ?= cluster.env
SECRETS_FILE ?= secrets.env

ROOT := $(CURDIR)
TEMPLATE_DIR := $(ROOT)/templates
SCRIPTS := $(ROOT)/scripts
POSTINSTALL_DIR := $(ROOT)/postinstall
OCP_DIR := $(ROOT)/ocp

# bin/ first: `make clients` puts the release-matched oc, openshift-install, butane and yq there
export PATH := $(ROOT)/bin:$(PATH)

# Tool defaults (STORAGE, DAY2, ...) live in defaults.mk, which scripts/lib.sh reads too.
include $(ROOT)/defaults.mk
MIRROR_WORKSPACE ?= $(ROOT)/tmp/mirror

ifneq (,$(wildcard $(ENVFILE)))
    include $(ENVFILE)
endif

# Per-cluster scratch directory. A TMP_DIR inherited from the shell's environment is ignored (it
# is a common variable, and `make clean` removes this directory); set it in the env file or on the
# command line to move it.
ifeq ($(origin TMP_DIR),environment)
    TMP_DIR := $(ROOT)/tmp/$(CLUSTER_NAME)
endif
TMP_DIR ?= $(ROOT)/tmp/$(CLUSTER_NAME)
ISO_ARCH := $(if $(filter arm64,$(ARCHITECTURE)),aarch64,$(if $(filter amd64,$(ARCHITECTURE)),x86_64,$(ARCHITECTURE)))
AGENT_IMAGE := $(OCP_DIR)/agent.$(ISO_ARCH).iso
ISO_NAME ?= $(CLUSTER_NAME)-agent.$(ISO_ARCH).iso
# RELEASE_VERSION is 5.0 or an exact 5.0.1. Channels and catalog tags only exist per minor, so the
# mirror config uses RELEASE_MINOR and pins an exact version with minVersion / maxVersion.
RELEASE_MINOR := $(shell echo '$(RELEASE_VERSION)' | cut -d. -f1,2)
RELEASE_PIN := $(if $(filter-out $(RELEASE_MINOR),$(RELEASE_VERSION)),$(RELEASE_VERSION))
CLUSTER_DOMAIN := $(CLUSTER_NAME).$(BASE_DOMAIN)
NODE_DOMAIN ?= $(CLUSTER_DOMAIN)

# Always this cluster's kubeconfig, never whatever KUBECONFIG the shell had from another cluster.
# Override on the command line only: make status KUBECONFIG=/path
KUBECONFIG := $(OCP_DIR)/auth/kubeconfig
# Stages of `make cluster`, in order (scripts/cluster-run.sh; one marker each in $(TMP_DIR)/run/)
RUN_STAGES := build boot wait eject pivot day2 verify

# Everything above and everything in ENVFILE reaches the scripts through the environment.
export

# Nodes = the BMnn blocks in the env file
SEQ := $(shell seq -f %02g 1 $(MAX_HOSTS))
NODE_IDS := $(strip $(foreach i,$(SEQ),$(if $(BM$(i)_HOSTNAME),BM$(i))))
NODE_NAMES := $(foreach id,$(NODE_IDS),$($(id)_HOSTNAME))
MASTER_IDS := $(strip $(foreach id,$(NODE_IDS),$(if $(filter master,$(or $($(id)_ROLE),master)),$(id))))
BMC_IDS := $(strip $(foreach id,$(NODE_IDS),$(if $($(id)_BMC_ADDRESS),$(id))))
node_id = $(firstword $(foreach id,$(NODE_IDS),$(if $(filter $(1),$($(id)_HOSTNAME) $(id)),$(id))))

# NODE= ends up in commands, so it must be exactly one known host name or BMnn id
ifneq ($(strip $(NODE)),)
    ifneq ($(words $(NODE)),1)
        $(error NODE must be one host, one of: $(NODE_NAMES))
    endif
    ifneq ($(filter-out $(NODE_NAMES) $(NODE_IDS) all,$(NODE)),)
        $(error NODE=$(NODE) is not a host in $(ENVFILE) (have: $(NODE_NAMES); the BMC power and media targets and wipe-root also take NODE=all))
    endif
endif

define newline


endef

# destructive and power targets need CONFIRM=yes on the command line
define require_confirm
	@[ "$(CONFIRM)" = yes ] || { echo "❗$(1) - re-run with CONFIRM=yes"; exit 1; }
endef

define require_node
	@[ -n "$(call node_id,$(NODE))" ] || { echo "❗set NODE=<$(NODE_NAMES)>"; exit 1; }
endef

# $(call bmc_each,<script>,<arguments>): run <script> <BMnn> <arguments> for every host with a
# BMC; fail if any of them fails
define bmc_each
	@[ -n "$(BMC_IDS)" ] || { echo "❗no BMnn_BMC_ADDRESS in $(ENVFILE)"; exit 1; }
	@rc=0; $(foreach id,$(BMC_IDS),$(SCRIPTS)/$(1) $(id) $(2) || rc=1;) exit $$rc
endef

define require_topology
	@[ "$(TOPOLOGY)" = "$(1)" ] || { echo "❗this target is for TOPOLOGY=$(1) (this cluster is $(TOPOLOGY))"; exit 1; }
endef

# The BMC power and media targets take NODE=<name>, or NODE=all for every host with a BMC.
bmc_nodes = $(if $(filter all,$(NODE)),$(BMC_IDS),$(call node_id,$(NODE)))
define require_bmc_node
	@[ -n "$(bmc_nodes)" ] || { echo "❗set NODE=<$(NODE_NAMES)> or NODE=all"; exit 1; }
endef
# $(call bmc_run,<redfish.sh arguments>): one host directly; with NODE=all every host at the same
# time (a BMC can take minutes to fetch an ISO), each line prefixed with the host block
define bmc_run
	@set -- $(bmc_nodes); if [ $$# -eq 1 ]; then exec $(SCRIPTS)/redfish.sh $$1 $(1); fi; \
	pids=(); for id in "$$@"; do ( $(SCRIPTS)/redfish.sh $$id $(1) 2>&1 | sed -u "s/^/[$$id] /" ) & pids+=($$!); done; \
	rc=0; for p in "$${pids[@]}"; do wait $$p || rc=1; done; exit $$rc
endef

#-- "▶ next:" ----------------------------------------------------------------------------------
# What usually follows each target. $(next) is the last line of every documented recipe; it prints
# NEXT_<target> when that target was the last goal on the command line and succeeded, not when it
# ran as a prerequisite or inside another make (day2, cluster). `make check-next` fails when a
# target in `make help` has no entry.
next = @$(if $(and $(filter $@,$(lastword $(MAKECMDGOALS))),$(filter 0,$(MAKELEVEL))),echo "▶ next: $(NEXT_$@)",:)
SLB_HOSTS = $(strip $(filter slb-vlan,$(NET_LAYOUT) $(foreach id,$(NODE_IDS),$($(id)_NET_LAYOUT))))
next_boot = $(if $(BMC_IDS),make bmc-boot-iso NODE=all CONFIRM=yes,boot every node from the ISO)$(comma) then: make wait
next_installed = $(if $(and $(SLB_HOSTS),$(filter day2,$(SLB_PIVOT))),make slb-pivot CONFIRM=yes$(comma) then: make day2,make day2)
NEXT_init = edit $(ENVFILE) (every CHANGEME must go), then: make clients validate
NEXT_showconfig = make validate
NEXT_validate = make dns-check
NEXT_clients = make validate
NEXT_node-check = make mtu-check
NEXT_mtu-check = make nic-check
NEXT_nic-check = make smoke-test (installed cluster), or carry on with the install: make wait
NEXT_dns-check = make validate-manifests
NEXT_configs = make validate-manifests
NEXT_node-labels = make status
NEXT_validate-manifests = make cluster CONFIRM=yes (the whole run), or step by step: make install
NEXT_backup-ocp-folder = make agent-image
NEXT_prepare = make agent-image
NEXT_agent-image = make publish-iso (or copy the ISO yourself), boot every node from it, then: make wait
NEXT_publish-iso = $(next_boot)
NEXT_unpublish-iso = $(next_installed)
NEXT_iso-password = boot the node from the password ISO and log in on its console as core
NEXT_agent-pxe = boot every node over PXE, then: make wait
NEXT_install = $(next_boot)
NEXT_cluster = make status (a run that stopped continues with the same command)
NEXT_wipe-root = make cluster CONFIRM=yes
NEXT_wait = $(if $(BMC_IDS),make bmc-media-eject NODE=all CONFIRM=yes,take the install media out)$(comma) then: $(next_installed)
NEXT_agent-logs = make wait
NEXT_ssh = make status
NEXT_ssh-pin = make status
NEXT_status = make csr (nodes NotReady after a long power-off), make day2 (new cluster) or make smoke-test
NEXT_csr = make status
NEXT_discover = put the printed block in $(ENVFILE), then: make discover-live NODE=<name> CONFIRM=yes (or make validate)
NEXT_discover-live = put the chosen values in $(ENVFILE), then: make validate
NEXT_discover-live-iso = make discover-live-boot NODE=$(NODE) CONFIRM=yes
NEXT_discover-live-boot = make discover-live-gather NODE=$(NODE)
NEXT_discover-live-gather = make discover-live-finish NODE=$(NODE) CONFIRM=yes
NEXT_discover-live-finish = put the chosen values in $(ENVFILE), then: make validate
NEXT_inventory = make discover NODE=<name>
NEXT_cpus = make memory
NEXT_memory = make inventory
NEXT_bmc-status = make bmc-media-status
NEXT_bmc-on = make bmc-status
NEXT_bmc-off = make bmc-status
NEXT_bmc-restart = make bmc-status
NEXT_bmc-boot-cd = make bmc-on NODE=$(NODE) (or make bmc-restart NODE=$(NODE) CONFIRM=yes when it is running)
NEXT_bmc-media-status = make bmc-boot-iso NODE=all CONFIRM=yes
NEXT_bmc-media-insert = make bmc-boot-cd NODE=$(NODE) CONFIRM=yes
NEXT_bmc-media-eject = $(next_installed)
NEXT_bmc-boot-iso = make wait
NEXT_tnf-status = make fencing-status
NEXT_fencing-status = make fencing-test NODE=<name> CONFIRM=yes
NEXT_fencing-test = make tnf-status
NEXT_day2 = make smoke-test
NEXT_smoke-test = make status
NEXT_nmstate = make storage
NEXT_storage = make storage-status
NEXT_storage-wipe-check = make storage-wipe CONFIRM=yes
NEXT_storage-wipe = make storage
NEXT_storage-status = make registry
NEXT_registry = make smoke-test
NEXT_virt = make status
NEXT_auth-htpasswd = make cluster-admins
NEXT_cluster-admins = oc login -u <user> https://api.$(CLUSTER_DOMAIN):6443
NEXT_gitops = make status
NEXT_slb-machineconfig = make slb-pivot CONFIRM=yes
NEXT_slb-pivot = make slb-check
NEXT_slb-rollout = make slb-check
NEXT_slb-check = make mtu-check
NEXT_mirror-config = make mirror
NEXT_mirror = make install (new cluster: the mirror resources ship in the ISO) or make mirror-apply (running cluster)
NEXT_mirror-apply = make status
NEXT_update-pull-secret = make status
NEXT_generate-password = put the hash in a core-user password MachineConfig under custom-openshift/, then: make agent-image
NEXT_check-next = make help
NEXT_clean = make configs
NEXT_help = make showconfig (or, for a new cluster: make init EXAMPLE=<name>)

unexport DISCOVER_ANSWERS newline require_confirm require_node require_topology bmc_each node_id SEQ \
	bmc_nodes require_bmc_node bmc_run next next_boot next_installed SLB_HOSTS $(filter NEXT_%,$(.VARIABLES))

.PHONY: default help showconfig init validate clients dns-check configs install-config.yaml agent-config.yaml \
	check-config validate-manifests create-temp-dir backup-ocp-folder replace-ocp-folder prepare day0-manifests \
	agent-image publish-iso unpublish-iso iso-password agent-pxe install wait wait-for-bootstrap wait-for-install-complete \
	status agent-logs ssh ssh-pin csr discover discover-live discover-live-iso discover-live-boot discover-live-gather discover-live-finish discover-live-confirm inventory cpus memory bmc-status bmc-on bmc-off bmc-restart bmc-boot-cd \
	bmc-media-status bmc-media-insert bmc-media-eject bmc-boot-iso tnf-status fencing-status fencing-test \
	day2 nmstate storage storage-wipe-check storage-wipe storage-status registry virt auth-htpasswd cluster-admins gitops \
	slb-machineconfig slb-pivot slb-rollout slb-check mtu-check nic-check smoke-test mirror-config mirror mirror-apply update-pull-secret \
	generate-password clean node-check wipe-root cluster check-next node-labels FORCE

default: help

#==============================================================================================
# 1. Configuration and preflight
#==============================================================================================

## Create cluster.env and secrets.env from an example: make init EXAMPLE=sno|tnf|tna|compact|standard
init:
	@[ -r "examples/$(EXAMPLE).env" ] || { echo "❗set EXAMPLE to one of: $$(ls examples | sed 's/\.env$$//' | xargs)"; exit 1; }
	@[ ! -e $(ENVFILE) ] || { echo "❗$(ENVFILE) already exists - not overwriting it"; exit 1; }
	cp examples/$(EXAMPLE).env $(ENVFILE)
	@[ -e $(SECRETS_FILE) ] || { umask 077; cp secrets.env.example $(SECRETS_FILE); echo "created $(SECRETS_FILE) (mode 600, gitignored)"; }
	$(next)

## Show configuration (no secret values are read or printed)
showconfig: p-CLUSTER_NAME p-BASE_DOMAIN p-TOPOLOGY p-PLATFORM p-RELEASE_CHANNEL p-RELEASE_VERSION p-ENVFILE p-SECRETS_FILE \
	p-TMP_DIR p-OCP_DIR p-KUBECONFIG p-MACHINE_NETWORK_CIDR p-MACHINE_VLAN p-MACHINE_MTU p-CLUSTER_NETWORK_MTU \
	p-GATEWAY p-NAMESERVERS p-NTP_SERVERS p-VIP_API p-VIP_INGRESS p-LOAD_BALANCER p-DNS_API_IP p-DNS_INGRESS_IP p-AGENT_RENDEZVOUS_IP p-NET_LAYOUT \
	p-DAY0_MANIFESTS p-STORAGE p-DAY2 p-MIRROR_REGISTRY p-ISO_PUBLISH_DIR p-ISO_URL p-PXE_PUBLISH_DIR \
	p-PULL_SECRET_FILE p-SSH_PUB_KEY_FILE p-CA_TRUST_BUNDLE_FILE p-GITOPS_REPO_URL p-NODE_IDS
	@$(foreach id,$(NODE_IDS),echo '$(id): $($(id)_HOSTNAME) role=$(or $($(id)_ROLE),master) layout=$(or $($(id)_NET_LAYOUT),$(NET_LAYOUT)) ip=$(or $($(id)_IP),dhcp) mac=$($(id)_MAC_1)$(if $($(id)_MAC_2),$(comma)$($(id)_MAC_2)) bmc=$(or $($(id)_BMC_ADDRESS),-) data=$(or $($(id)_DATA_DEVICES),-)';)
	$(next)

comma := ,
p-%:
	@echo '$*=$(subst ','\'',$(subst $(newline),\n,$($*)))'

## Validate the environment, credential files and tools (no network access)
validate:
	@$(SCRIPTS)/validate.sh
	$(next)

## Download oc, openshift-install, butane and yq for RELEASE_VERSION into bin/ (add CLIENTS="... oc-mirror" for more)
clients:
	$(SCRIPTS)/get-clients.sh $(CLIENTS)
	$(next)

## Compare every node with the env file before an install: NIC names, MACs and link, root disk, switch ports (read-only); live ISO or installed
node-check:
	@$(SCRIPTS)/node-check.sh
	$(next)

## From every node, send full-size don't-fragment pings (MACHINE_MTU) to the gateway and the other nodes; live ISO or installed
mtu-check:
	@$(SCRIPTS)/mtu-check.sh
	$(next)

## Per node and physical NIC: driver, speed, MTU, offloads, errors and transmit watchdogs since boot; live ISO or installed
nic-check:
	@$(SCRIPTS)/nic-check.sh
	$(next)

## Check api, api-int, *.apps and node names (A + PTR) against the first of NAMESERVERS
dns-check:
	@$(SCRIPTS)/dns-check.sh
	$(next)

#==============================================================================================
# 2. Render install-config.yaml and agent-config.yaml (always re-rendered)
#==============================================================================================

create-temp-dir:
	@[ -n "$(CLUSTER_NAME)" ] || { echo "❗CLUSTER_NAME is not set - is there a $(ENVFILE)? (make init EXAMPLE=<name>)"; exit 1; }
	@mkdir -p $(TMP_DIR)/ocp && chmod 700 $(TMP_DIR)
	@case "$(TMP_DIR)" in $(ROOT)/tmp/*) chmod 700 $(ROOT)/tmp;; esac

# FORCE: the real inputs are environment variables, which make cannot see as prerequisites.
# Depending only on the template would happily reuse a config rendered from yesterday's env file.
install-config.yaml: create-temp-dir FORCE
	@$(SCRIPTS)/render-install-config.sh $(TMP_DIR)/ocp/$@ && echo "✓ $(TMP_DIR)/ocp/$@"

agent-config.yaml: create-temp-dir FORCE
	@$(SCRIPTS)/render-agent-config.sh $(TMP_DIR)/ocp/$@ && echo "✓ $(TMP_DIR)/ocp/$@"

## Render both configs into tmp/ and check them
configs: install-config.yaml agent-config.yaml check-config
	$(next)

check-config:
	@$(SCRIPTS)/check-config.sh $(TMP_DIR)/ocp/install-config.yaml $(TMP_DIR)/ocp/agent-config.yaml

## Dry run: let openshift-install validate the rendered configs in a scratch directory (ocp/ untouched)
validate-manifests: configs
	@rm -rf $(TMP_DIR)/validate && mkdir -p $(TMP_DIR)/validate && \
	cp -p $(TMP_DIR)/ocp/install-config.yaml $(TMP_DIR)/ocp/agent-config.yaml $(TMP_DIR)/validate/
	openshift-install --dir=$(TMP_DIR)/validate agent create cluster-manifests
	@if [ "$(LOAD_BALANCER)" = UserManaged ]; then $(SCRIPTS)/aci-loadbalancer.sh $(TMP_DIR)/validate && \
	  openshift-install --dir=$(TMP_DIR)/validate --log-level=warn agent create cluster-manifests && \
	  [ "$$(yq '.spec.loadBalancer.type' $(TMP_DIR)/validate/cluster-manifests/agent-cluster-install.yaml)" = UserManaged ] && \
	  echo "✓ the installer kept loadBalancer.type UserManaged when it read the manifests back"; fi
	@echo "✓ openshift-install accepted the configs ($(TMP_DIR)/validate/cluster-manifests)"
	$(next)

#==============================================================================================
# 3. Build the boot media
#==============================================================================================

## Copy the ocp directory to ocp-<timestamp>
backup-ocp-folder:
	cp -Rp $(OCP_DIR) $(OCP_DIR)-$$(date +%Y%m%d-%H%M%S)
	$(next)

# ocp/ holds the only copy of the kubeconfig and kubeadmin password of an installed cluster, so it
# is moved aside, never deleted, unless it is empty.
replace-ocp-folder:
	@if [ -d $(OCP_DIR) ] && [ -n "$$(find $(OCP_DIR) -type f -print -quit)" ]; then \
	  b=$(OCP_DIR)-$$(date +%Y%m%d-%H%M%S); mv $(OCP_DIR) $$b && echo "ocp/ moved to $$b"; \
	else rm -rf $(OCP_DIR); fi
	@mkdir -p $(OCP_DIR)/auth $(OCP_DIR)/openshift && chmod 700 $(OCP_DIR)
	@rm -f $(addprefix $(TMP_DIR)/run/,$(RUN_STAGES))   # a new ISO is a new run of `make cluster`

## Preflight, render, move the old ocp/ aside and stage fresh configs + day-0 manifests in ocp/
prepare: validate configs replace-ocp-folder day0-manifests
	@umask 077; cp -p $(TMP_DIR)/ocp/install-config.yaml $(TMP_DIR)/ocp/agent-config.yaml $(OCP_DIR)/
	@echo "✓ configs staged in $(OCP_DIR)/ (openshift-install consumes them; the rendered copies stay in $(TMP_DIR)/ocp/)"
	$(next)

# Install-time manifests go straight into ocp/openshift/. `agent create cluster-manifests` is NOT
# run first: it consumes install-config.yaml, and `agent create image` then has nothing to read.
day0-manifests:
	@mkdir -p $(OCP_DIR)/openshift
	@$(SCRIPTS)/render-day0.sh $(OCP_DIR)/openshift
	@if [ "$(SLB_PIVOT)" = day0 ] && [ -n "$(filter slb-vlan,$(NET_LAYOUT) $(foreach id,$(NODE_IDS),$($(id)_NET_LAYOUT)))" ]; then \
	  $(SCRIPTS)/gen-slb-machineconfig.sh $(OCP_DIR)/openshift; fi
	@if [ -n "$(MIRROR_REGISTRY)" ] && ls $(MIRROR_WORKSPACE)/working-dir/cluster-resources/*.yaml >/dev/null 2>&1; then \
	  for f in $(MIRROR_WORKSPACE)/working-dir/cluster-resources/*.yaml; do cp -p $$f $(OCP_DIR)/openshift/mirror-$$(basename $$f); done; \
	  echo "✓ openshift/mirror-*.yaml (IDMS/ITMS/CatalogSources from $(MIRROR_WORKSPACE))"; fi
	@if ls $(ROOT)/custom-openshift/*.yaml >/dev/null 2>&1; then cp -p $(ROOT)/custom-openshift/*.yaml $(OCP_DIR)/openshift/ && echo "✓ custom-openshift/*.yaml"; fi

## Build the agent ISO from freshly rendered configs (always rebuilt, so it can never be stale)
agent-image: prepare
	@rm -f $(AGENT_IMAGE)
	@$(SCRIPTS)/aci-loadbalancer.sh $(OCP_DIR)
	openshift-install --dir=$(OCP_DIR) --log-level=info agent create image
	@$(SCRIPTS)/iso-check.sh $(AGENT_IMAGE)
	@ls -l $(AGENT_IMAGE)
	$(next)

## Copy the ISO to ISO_PUBLISH_DIR and, when ISO_URL is set, verify that the URL serves it (the ISO holds the pull secret)
publish-iso:
	@[ -r $(AGENT_IMAGE) ] || { echo "❗no $(AGENT_IMAGE) - make agent-image"; exit 1; }
	@$(SCRIPTS)/publish-iso.sh publish $(AGENT_IMAGE) $(ISO_NAME)
	$(next)

## Remove the published ISO and PXE files again (make wait does this after install-complete; KEEP_ISO=yes keeps them)
unpublish-iso:
	@$(SCRIPTS)/publish-iso.sh unpublish $(ISO_NAME)
	$(next)

## Make a copy of the ISO with a console password for user core (for debugging a failed boot; needs coreos-installer or podman)
iso-password:
	@[ -r $(AGENT_IMAGE) ] || { echo "❗no $(AGENT_IMAGE) - make agent-image"; exit 1; }
	$(SCRIPTS)/iso-password.sh $(AGENT_IMAGE)
	$(next)

## Build PXE boot artifacts and copy them to PXE_PUBLISH_DIR (served at BOOT_ARTIFACTS_BASE_URL)
agent-pxe: prepare
	@[ -n "$(BOOT_ARTIFACTS_BASE_URL)" ] || { echo "❗BOOT_ARTIFACTS_BASE_URL is not set"; exit 1; }
	@$(SCRIPTS)/aci-loadbalancer.sh $(OCP_DIR)
	openshift-install --dir=$(OCP_DIR) --log-level=info agent create pxe-files
	@if [ -n "$(PXE_PUBLISH_DIR)" ]; then mkdir -p $(PXE_PUBLISH_DIR) && cp $(OCP_DIR)/boot-artifacts/* $(PXE_PUBLISH_DIR)/ && ls -l $(PXE_PUBLISH_DIR); \
	else echo "▶ PXE_PUBLISH_DIR is not set: copy $(OCP_DIR)/boot-artifacts/ to where $(BOOT_ARTIFACTS_BASE_URL) is served"; fi
	$(next)

#==============================================================================================
# 4. Boot and monitor the installation
#==============================================================================================

## Preflight + build + publish in one go; then boot the nodes and run `make wait`
install: validate dns-check agent-image publish-iso
	$(next)

## The whole run, resumable: build + publish, boot, wait, eject, pivot, day 2, checks; times every stage - CONFIRM=yes (FROM=<stage>, RESTART=yes)
cluster:
	$(call require_confirm,this builds a new ISO and boots every node from it through its BMC - a node that boots it is reinstalled)
	@$(SCRIPTS)/cluster-run.sh
	$(next)

## Clear the install disk of NODE=<name>|all and power the node off, so that its next boot falls through to the virtual CD - CONFIRM=yes
wipe-root:
	@[ -n "$(NODE)" ] || { echo "❗set NODE=<$(NODE_NAMES)> or NODE=all"; exit 1; }
	$(call require_confirm,this destroys the installed system on the root disk of $(NODE) and powers it off)
	@$(SCRIPTS)/wipe-root.sh $(NODE)
	$(next)

## Wait for bootstrap-complete, then install-complete; then remove the published ISO (KEEP_ISO=yes keeps it)
wait: wait-for-bootstrap wait-for-install-complete
	@if [ "$(KEEP_ISO)" = yes ]; then echo "ℹ KEEP_ISO=yes: the published ISO stays (it holds the pull secret; make unpublish-iso)"; \
	else $(SCRIPTS)/publish-iso.sh unpublish $(ISO_NAME); fi
	@$(SCRIPTS)/ssh-node.sh --pin
	$(next)

wait-for-bootstrap:
	openshift-install agent wait-for bootstrap-complete --dir $(OCP_DIR) --log-level info

wait-for-install-complete:
	openshift-install agent wait-for install-complete --dir $(OCP_DIR) --log-level info

## Follow the installer services on the rendezvous host over ssh (works before the API exists)
agent-logs:
	$(SCRIPTS)/ssh-node.sh -a $(AGENT_RENDEZVOUS_IP) 'sudo journalctl -f -u assisted-service.service -u agent.service -u bootkube.service -u node-zero.service'
	$(next)

## ssh to NODE=<name> as core
ssh:
	$(call require_node)
	$(SCRIPTS)/ssh-node.sh $(NODE)
	$(next)

## Check node ssh host keys from now on (make wait does this); with NODE=<name>, forget that node's key after a reinstall or replacement
ssh-pin:
	@$(SCRIPTS)/ssh-node.sh --pin $(NODE)
	$(next)

## Cluster version, nodes, machine config pools and any cluster operator that is not healthy
status:
	-oc get clusterversion
	-oc get nodes -o wide
	-oc get mcp
	-@oc get co --no-headers | awk '$$3 != "True" || $$4 != "False" || $$5 != "False" {bad=1; print "❗" $$0} END {if (!bad) print "✓ all cluster operators available, not progressing, not degraded"}'
	$(next)

## Approve the pending kubelet CSRs of this cluster's nodes (twice: serving CSRs follow the client ones); others are listed
csr:
	@$(SCRIPTS)/csr-approve.sh
	$(next)

#==============================================================================================
# 5. BMC (Redfish) - hosts with BMnn_BMC_ADDRESS; credentials from secrets.env
#==============================================================================================

## Ask a BMC for its NICs and disks, pick the ones to install on, print env / agent-config / install-config (NODE=<name> or BMC=<address>)
discover: create-temp-dir
	@$(SCRIPTS)/discover.sh $(if $(BMC),--bmc '$(BMC)',$(NODE)) $(if $(ID),--id $(ID)) $(if $(NAME),--hostname $(NAME)) $(if $(ROLE),--role $(ROLE)) \
	  $(if $(NIC1),--nic1 $(NIC1)) $(if $(NIC2),--nic2 $(NIC2)) $(if $(DISK),--disk $(DISK)) $(if $(DATA),--data '$(DATA)') \
	  $(if $(PROTOCOL),--protocol $(PROTOCOL)) $(if $(filter yes,$(LIST)),--list)
	$(next)

DISCOVER_ANSWERS = $(if $(NIC1),--nic1 $(NIC1)) $(if $(NIC2),--nic2 $(NIC2)) $(if $(DISK),--disk $(DISK)) $(if $(DATA),--data '$(DATA)') $(if $(filter yes,$(LIST)),--list)

## Stage 2: boot NODE=<name> from a RHCOS live ISO and ask the running system (NIC names, by-id disks, LLDP, LACP, VLANs, network checks; saves a report.md) - CONFIRM=yes
discover-live: discover-live-confirm discover-live-iso discover-live-boot discover-live-gather
	@if [ "$(KEEP)" = yes ]; then echo "▶ $(NODE) is left running the live ISO (make ssh NODE=$(NODE)); when done: make discover-live-finish NODE=$(NODE) CONFIRM=yes"; \
	else $(SCRIPTS)/discover-live.sh finish $(NODE); fi
	$(next)

# first prerequisite, so a missing CONFIRM is reported before a minute is spent building the ISO
discover-live-confirm:
	$(call require_node)
	@[ -n "$(ISO_PUBLISH_DIR)" ] && [ -n "$(ISO_URL)" ] || { \
	  echo "❗make discover-live boots $(NODE) through its BMC, and the BMC fetches the ISO over http(s): set ISO_PUBLISH_DIR"; \
	  echo "  (a directory your web server serves) and ISO_URL (a URL in that directory; the discovery ISO is published next to it)."; \
	  echo "  Without a web server: make discover-live-iso NODE=$(NODE), boot that file by hand (USB, BMC console), then make discover-live-gather NODE=$(NODE)"; \
	  exit 1; }
	$(call require_confirm,this boots $(NODE) from the discovery ISO - it powers the machine on or force-restarts it - and powers it off afterwards)

## Build (and publish) the per-host RHCOS live ISO with the host's static network layout and your ssh key
discover-live-iso: create-temp-dir
	$(call require_node)
	@$(SCRIPTS)/discover-live.sh iso $(NODE)
	$(next)

## Boot NODE=<name> from the published live ISO through its BMC - CONFIRM=yes
discover-live-boot:
	$(call require_node)
	$(call require_confirm,this boots $(NODE) from the discovery ISO - it powers the machine on or force-restarts it)
	@$(SCRIPTS)/discover-live.sh boot $(NODE)
	$(next)

## Collect from NODE=<name> already running the live ISO (booted by hand, or with KEEP=yes), choose, print
discover-live-gather: create-temp-dir
	$(call require_node)
	@$(SCRIPTS)/discover-live.sh gather $(NODE) $(DISCOVER_ANSWERS)
	$(next)

## Eject the live ISO, power NODE=<name> off and remove the published ISO - CONFIRM=yes
discover-live-finish:
	$(call require_node)
	$(call require_confirm,this powers $(NODE) off)
	@$(SCRIPTS)/discover-live.sh finish $(NODE)
	$(next)

## Model, serial, BIOS, health, CPU/memory, NIC MACs/links and drives of every node from its BMC (read-only)
inventory: create-temp-dir
	$(call bmc_each,discover.sh,--list)
	$(next)

## Every CPU socket of every node from its BMC (read-only)
cpus:
	$(call bmc_each,redfish.sh,cpus)
	$(next)

## Every populated DIMM of every node from its BMC (read-only)
memory:
	$(call bmc_each,redfish.sh,memory)
	$(next)

## Power state of every node through its BMC (read-only; proves address and credentials)
bmc-status:
	@[ -n "$(BMC_IDS)" ] || { echo "❗no BMnn_BMC_ADDRESS in $(ENVFILE)"; exit 1; }
	@rc=0; $(foreach id,$(BMC_IDS),$(SCRIPTS)/redfish.sh $(id) status || rc=1;) \
	[ $$rc -eq 0 ] || echo "❗a BMC is unreachable - check BMnn_BMC_ADDRESS and $(SECRETS_FILE)"; exit $$rc
	$(next)

## Power on NODE=<name> (NODE=all: every host with a BMC)
bmc-on:
	$(call require_bmc_node)
	$(call bmc_run,on)
	$(next)

## Force power off NODE=<name>|all CONFIRM=yes
bmc-off:
	$(call require_bmc_node)
	$(call require_confirm,hard power-off of $(NODE))
	$(call bmc_run,off)
	$(next)

## Force restart NODE=<name>|all CONFIRM=yes
bmc-restart:
	$(call require_bmc_node)
	$(call require_confirm,hard restart of $(NODE))
	$(call bmc_run,restart)
	$(next)

## Set a one-time boot from virtual CD on NODE=<name>|all CONFIRM=yes (its next boot is then from the CD)
bmc-boot-cd:
	$(call require_bmc_node)
	$(call require_confirm,the next boot of $(NODE) will be from the virtual CD - with the agent ISO attached that starts the installer)
	$(call bmc_run,boot-cd)
	$(next)

## Show the virtual CD (inserted, image) of every node (read-only)
bmc-media-status:
	$(call bmc_each,redfish.sh,media-status)
	$(next)

## Insert ISO_URL as the virtual CD of NODE=<name>|all CONFIRM=yes
bmc-media-insert:
	$(call require_bmc_node)
	$(call require_confirm,this attaches $(ISO_URL) to $(NODE) as its virtual CD)
	@[ -n "$(ISO_URL)" ] || { echo "❗ISO_URL is not set"; exit 1; }
	$(call bmc_run,insert $(ISO_URL))
	$(next)

## Eject the virtual CD of NODE=<name>|all CONFIRM=yes (once the node has installed to disk; during an install it breaks it)
bmc-media-eject:
	$(call require_bmc_node)
	$(call require_confirm,this detaches the virtual CD of $(NODE) - a node still booting or installing from it will fail)
	$(call bmc_run,eject)
	$(next)

## Boot NODE=<name>|all from the agent ISO CONFIRM=yes: insert ISO_URL, one-time CD boot, power on (or force restart)
bmc-boot-iso:
	$(call require_bmc_node)
	$(call require_confirm,virtual-media boot of $(NODE) from $(ISO_URL) - powers it on or force-restarts it)
	@[ -n "$(ISO_URL)" ] || { echo "❗ISO_URL is not set"; exit 1; }
	$(call bmc_run,boot-iso $(ISO_URL))
	$(next)

#==============================================================================================
# 6. Two-node with fencing (TOPOLOGY=tnf)
#==============================================================================================

## Nodes, etcd operator and pacemaker status (over ssh, so it works while the API is down)
tnf-status:
	$(call require_topology,tnf)
	-oc get nodes -o wide
	-oc get co etcd kube-apiserver
	$(SCRIPTS)/ssh-node.sh $(firstword $(MASTER_IDS)) 'sudo pcs status --full'
	$(next)

## Pacemaker fencing (stonith) devices and their configuration (BMC password masked)
fencing-status:
	$(call require_topology,tnf)
	$(SCRIPTS)/ssh-node.sh $(firstword $(MASTER_IDS)) 'sudo pcs stonith status; echo; sudo pcs stonith config' | sed -E 's/(password=).*/\1********/'
	$(next)

## Fence NODE=<name> from its peer through pacemaker - a real power cycle - then check it was a hard power-off; CONFIRM=yes
fencing-test:
	$(call require_topology,tnf)
	$(call require_node)
	$(call require_confirm,pacemaker will power-cycle $(NODE))
	@$(SCRIPTS)/fencing-test.sh $(NODE)
	$(next)

#==============================================================================================
# 7. Day 2 - local baseline (postinstall/), then hand off to Argo CD
#==============================================================================================

## Run the DAY2 list in order (default: nmstate storage registry gitops)
day2:
	@for t in $(DAY2); do echo "=== make $$t"; $(MAKE) --no-print-directory $$t || exit 1; done
	$(next)

## Prove day 2 by using it: a PVC that takes a write, an image built, pushed and pulled on the other nodes
smoke-test:
	@$(SCRIPTS)/smoke-test.sh
	$(next)

## Install the NMState operator and instance
nmstate:
	@$(SCRIPTS)/day2-operator.sh nmstate
	$(next)

## Install storage as selected by STORAGE=lvms|odf|odf-tnf (on BMnn_DATA_DEVICES), nfs-csi (NFS_SERVER, NFS_SHARE) or none
storage: create-temp-dir
	@$(SCRIPTS)/day2-storage.sh install
	$(next)

## Show every BMnn_DATA_DEVICES disk (model, serial, size, contents) and whether storage-wipe would take it; NODE=<name> for one node (read-only)
storage-wipe-check:
	@$(SCRIPTS)/day2-storage.sh wipe-check $(NODE)
	$(next)

## Wipe the BMnn_DATA_DEVICES disks (signatures, first and last 32 MiB) - CONFIRM=yes; NODE=<name> for one node; FORCE=yes for disks in use or with LVM/Ceph/RAID signatures
storage-wipe:
	$(call require_confirm,this destroys all data on: $(foreach id,$(if $(NODE),$(call node_id,$(NODE)),$(NODE_IDS)),$($(id)_DATA_DEVICES)) - look first with make storage-wipe-check)
	@$(SCRIPTS)/day2-storage.sh wipe $(NODE)
	$(next)

## Storage health for the selected STORAGE backend
storage-status:
	@$(SCRIPTS)/day2-storage.sh status
	$(next)

## Image registry on a PVC (REGISTRY_STORAGE_CLASS; default: CephFS when present, else the default StorageClass) or, with REGISTRY_STORAGE=s3, in an S3 bucket
registry:
	@$(SCRIPTS)/day2-registry.sh
	$(next)

## Label each node with its BMnn_LABELS (for example topology.kubernetes.io/zone=az1)
node-labels:
	@$(SCRIPTS)/node-labels.sh
	$(next)

## Install OpenShift Virtualization (operator + HyperConverged)
virt:
	@$(SCRIPTS)/day2-operator.sh virt
	$(next)

## htpasswd identity provider from HTPASSWD_FILE (create it with: htpasswd -c -B <file> <user>)
auth-htpasswd:
	@[ -r "$(HTPASSWD_FILE)" ] || { echo "❗HTPASSWD_FILE '$(HTPASSWD_FILE)' is not readable - create it with: htpasswd -c -B <file> <user>"; exit 1; }
	@oc create secret generic htpass-secret -n openshift-config --from-file=htpasswd=$(HTPASSWD_FILE) --dry-run=client -o yaml | oc apply -f -
	oc patch oauth cluster --type merge --patch-file $(POSTINSTALL_DIR)/50-auth/oauth-htpasswd.yaml
	$(next)

## Create group cluster-admins bound to cluster-admin and add CLUSTER_ADMIN_USERS to it
cluster-admins:
	@[ -n "$(CLUSTER_ADMIN_USERS)" ] || { echo "❗CLUSTER_ADMIN_USERS is not set"; exit 1; }
	oc get group cluster-admins >/dev/null 2>&1 || oc adm groups new cluster-admins
	oc adm policy add-cluster-role-to-group cluster-admin cluster-admins
	oc adm groups add-users cluster-admins $(CLUSTER_ADMIN_USERS)
	$(next)

## OpenShift GitOps, then hand the rest of day 2 to Argo CD: root Application from GITOPS_REPO_URL
gitops:
	@$(SCRIPTS)/day2-operator.sh gitops
	$(next)

#-- OVS balance-slb (NET_LAYOUT=slb-vlan) ------------------------------------------------------

## Render the br-ex balance-slb MachineConfigs into tmp/ for review
slb-machineconfig: create-temp-dir
	@rm -rf $(TMP_DIR)/slb && $(SCRIPTS)/gen-slb-machineconfig.sh $(TMP_DIR)/slb
	$(next)

## Apply the balance-slb pivot to a running cluster: MachineConfig, then one node at a time drain + reboot + verify - CONFIRM=yes
slb-pivot: slb-machineconfig
	$(call require_confirm,this replaces the node uplink configuration and reboots every node one at a time; the switch ports must NOT be in a LAG)
	oc apply -f $(TMP_DIR)/slb/
	@$(SCRIPTS)/slb-rollout.sh --wait-mcp
	$(next)

## Reboot (drain, reboot, verify, uncordon) every slb-vlan node that is not on balance-slb yet; resumes an interrupted slb-pivot - CONFIRM=yes
slb-rollout:
	$(call require_confirm,this drains and reboots every node that has not applied the balance-slb state)
	@$(SCRIPTS)/slb-rollout.sh
	$(next)

## Verify on every node that both bond members are real NICs and br-ex carries the node address
slb-check:
	@$(SCRIPTS)/slb-check.sh
	$(next)

#-- Disconnected -------------------------------------------------------------------------------

## Render the oc-mirror ImageSetConfiguration into tmp/ for review
mirror-config: create-temp-dir
	@$(SCRIPTS)/render.sh $(TEMPLATE_DIR)/mirror/imageset-config.yaml.tpl > $(TMP_DIR)/imageset-config.yaml
	@[ -z "$(RELEASE_PIN)" ] || yq -i '(.mirror.platform.channels[] | select(.type == "ocp")) |= (.minVersion = strenv(RELEASE_PIN) | .maxVersion = strenv(RELEASE_PIN))' $(TMP_DIR)/imageset-config.yaml
	@echo "✓ $(TMP_DIR)/imageset-config.yaml ($(RELEASE_CHANNEL)-$(RELEASE_MINOR), $(if $(RELEASE_PIN),release $(RELEASE_PIN) only,the newest release of the channel on the day of the run; an exact RELEASE_VERSION such as $(RELEASE_MINOR).1 pins one))"
	$(next)

## Mirror the release and operators to MIRROR_REGISTRY with oc-mirror v2 (run where the internet is reachable)
mirror: mirror-config
	@[ -n "$(MIRROR_REGISTRY)" ] || { echo "❗MIRROR_REGISTRY is not set"; exit 1; }
	@command -v oc-mirror >/dev/null || { echo "❗oc-mirror not found: make clients CLIENTS='ocp butane yq oc-mirror'"; exit 1; }
	oc-mirror --v2 --config $(TMP_DIR)/imageset-config.yaml --workspace file://$(MIRROR_WORKSPACE) docker://$(MIRROR_REGISTRY)
	@ls -l $(MIRROR_WORKSPACE)/working-dir/cluster-resources/
	$(next)

## Apply the IDMS/ITMS/CatalogSources oc-mirror generated and disable the default catalog sources
mirror-apply:
	@ls $(MIRROR_WORKSPACE)/working-dir/cluster-resources/*.yaml >/dev/null 2>&1 || { echo "❗no cluster-resources in $(MIRROR_WORKSPACE) - make mirror"; exit 1; }
	oc patch operatorhub cluster --type merge -p '{"spec":{"disableAllDefaultSources":true}}'
	oc apply -f $(MIRROR_WORKSPACE)/working-dir/cluster-resources/
	oc get catalogsource -n openshift-marketplace
	$(next)

#==============================================================================================
# Utilities
#==============================================================================================

## Replace the cluster's global pull secret with PULL_SECRET_FILE (the old one is saved in tmp/)
update-pull-secret: create-temp-dir
	@umask 077; oc get secret pull-secret -n openshift-config --template='{{index .data ".dockerconfigjson" | base64decode}}' > $(TMP_DIR)/global-pull-secret.json.$$(date +%Y%m%d-%H%M%S)
	oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson=$(PULL_SECRET_FILE)
	$(next)

## Print a SHA-512 crypt password hash (prompts; for a core-user password MachineConfig)
generate-password:
	openssl passwd -6
	$(next)

## Remove tmp/<cluster> (rendered configs). ocp/, tmp/mirror and tmp/rhcos are kept
clean:
	@[ -n "$(CLUSTER_NAME)" ] || { echo "❗CLUSTER_NAME is not set (no $(ENVFILE)?) - nothing removed"; exit 1; }
	@case "$(TMP_DIR)" in $(ROOT)/tmp/?*) ;; *) echo "❗TMP_DIR=$(TMP_DIR) is outside $(ROOT)/tmp/ - remove it yourself"; exit 1;; esac
	rm -rf $(TMP_DIR)
	$(next)

## Check that every target in this help ends with a next-step message
check-next:
	@$(SCRIPTS)/check-next.sh $(firstword $(MAKEFILE_LIST))
	$(next)

## This help screen
help:
	@awk '/^#=+$$/ { getline; if ($$0 ~ /^# /) printf "\n\x1b[1m%s\x1b[0m\n", substr($$0, 3); next } \
	/^[a-zA-Z0-9_.-]+:/ { if (match(last, /^## /)) { t = $$1; sub(/:.*/, "", t); printf "  \x1b[32m%-22s\x1b[0m %s\n", t, substr(last, 4) } } \
	{ last = $$0 }' $(MAKEFILE_LIST)
	@printf "\nTypical run:  make init EXAMPLE=sno  ->  edit cluster.env  ->  make clients validate dns-check\n"
	@printf "              make validate-manifests  ->  make agent-image publish-iso  ->  boot  ->  make wait  ->  make day2\n"
	@printf "In one go:    make cluster CONFIRM=yes   (build, boot through the BMCs, wait, eject, pivot, day 2, checks; resumable)\n"
	@printf "Docs:         QUICKSTART.md, USAGE.md, README.md, docs/\n"
	$(next)

FORCE:
