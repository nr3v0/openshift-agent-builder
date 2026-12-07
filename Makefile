# OpenShift agent-based install builder.
#
#   cluster.env  ->  make configs  ->  make agent-image  ->  boot  ->  make wait  ->  make day2
#
# One clone of this repository is one cluster. Everything site-specific lives in cluster.env
# (ENVFILE) and secrets.env; nothing below carries a site default. The Makefile holds the target
# graph and the order of operations; the logic is in scripts/. See README.md and docs/.

SHELL := bash
.SHELLFLAGS := -o pipefail -c

ENVFILE ?= cluster.env
SECRETS_FILE ?= secrets.env

ROOT := $(CURDIR)
TEMPLATE_DIR := $(ROOT)/templates
SCRIPTS := $(ROOT)/scripts
POSTINSTALL_DIR := $(ROOT)/postinstall
OCP_DIR := $(ROOT)/ocp

# bin/ first: `make clients` puts the release-matched oc, openshift-install, butane and yq there
export PATH := $(ROOT)/bin:$(PATH)

# Tool defaults. These describe how the builder behaves, not your site; override them in cluster.env.
RELEASE_CHANNEL ?= stable
ARCHITECTURE ?= amd64
BUTANE_SPEC ?= 4.20.0
STORAGE ?= none
DAY2 ?= nmstate storage registry gitops
SLB_PIVOT ?= day2
BMC_CERT_VERIFICATION ?= Enabled
REGISTRY_SIZE ?= 100Gi
GITOPS_REPO_REVISION ?= main
GITOPS_REPO_PATH ?= .
MIRROR_WORKSPACE ?= $(ROOT)/tmp/mirror

ifneq (,$(wildcard $(ENVFILE)))
    include $(ENVFILE)
endif

TMP_DIR ?= $(ROOT)/tmp/$(CLUSTER_NAME)
ISO_ARCH := $(if $(filter arm64,$(ARCHITECTURE)),aarch64,$(if $(filter amd64,$(ARCHITECTURE)),x86_64,$(ARCHITECTURE)))
AGENT_IMAGE := $(OCP_DIR)/agent.$(ISO_ARCH).iso
ISO_NAME ?= $(CLUSTER_NAME)-agent.$(ISO_ARCH).iso
CLUSTER_DOMAIN := $(CLUSTER_NAME).$(BASE_DOMAIN)
NODE_DOMAIN ?= $(CLUSTER_DOMAIN)

# Always this cluster's kubeconfig, never whatever KUBECONFIG the shell had from another cluster.
# Override on the command line only: make status KUBECONFIG=/path
KUBECONFIG := $(OCP_DIR)/auth/kubeconfig

SSH_OPTS := $(if $(SSH_PRIVATE_KEY_FILE),-i $(SSH_PRIVATE_KEY_FILE)) -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10

# Everything above and everything in ENVFILE reaches the scripts through the environment.
export

# Nodes = the BMnn blocks in the env file
SEQ := 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32
NODE_IDS := $(strip $(foreach i,$(SEQ),$(if $(BM$(i)_HOSTNAME),BM$(i))))
NODE_NAMES := $(foreach id,$(NODE_IDS),$($(id)_HOSTNAME))
MASTER_IDS := $(strip $(foreach id,$(NODE_IDS),$(if $(filter master,$(or $($(id)_ROLE),master)),$(id))))
BMC_IDS := $(strip $(foreach id,$(NODE_IDS),$(if $($(id)_BMC_ADDRESS),$(id))))
node_id = $(firstword $(foreach id,$(NODE_IDS),$(if $(filter $(1),$($(id)_HOSTNAME) $(id)),$(id))))
# address to ssh to: the static IP, or the node's FQDN when the layout is DHCP
node_addr = $(or $($(1)_IP),$($(1)_HOSTNAME).$(NODE_DOMAIN))

define newline


endef

# wait until a CRD exists and is established (oc wait fails outright on a missing CRD)
define wait_for_crd
	@echo "waiting for CRD $(1)"; t=0; \
	until oc get crd $(1) >/dev/null 2>&1; do \
	  t=$$((t+10)); [ $$t -le 900 ] || { echo "❗timeout waiting for CRD $(1)"; exit 1; }; sleep 10; \
	done
	oc wait --for condition=established --timeout=120s crd/$(1)
endef

# operator webhooks lag the CRD; retry the instance apply instead of sleeping a fixed time
define apply_retry
	@t=0; until oc apply -k $(1); do \
	  t=$$((t+15)); [ $$t -le 600 ] || { echo "❗giving up on $(1)"; exit 1; }; echo "retrying in 15s"; sleep 15; \
	done
endef

# destructive and power targets need CONFIRM=yes on the command line
define require_confirm
	@[ "$(CONFIRM)" = yes ] || { echo "❗$(1) - re-run with CONFIRM=yes"; exit 1; }
endef

define require_node
	@[ -n "$(call node_id,$(NODE))" ] || { echo "❗set NODE=<$(NODE_NAMES)>"; exit 1; }
endef

define require_topology
	@[ "$(TOPOLOGY)" = "$(1)" ] || { echo "❗this target is for TOPOLOGY=$(1) (this cluster is $(TOPOLOGY))"; exit 1; }
endef

unexport DISCOVER_ANSWERS newline wait_for_crd apply_retry require_confirm require_node require_topology node_id node_addr SEQ

.PHONY: default help showconfig p-% init validate clients dns-check configs install-config.yaml agent-config.yaml \
	check-config validate-manifests create-temp-dir backup-ocp-folder replace-ocp-folder prepare day0-manifests \
	agent-image publish-iso iso-password agent-pxe install wait wait-for-bootstrap wait-for-install-complete \
	status agent-logs ssh csr discover discover-live discover-live-iso discover-live-boot discover-live-gather discover-live-finish discover-live-confirm inventory cpus memory bmc-status bmc-on bmc-off bmc-restart bmc-boot-cd \
	bmc-media-status bmc-media-insert bmc-media-eject bmc-boot-iso tnf-status fencing-status fencing-test \
	day2 nmstate storage storage-wipe storage-status registry virt auth-htpasswd cluster-admins gitops \
	slb-machineconfig slb-pivot slb-rollout slb-check mtu-check nic-check smoke-test mirror-config mirror mirror-apply update-pull-secret \
	generate-password clean FORCE

default: help

#==============================================================================================
# 1. Configuration and preflight
#==============================================================================================

## Create cluster.env and secrets.env from an example: make init EXAMPLE=sno|tnf|tna|compact|ha-workers
init:
	@[ -r "examples/$(EXAMPLE).env" ] || { echo "❗set EXAMPLE to one of: $$(ls examples | sed 's/\.env$$//' | xargs)"; exit 1; }
	@[ ! -e $(ENVFILE) ] || { echo "❗$(ENVFILE) already exists - not overwriting it"; exit 1; }
	cp examples/$(EXAMPLE).env $(ENVFILE)
	@[ -e $(SECRETS_FILE) ] || { umask 077; cp secrets.env.example $(SECRETS_FILE); echo "created $(SECRETS_FILE) (mode 600, gitignored)"; }
	@echo "▶ edit $(ENVFILE) (every CHANGEME must go), then: make clients validate"

## Show configuration (no secret values are read or printed)
showconfig: p-CLUSTER_NAME p-BASE_DOMAIN p-TOPOLOGY p-PLATFORM p-RELEASE_CHANNEL p-RELEASE_VERSION p-ENVFILE p-SECRETS_FILE \
	p-TMP_DIR p-OCP_DIR p-KUBECONFIG p-MACHINE_NETWORK_CIDR p-MACHINE_VLAN p-MACHINE_MTU p-CLUSTER_NETWORK_MTU \
	p-GATEWAY p-NAMESERVERS p-NTP_SERVERS p-VIP_API p-VIP_INGRESS p-DNS_API_IP p-DNS_INGRESS_IP p-AGENT_RENDEZVOUS_IP p-NET_LAYOUT \
	p-DAY0_MANIFESTS p-STORAGE p-DAY2 p-MIRROR_REGISTRY p-ISO_PUBLISH_DIR p-ISO_URL p-PXE_PUBLISH_DIR \
	p-PULL_SECRET_FILE p-SSH_PUB_KEY_FILE p-CA_TRUST_BUNDLE_FILE p-GITOPS_REPO_URL p-NODE_IDS
	@$(foreach id,$(NODE_IDS),echo '$(id): $($(id)_HOSTNAME) role=$(or $($(id)_ROLE),master) layout=$(or $($(id)_NET_LAYOUT),$(NET_LAYOUT)) ip=$(or $($(id)_IP),dhcp) mac=$($(id)_MAC_1)$(if $($(id)_MAC_2),$(comma)$($(id)_MAC_2)) bmc=$(or $($(id)_BMC_ADDRESS),-) data=$(or $($(id)_DATA_DEVICES),-)';)

comma := ,
p-%:
	@echo '$*=$(subst ','\'',$(subst $(newline),\n,$($*)))'

## Validate the environment, credential files and tools (no network access)
validate:
	@rc=0; \
	[ -r "$(ENVFILE)" ] || { echo "❗$(ENVFILE) not found - make init EXAMPLE=<name>"; exit 1; }; \
	if grep -nE '^[A-Za-z0-9_]+[[:space:]]*[:?+]?=.*([[:space:]]+#.*|[[:space:]]+)$$' "$(ENVFILE)"; then \
	  echo "❗$(ENVFILE): the lines above end in blanks or a trailing comment - Make keeps them in the value. Put comments on their own line"; rc=1; fi; \
	for v in CLUSTER_NAME BASE_DOMAIN TOPOLOGY RELEASE_VERSION NET_LAYOUT AGENT_RENDEZVOUS_IP PULL_SECRET_FILE SSH_PUB_KEY_FILE; do \
	  [ -n "$${!v}" ] || { echo "❗$$v is not set in $(ENVFILE)"; rc=1; }; \
	done; \
	[ -n "$(NODE_IDS)" ] || { echo "❗no BMnn_HOSTNAME block in $(ENVFILE)"; rc=1; }; \
	jq -e .auths "$(PULL_SECRET_FILE)" >/dev/null 2>&1 || { echo "❗pull secret unreadable or not JSON: $(PULL_SECRET_FILE)"; rc=1; }; \
	[ -r "$(SSH_PUB_KEY_FILE)" ] || { echo "❗ssh public key unreadable: $(SSH_PUB_KEY_FILE)"; rc=1; }; \
	if [ -e "$(SECRETS_FILE)" ] && [ "$$(stat -c %a $(SECRETS_FILE))" != 600 ]; then echo "❗$(SECRETS_FILE) should be mode 600 (chmod 600 $(SECRETS_FILE))"; rc=1; fi; \
	if git -C $(ROOT) ls-files --error-unmatch $(SECRETS_FILE) >/dev/null 2>&1; then echo "❗$(SECRETS_FILE) is tracked by git - remove it from the index"; rc=1; fi; \
	for t in openshift-install oc yq jq butane envsubst curl; do \
	  command -v $$t >/dev/null || { echo "❗missing tool: $$t (make clients)"; rc=1; }; \
	done; \
	if command -v yq >/dev/null && ! yq --version 2>&1 | grep -q mikefarah; then echo "❗yq must be mikefarah/yq v4 (make clients)"; rc=1; fi; \
	command -v nmstatectl >/dev/null || echo "ℹ nmstatectl not found: network configs will not be validated locally"; \
	if command -v openshift-install >/dev/null; then v=$$(openshift-install version | head -1 | awk '{print $$2}'); \
	  case "$$v" in $(RELEASE_VERSION)*) ;; *) echo "❗openshift-install is $$v, RELEASE_VERSION is $(RELEASE_VERSION) (make clients)"; rc=1;; esac; fi; \
	[ $$rc -eq 0 ] && echo "✅ environment OK: $(CLUSTER_DOMAIN), $(TOPOLOGY), nodes: $(NODE_NAMES)"; \
	exit $$rc

## Download oc, openshift-install, butane and yq for RELEASE_VERSION into bin/ (add CLIENTS="... oc-mirror" for more)
clients:
	$(SCRIPTS)/get-clients.sh $(CLIENTS)

## From every node, send full-size don't-fragment pings (MACHINE_MTU) to the gateway and the other nodes; live ISO or installed
mtu-check:
	@$(SCRIPTS)/mtu-check.sh

## Per node and physical NIC: driver, speed, MTU, offloads, errors and transmit watchdogs since boot; live ISO or installed
nic-check:
	@$(SCRIPTS)/nic-check.sh

## Check api, api-int, *.apps and node names (A + PTR) against the first of NAMESERVERS
dns-check:
	@$(SCRIPTS)/dns-check.sh

#==============================================================================================
# 2. Render install-config.yaml and agent-config.yaml (always re-rendered)
#==============================================================================================

create-temp-dir:
	@mkdir -p $(TMP_DIR)/ocp && chmod 700 $(ROOT)/tmp $(TMP_DIR)

# FORCE: the real inputs are environment variables, which make cannot see as prerequisites.
# Depending only on the template would happily reuse a config rendered from yesterday's env file.
install-config.yaml: create-temp-dir FORCE
	@$(SCRIPTS)/render-install-config.sh $(TMP_DIR)/ocp/$@ && echo "✓ $(TMP_DIR)/ocp/$@"

agent-config.yaml: create-temp-dir FORCE
	@$(SCRIPTS)/render-agent-config.sh $(TMP_DIR)/ocp/$@ && echo "✓ $(TMP_DIR)/ocp/$@"

## Render both configs into tmp/ and check them
configs: install-config.yaml agent-config.yaml check-config

check-config:
	@$(SCRIPTS)/check-config.sh $(TMP_DIR)/ocp/install-config.yaml $(TMP_DIR)/ocp/agent-config.yaml

## Dry run: let openshift-install validate the rendered configs in a scratch directory (ocp/ untouched)
validate-manifests: configs
	@rm -rf $(TMP_DIR)/validate && mkdir -p $(TMP_DIR)/validate && \
	cp -p $(TMP_DIR)/ocp/install-config.yaml $(TMP_DIR)/ocp/agent-config.yaml $(TMP_DIR)/validate/
	openshift-install --dir=$(TMP_DIR)/validate agent create cluster-manifests
	@echo "✓ openshift-install accepted the configs ($(TMP_DIR)/validate/cluster-manifests)"

#==============================================================================================
# 3. Build the boot media
#==============================================================================================

## Copy the ocp directory to ocp-<timestamp>
backup-ocp-folder:
	cp -Rp $(OCP_DIR) $(OCP_DIR)-$$(date +%Y%m%d-%H%M%S)

# ocp/ holds the only copy of the kubeconfig and kubeadmin password of an installed cluster, so it
# is moved aside, never deleted, unless it is empty.
replace-ocp-folder:
	@if [ -d $(OCP_DIR) ] && [ -n "$$(find $(OCP_DIR) -type f -print -quit)" ]; then \
	  b=$(OCP_DIR)-$$(date +%Y%m%d-%H%M%S); mv $(OCP_DIR) $$b && echo "ocp/ moved to $$b"; \
	else rm -rf $(OCP_DIR); fi
	@mkdir -p $(OCP_DIR)/auth $(OCP_DIR)/openshift

## Preflight, render, move the old ocp/ aside and stage fresh configs + day-0 manifests in ocp/
prepare: validate configs replace-ocp-folder day0-manifests
	@umask 077; cp -p $(TMP_DIR)/ocp/install-config.yaml $(TMP_DIR)/ocp/agent-config.yaml $(OCP_DIR)/
	@echo "✓ configs staged in $(OCP_DIR)/ (openshift-install consumes them; the rendered copies stay in $(TMP_DIR)/ocp/)"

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
	openshift-install --dir=$(OCP_DIR) --log-level=info agent create image
	@ls -l $(AGENT_IMAGE)
	@echo "▶ next: make publish-iso (or copy the ISO yourself), boot every node from it, then: make wait"

## Copy the ISO to ISO_PUBLISH_DIR and, when ISO_URL is set, verify that the URL serves it
publish-iso:
	@[ -r $(AGENT_IMAGE) ] || { echo "❗no $(AGENT_IMAGE) - make agent-image"; exit 1; }
	@[ -n "$(ISO_PUBLISH_DIR)" ] && [ -d "$(ISO_PUBLISH_DIR)" ] || { echo "❗ISO_PUBLISH_DIR '$(ISO_PUBLISH_DIR)' is not a directory"; exit 1; }
	@# copy to .part and rename: a BMC must never be handed a half-written file
	cp $(AGENT_IMAGE) $(ISO_PUBLISH_DIR)/$(ISO_NAME).part && mv -f $(ISO_PUBLISH_DIR)/$(ISO_NAME).part $(ISO_PUBLISH_DIR)/$(ISO_NAME)
	@ls -l $(ISO_PUBLISH_DIR)/$(ISO_NAME)
	@if [ -n "$(ISO_URL)" ]; then want=$$(stat -c %s $(AGENT_IMAGE)); \
	  got=$$(curl -skLI -m 20 -o /dev/null -w '%header{content-length}' $(ISO_URL)); \
	  [ "$$got" = "$$want" ] && echo "✓ $(ISO_URL) serves $$got bytes" || { echo "❗$(ISO_URL) serves '$$got' bytes, want $$want"; exit 1; }; fi

## Make a copy of the ISO with a console password for user core (for debugging a failed boot; needs podman)
iso-password:
	@[ -r $(AGENT_IMAGE) ] || { echo "❗no $(AGENT_IMAGE) - make agent-image"; exit 1; }
	$(SCRIPTS)/iso-password.sh $(AGENT_IMAGE)

## Build PXE boot artifacts and copy them to PXE_PUBLISH_DIR (served at BOOT_ARTIFACTS_BASE_URL)
agent-pxe: prepare
	@[ -n "$(BOOT_ARTIFACTS_BASE_URL)" ] || { echo "❗BOOT_ARTIFACTS_BASE_URL is not set"; exit 1; }
	openshift-install --dir=$(OCP_DIR) --log-level=info agent create pxe-files
	@if [ -n "$(PXE_PUBLISH_DIR)" ]; then mkdir -p $(PXE_PUBLISH_DIR) && cp $(OCP_DIR)/boot-artifacts/* $(PXE_PUBLISH_DIR)/ && ls -l $(PXE_PUBLISH_DIR); \
	else echo "▶ PXE_PUBLISH_DIR is not set: copy $(OCP_DIR)/boot-artifacts/ to where $(BOOT_ARTIFACTS_BASE_URL) is served"; fi

#==============================================================================================
# 4. Boot and monitor the installation
#==============================================================================================

## Preflight + build + publish in one go; then boot the nodes and run `make wait`
install: validate dns-check agent-image publish-iso
	@echo "▶ boot every node from the ISO (make bmc-boot-iso NODE=<name> CONFIRM=yes), then: make wait"

## Wait for bootstrap-complete, then install-complete
wait: wait-for-bootstrap wait-for-install-complete

wait-for-bootstrap:
	openshift-install agent wait-for bootstrap-complete --dir $(OCP_DIR) --log-level info

wait-for-install-complete:
	openshift-install agent wait-for install-complete --dir $(OCP_DIR) --log-level info

## Follow the installer services on the rendezvous host over ssh (works before the API exists)
agent-logs:
	ssh $(SSH_OPTS) core@$(AGENT_RENDEZVOUS_IP) 'sudo journalctl -f -u assisted-service.service -u agent.service -u bootkube.service -u node-zero.service'

## ssh to NODE=<name> as core
ssh:
	$(call require_node)
	ssh $(SSH_OPTS) core@$(call node_addr,$(call node_id,$(NODE)))

## Cluster version, nodes, machine config pools and any cluster operator that is not healthy
status:
	-oc get clusterversion
	-oc get nodes -o wide
	-oc get mcp
	-@oc get co --no-headers | awk '$$3 != "True" || $$4 != "False" || $$5 != "False" {bad=1; print "❗" $$0} END {if (!bad) print "✓ all cluster operators available, not progressing, not degraded"}'

## Approve pending CSRs (twice: serving CSRs appear only after the client CSRs are approved)
csr:
	oc get csr -o go-template='{{range .items}}{{if not .status}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' | xargs -r oc adm certificate approve
	sleep 5
	oc get csr -o go-template='{{range .items}}{{if not .status}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' | xargs -r oc adm certificate approve

#==============================================================================================
# 5. BMC (Redfish) - hosts with BMnn_BMC_ADDRESS; credentials from secrets.env
#==============================================================================================

## Ask a BMC for its NICs and disks, pick the ones to install on, print env / agent-config / install-config (NODE=<name> or BMC=<address>)
discover: create-temp-dir
	@$(SCRIPTS)/discover.sh $(if $(BMC),--bmc '$(BMC)',$(NODE)) $(if $(ID),--id $(ID)) $(if $(NAME),--hostname $(NAME)) $(if $(ROLE),--role $(ROLE)) \
	  $(if $(NIC1),--nic1 $(NIC1)) $(if $(NIC2),--nic2 $(NIC2)) $(if $(DISK),--disk $(DISK)) $(if $(DATA),--data '$(DATA)') \
	  $(if $(PROTOCOL),--protocol $(PROTOCOL)) $(if $(filter yes,$(LIST)),--list)

DISCOVER_ANSWERS = $(if $(NIC1),--nic1 $(NIC1)) $(if $(NIC2),--nic2 $(NIC2)) $(if $(DISK),--disk $(DISK)) $(if $(DATA),--data '$(DATA)') $(if $(filter yes,$(LIST)),--list)

## Stage 2: boot NODE=<name> from a RHCOS live ISO and ask the running system (NIC names, by-id disks, LLDP, LACP, VLANs, network checks; saves a report.md) - CONFIRM=yes
discover-live: discover-live-confirm discover-live-iso discover-live-boot discover-live-gather
	@if [ "$(KEEP)" = yes ]; then echo "▶ $(NODE) is left running the live ISO (make ssh NODE=$(NODE)); when done: make discover-live-finish NODE=$(NODE) CONFIRM=yes"; \
	else $(SCRIPTS)/discover-live.sh finish $(NODE); fi

# first prerequisite, so a missing CONFIRM is reported before a minute is spent building the ISO
discover-live-confirm:
	$(call require_node)
	$(call require_confirm,this boots $(NODE) from the discovery ISO - it powers the machine on or force-restarts it - and powers it off afterwards)

## Build (and publish) the per-host RHCOS live ISO with the host's static network layout and your ssh key
discover-live-iso: create-temp-dir
	$(call require_node)
	@$(SCRIPTS)/discover-live.sh iso $(NODE)

## Boot NODE=<name> from the published live ISO through its BMC - CONFIRM=yes
discover-live-boot:
	$(call require_node)
	$(call require_confirm,this boots $(NODE) from the discovery ISO - it powers the machine on or force-restarts it)
	@$(SCRIPTS)/discover-live.sh boot $(NODE)

## Collect from NODE=<name> already running the live ISO (booted by hand, or with KEEP=yes), choose, print
discover-live-gather: create-temp-dir
	$(call require_node)
	@$(SCRIPTS)/discover-live.sh gather $(NODE) $(DISCOVER_ANSWERS)

## Eject the live ISO, power NODE=<name> off and remove the published ISO - CONFIRM=yes
discover-live-finish:
	$(call require_node)
	$(call require_confirm,this powers $(NODE) off)
	@$(SCRIPTS)/discover-live.sh finish $(NODE)

## Model, serial, power, health, NIC MACs/links and drives of every node from its BMC (read-only)
inventory:
	@$(foreach id,$(BMC_IDS),$(SCRIPTS)/redfish.sh $(id) inventory;)

## Every CPU socket of every node from its BMC (read-only)
cpus:
	@$(foreach id,$(BMC_IDS),$(SCRIPTS)/redfish.sh $(id) cpus;)

## Every populated DIMM of every node from its BMC (read-only)
memory:
	@$(foreach id,$(BMC_IDS),$(SCRIPTS)/redfish.sh $(id) memory;)

## Power state of every node through its BMC (read-only; proves address and credentials)
bmc-status:
	@[ -n "$(BMC_IDS)" ] || { echo "❗no BMnn_BMC_ADDRESS in $(ENVFILE)"; exit 1; }
	@rc=0; $(foreach id,$(BMC_IDS),$(SCRIPTS)/redfish.sh $(id) status || rc=1;) \
	[ $$rc -eq 0 ] || echo "❗a BMC is unreachable - check BMnn_BMC_ADDRESS and $(SECRETS_FILE)"; exit $$rc

## Power on NODE=<name>
bmc-on:
	$(call require_node)
	$(SCRIPTS)/redfish.sh $(NODE) on

## Force power off NODE=<name> CONFIRM=yes
bmc-off:
	$(call require_node)
	$(call require_confirm,hard power-off of $(NODE))
	$(SCRIPTS)/redfish.sh $(NODE) off

## Force restart NODE=<name> CONFIRM=yes
bmc-restart:
	$(call require_node)
	$(call require_confirm,hard restart of $(NODE))
	$(SCRIPTS)/redfish.sh $(NODE) restart

## Set a one-time boot from virtual CD on NODE=<name>
bmc-boot-cd:
	$(call require_node)
	$(SCRIPTS)/redfish.sh $(NODE) boot-cd

## Show the virtual CD (inserted, image) of every node (read-only)
bmc-media-status:
	@rc=0; $(foreach id,$(BMC_IDS),$(SCRIPTS)/redfish.sh $(id) media-status || rc=1;) exit $$rc

## Insert ISO_URL as the virtual CD of NODE=<name>
bmc-media-insert:
	$(call require_node)
	$(SCRIPTS)/redfish.sh $(NODE) insert $(ISO_URL)

## Eject the virtual CD of NODE=<name> (do this once the node has installed to disk)
bmc-media-eject:
	$(call require_node)
	$(SCRIPTS)/redfish.sh $(NODE) eject

## Boot NODE=<name> from the agent ISO CONFIRM=yes: insert ISO_URL, one-time CD boot, power on (or force restart)
bmc-boot-iso:
	$(call require_node)
	$(call require_confirm,virtual-media boot of $(NODE) from $(ISO_URL) - powers it on or force-restarts it)
	@[ -n "$(ISO_URL)" ] || { echo "❗ISO_URL is not set"; exit 1; }
	@# a BMC refuses InsertMedia while an image is attached, without saying so; the host then boots the old ISO
	@if $(SCRIPTS)/redfish.sh $(NODE) media-status | grep -q 'inserted=true'; then $(SCRIPTS)/redfish.sh $(NODE) eject; fi
	$(SCRIPTS)/redfish.sh $(NODE) insert $(ISO_URL)
	$(SCRIPTS)/redfish.sh $(NODE) boot-cd
	@if $(SCRIPTS)/redfish.sh $(NODE) status | grep -qw On; then $(SCRIPTS)/redfish.sh $(NODE) restart; else $(SCRIPTS)/redfish.sh $(NODE) on; fi

#==============================================================================================
# 6. Two-node with fencing (TOPOLOGY=tnf)
#==============================================================================================

## Nodes, etcd operator and pacemaker status (over ssh, so it works while the API is down)
tnf-status:
	$(call require_topology,tnf)
	-oc get nodes -o wide
	-oc get co etcd kube-apiserver
	ssh $(SSH_OPTS) core@$(call node_addr,$(firstword $(MASTER_IDS))) 'sudo pcs status --full'

## Pacemaker fencing (stonith) devices and their configuration (BMC password masked)
fencing-status:
	$(call require_topology,tnf)
	ssh $(SSH_OPTS) core@$(call node_addr,$(firstword $(MASTER_IDS))) 'sudo pcs stonith status; echo; sudo pcs stonith config' | sed -E 's/(password=).*/\1********/'

## Fence NODE=<name> from its peer through pacemaker - a real power cycle - CONFIRM=yes
fencing-test:
	$(call require_topology,tnf)
	$(call require_node)
	$(call require_confirm,pacemaker will power-cycle $(NODE))
	ssh $(SSH_OPTS) core@$(call node_addr,$(firstword $(filter-out $(call node_id,$(NODE)),$(MASTER_IDS)))) 'sudo pcs stonith fence $($(call node_id,$(NODE))_HOSTNAME) && sudo pcs status'

#==============================================================================================
# 7. Day 2 - local baseline (postinstall/), then hand off to Argo CD
#==============================================================================================

## Run the DAY2 list in order (default: nmstate storage registry gitops)
day2:
	@for t in $(DAY2); do echo "=== make $$t"; $(MAKE) --no-print-directory $$t || exit 1; done

## Prove day 2 by using it: a PVC that takes a write, an image built, pushed and pulled on the other nodes
smoke-test:
	@$(SCRIPTS)/smoke-test.sh

## Install the NMState operator and instance
nmstate:
	oc apply -k $(POSTINSTALL_DIR)/10-nmstate/operator
	$(call wait_for_crd,nmstates.nmstate.io)
	$(call apply_retry,$(POSTINSTALL_DIR)/10-nmstate/instance)

## Install storage as selected by STORAGE=lvms|odf|odf-tnf (on BMnn_DATA_DEVICES), nfs-csi (NFS_SERVER, NFS_SHARE) or none
storage: create-temp-dir
	@$(SCRIPTS)/day2-storage.sh install

## Wipe every BMnn_DATA_DEVICES disk on its node (signatures, first and last 32 MiB) - CONFIRM=yes
storage-wipe:
	$(call require_confirm,this destroys all data on: $(foreach id,$(NODE_IDS),$($(id)_DATA_DEVICES)))
	@$(SCRIPTS)/day2-storage.sh wipe

## Storage health for the selected STORAGE backend
storage-status:
	@$(SCRIPTS)/day2-storage.sh status

## Image registry on a PVC (REGISTRY_STORAGE_CLASS, default: the default StorageClass) or, with REGISTRY_STORAGE=s3, in an S3 bucket
registry:
	@$(SCRIPTS)/day2-registry.sh

## Install OpenShift Virtualization (operator + HyperConverged)
virt:
	oc apply -k $(POSTINSTALL_DIR)/40-virt/operator
	$(call wait_for_crd,hyperconvergeds.hco.kubevirt.io)
	$(call apply_retry,$(POSTINSTALL_DIR)/40-virt/instance)
	oc wait hyperconverged/kubevirt-hyperconverged -n openshift-cnv --for condition=Available --timeout=1800s
	@# ODF adds a virtualization-tuned RBD class once it sees CNV; make it the default for VM disks
	@case "$(STORAGE)" in odf*) echo "waiting for StorageClass ocs-storagecluster-ceph-rbd-virtualization"; t=0; \
	  until oc get sc ocs-storagecluster-ceph-rbd-virtualization >/dev/null 2>&1; do \
	    t=$$((t+10)); [ $$t -le 600 ] || { echo "ℹ not there after 10 min - re-run make virt later"; exit 0; }; sleep 10; done; \
	  oc annotate sc ocs-storagecluster-ceph-rbd-virtualization --overwrite storageclass.kubevirt.io/is-default-virt-class=true;; esac

## htpasswd identity provider from HTPASSWD_FILE (create it with: htpasswd -c -B <file> <user>)
auth-htpasswd:
	@[ -r "$(HTPASSWD_FILE)" ] || { echo "❗HTPASSWD_FILE '$(HTPASSWD_FILE)' is not readable - create it with: htpasswd -c -B <file> <user>"; exit 1; }
	@oc create secret generic htpass-secret -n openshift-config --from-file=htpasswd=$(HTPASSWD_FILE) --dry-run=client -o yaml | oc apply -f -
	oc patch oauth cluster --type merge --patch-file $(POSTINSTALL_DIR)/50-auth/oauth-htpasswd.yaml

## Create group cluster-admins bound to cluster-admin and add CLUSTER_ADMIN_USERS to it
cluster-admins:
	@[ -n "$(CLUSTER_ADMIN_USERS)" ] || { echo "❗CLUSTER_ADMIN_USERS is not set"; exit 1; }
	oc get group cluster-admins >/dev/null 2>&1 || oc adm groups new cluster-admins
	oc adm policy add-cluster-role-to-group cluster-admin cluster-admins
	oc adm groups add-users cluster-admins $(CLUSTER_ADMIN_USERS)

## OpenShift GitOps, then hand the rest of day 2 to Argo CD: root Application from GITOPS_REPO_URL
gitops: create-temp-dir
	oc apply -k $(POSTINSTALL_DIR)/90-gitops/operator
	$(call wait_for_crd,argocds.argoproj.io)
	@echo "waiting for ArgoCD openshift-gitops"; t=0; until oc get argocd openshift-gitops -n openshift-gitops >/dev/null 2>&1; do \
	  t=$$((t+10)); [ $$t -le 900 ] || { echo "❗no ArgoCD openshift-gitops"; exit 1; }; sleep 10; done
	oc patch argocd openshift-gitops -n openshift-gitops --type merge --patch-file $(POSTINSTALL_DIR)/90-gitops/instance/rbac-patch.yaml
	oc wait argocd openshift-gitops -n openshift-gitops --for=jsonpath='{.status.phase}'=Available --timeout=600s
	@if [ "$(GITOPS_CLUSTER_ADMIN)" = yes ]; then oc apply -f $(POSTINSTALL_DIR)/90-gitops/instance/cluster-admin-binding.yaml; fi
	@if [ -n "$(GITOPS_REPO_KEY_FILE)" ]; then [ -r "$(GITOPS_REPO_KEY_FILE)" ] || { echo "❗GITOPS_REPO_KEY_FILE not readable"; exit 1; }; \
	  oc create secret generic repo-root -n openshift-gitops --from-literal=type=git --from-literal=url=$(GITOPS_REPO_URL) \
	    --from-file=sshPrivateKey=$(GITOPS_REPO_KEY_FILE) --dry-run=client -o yaml | oc apply -f - && \
	  oc label secret repo-root -n openshift-gitops --overwrite argocd.argoproj.io/secret-type=repository; fi
	@if [ -n "$(GITOPS_REPO_URL)" ]; then $(SCRIPTS)/render.sh $(POSTINSTALL_DIR)/90-gitops/root-app.yaml.tpl | oc apply -f - && \
	  echo "✓ root Application '$(CLUSTER_NAME)-root' -> $(GITOPS_REPO_URL) $(GITOPS_REPO_PATH) @ $(GITOPS_REPO_REVISION)"; \
	else echo "ℹ GITOPS_REPO_URL is not set: Argo CD is installed, no root Application created"; fi
	@echo "Argo CD: https://$$(oc get route openshift-gitops-server -n openshift-gitops -o jsonpath='{.spec.host}')"

#-- OVS balance-slb (NET_LAYOUT=slb-vlan) ------------------------------------------------------

## Render the br-ex balance-slb MachineConfigs into tmp/ for review
slb-machineconfig: create-temp-dir
	@rm -rf $(TMP_DIR)/slb && $(SCRIPTS)/gen-slb-machineconfig.sh $(TMP_DIR)/slb

## Apply the balance-slb pivot to a running cluster: MachineConfig, then one node at a time drain + reboot + verify - CONFIRM=yes
slb-pivot: slb-machineconfig
	$(call require_confirm,this replaces the node uplink configuration and reboots every node one at a time; the switch ports must NOT be in a LAG)
	oc apply -f $(TMP_DIR)/slb/
	@echo "waiting for the MachineConfigPools to pick the files up"; sleep 30
	oc wait mcp --all --for=condition=Updated --timeout=45m
	@$(SCRIPTS)/slb-rollout.sh
	@echo "▶ make slb-check"

## Reboot (drain, reboot, verify, uncordon) every slb-vlan node that is not on balance-slb yet; resumes an interrupted slb-pivot - CONFIRM=yes
slb-rollout:
	$(call require_confirm,this drains and reboots every node that has not applied the balance-slb state)
	@$(SCRIPTS)/slb-rollout.sh

## Verify on every node that both bond members are real NICs and br-ex carries the node address
slb-check:
	@rc=0; for n in $$(oc get nodes -o name); do echo "== $$n"; \
	  oc debug -q $$n -- chroot /host bash -c 'ovs-appctl bond/show ovs-bond | grep -E "^(bond_mode|member|  may_enable)"; \
	    for m in $$(ovs-vsctl list-ifaces br-phy | grep -v ^patch); do [ -e /sys/class/net/$$m/device ] && echo "✓ $$m is a physical NIC" || { echo "❗$$m is NOT a physical NIC (OVS made it up)"; exit 1; }; done; \
	    for m in br-ex $$(ovs-vsctl list-ifaces br-phy | grep -v ^patch); do [ "$$(cat /sys/class/net/$$m/mtu)" = "$(or $(MACHINE_MTU),1500)" ] && echo "✓ $$m MTU $(or $(MACHINE_MTU),1500)" || { echo "❗$$m MTU is $$(cat /sys/class/net/$$m/mtu), expected $(or $(MACHINE_MTU),1500)"; exit 1; }; done; \
	    ip -4 -br addr show br-ex' || rc=1; done; exit $$rc

#-- Disconnected -------------------------------------------------------------------------------

## Render the oc-mirror ImageSetConfiguration into tmp/ for review
mirror-config: create-temp-dir
	@$(SCRIPTS)/render.sh $(TEMPLATE_DIR)/mirror/imageset-config.yaml.tpl > $(TMP_DIR)/imageset-config.yaml && echo "✓ $(TMP_DIR)/imageset-config.yaml"

## Mirror the release and operators to MIRROR_REGISTRY with oc-mirror v2 (run where the internet is reachable)
mirror: mirror-config
	@[ -n "$(MIRROR_REGISTRY)" ] || { echo "❗MIRROR_REGISTRY is not set"; exit 1; }
	@command -v oc-mirror >/dev/null || { echo "❗oc-mirror not found: make clients CLIENTS='ocp butane yq oc-mirror'"; exit 1; }
	oc-mirror --v2 --config $(TMP_DIR)/imageset-config.yaml --workspace file://$(MIRROR_WORKSPACE) docker://$(MIRROR_REGISTRY)
	@ls -l $(MIRROR_WORKSPACE)/working-dir/cluster-resources/

## Apply the IDMS/ITMS/CatalogSources oc-mirror generated and disable the default catalog sources
mirror-apply:
	@ls $(MIRROR_WORKSPACE)/working-dir/cluster-resources/*.yaml >/dev/null 2>&1 || { echo "❗no cluster-resources in $(MIRROR_WORKSPACE) - make mirror"; exit 1; }
	oc patch operatorhub cluster --type merge -p '{"spec":{"disableAllDefaultSources":true}}'
	oc apply -f $(MIRROR_WORKSPACE)/working-dir/cluster-resources/
	oc get catalogsource -n openshift-marketplace

#==============================================================================================
# Utilities
#==============================================================================================

## Replace the cluster's global pull secret with PULL_SECRET_FILE (the old one is saved in tmp/)
update-pull-secret: create-temp-dir
	@umask 077; oc get secret pull-secret -n openshift-config --template='{{index .data ".dockerconfigjson" | base64decode}}' > $(TMP_DIR)/global-pull-secret.json.$$(date +%Y%m%d-%H%M%S)
	oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson=$(PULL_SECRET_FILE)

## Print a SHA-512 crypt password hash (prompts; for a core-user password MachineConfig)
generate-password:
	openssl passwd -6

## Remove tmp/<cluster> (rendered configs). ocp/ is kept: it holds the kubeconfig
clean:
	rm -rf $(TMP_DIR)

## This help screen
help:
	@awk '/^#=+$$/ { getline; if ($$0 ~ /^# /) printf "\n\x1b[1m%s\x1b[0m\n", substr($$0, 3); next } \
	/^[a-zA-Z0-9_.-]+:/ { if (match(last, /^## /)) { t = $$1; sub(/:.*/, "", t); printf "  \x1b[32m%-22s\x1b[0m %s\n", t, substr(last, 4) } } \
	{ last = $$0 }' $(MAKEFILE_LIST)
	@printf "\nTypical run:  make init EXAMPLE=sno  ->  edit cluster.env  ->  make clients validate dns-check\n"
	@printf "              make validate-manifests  ->  make agent-image publish-iso  ->  boot  ->  make wait  ->  make day2\n"
	@printf "Docs:         QUICKSTART.md, USAGE.md, README.md, docs/\n"

FORCE:
