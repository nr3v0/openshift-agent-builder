#!/usr/bin/env bash
#
# ssh-node.sh <BMnn|hostname> [command ...]      ssh to a node as core
# ssh-node.sh -a <address> [command ...]         the same, to an address that is not a host block
#
# One place decides what "the node's address" is (lib.sh host_addr: the static IP, or the node's
# full name for a DHCP host) and which ssh options are used (lib.sh node_ssh).

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
usage="usage: ssh-node.sh <BMnn|hostname> | -a <address> [command ...]"
if [ "${1:-}" = -a ]; then addr="${2:?$usage}"; shift 2
else addr=$(host_addr "$(resolve_host "${1:?$usage}")"); shift; fi
node_ssh "$addr" "$@"
