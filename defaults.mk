# defaults.mk - tool defaults, in one place. The Makefile includes this file; scripts/lib.sh reads
# the same lines, so a script run by hand and a make target agree. These describe how the builder
# behaves, not your site: override any of them in cluster.env.
# Format: NAME ?= value, one per line, no Make functions (lib.sh does not expand them).
TOPOLOGY ?= standard
RELEASE_CHANNEL ?= stable
ARCHITECTURE ?= amd64
BUTANE_SPEC ?= 4.20.0
STORAGE ?= none
DAY2 ?= nmstate storage registry gitops
SLB_PIVOT ?= day2
LOAD_BALANCER ?= ClusterManaged
SLB_MEMBER_MATCH ?= name
BMC_CERT_VERIFICATION ?= true
REGISTRY_STORAGE ?= pvc
REGISTRY_SIZE ?= 100Gi
REGISTRY_REPLICAS ?= 2
GITOPS_REPO_REVISION ?= main
GITOPS_REPO_PATH ?= .
# host blocks are BM01 .. BM<MAX_HOSTS>
MAX_HOSTS ?= 32
