#!/usr/bin/env bash
#
# validate.sh - check the env file, the credential files and the tools. No network access.
# Every problem is listed before exiting, so one run shows everything there is to fix.
#
# The env file is included by Make, so it is code: a value is checked here for the shape it must
# have (a host name is a host name, an address is an address) before anything else uses it in a
# command. Review an env file you were given as you would review a script.

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
envfile="${ENVFILE:-cluster.env}"; secrets="${SECRETS_FILE:-secrets.env}"
rc=0
bad() { echo "❗$*"; rc=1; }

[ -r "$envfile" ] || { echo "❗$envfile not found - make init EXAMPLE=<name>"; exit 1; }
if grep -nE '^[A-Za-z0-9_]+[[:space:]]*[:?+]?=.*([[:space:]]+#.*|[[:space:]]+)$' "$envfile"; then
  bad "$envfile: the lines above end in blanks or a trailing comment - Make keeps them in the value. Put comments on their own line"
fi
for v in CLUSTER_NAME BASE_DOMAIN RELEASE_VERSION NET_LAYOUT AGENT_RENDEZVOUS_IP PULL_SECRET_FILE SSH_PUB_KEY_FILE; do
  [ -n "${!v:-}" ] || bad "$v is not set in $envfile"
done

# shapes
name_re='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$'
ip_re='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
mac_re='^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$'
shape() { # shape <variable> <regex> <what it should be> - every word of the value must match
  local w
  for w in ${!1:-}; do [[ "$w" =~ $2 ]] || bad "$1: '$w' is not $3"; done
}
shape CLUSTER_NAME "$name_re" "a DNS label"
shape BASE_DOMAIN "$name_re" "a DNS domain"
shape NODE_DOMAIN "$name_re" "a DNS domain"
for v in AGENT_RENDEZVOUS_IP GATEWAY NAMESERVERS VIP_API VIP_INGRESS DNS_API_IP DNS_INGRESS_IP; do shape "$v" "$ip_re" "an IPv4 address"; done
shape MACHINE_VLAN '^[0-9]{1,4}$' "a VLAN id"
shape MACHINE_MTU '^[0-9]{3,4}$' "an MTU"
shape MACHINE_PREFIX '^[0-9]{1,2}$' "a prefix length"
shape MACHINE_NETWORK_CIDR '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$' "a network in CIDR form (several, separated by spaces, when nodes are in different networks)"
shape LOAD_BALANCER '^(ClusterManaged|UserManaged)$' "ClusterManaged or UserManaged"
# true|false; Enabled|Disabled are still accepted from env files written before the change
shape SLB_MEMBER_MATCH '^(name|mac)$' "name or mac"
shape BMC_CERT_VERIFICATION '^(true|True|TRUE|false|False|FALSE|Enabled|Disabled)$' "true or false"
ids=$(host_ids | xargs)
[ -n "$ids" ] || bad "no BMnn_HOSTNAME block in $envfile"
for id in $ids; do
  shape "${id}_HOSTNAME" "$name_re" "a host name (lower case letters, digits, hyphens)"
  shape "${id}_IP" "$ip_re" "an IPv4 address"
  shape "${id}_GATEWAY" "$ip_re" "an IPv4 address"; shape "${id}_NAMESERVERS" "$ip_re" "an IPv4 address"
  shape "${id}_LABELS" '^[A-Za-z0-9._/-]+=[A-Za-z0-9._-]*$' "a key=value node label"
  shape "${id}_VLAN" '^[0-9]{1,4}$' "a VLAN id"; shape "${id}_PREFIX" '^[0-9]{1,2}$' "a prefix length"
  shape "${id}_MAC_1" "$mac_re" "a MAC address"; shape "${id}_MAC_2" "$mac_re" "a MAC address"
  shape "${id}_NIC_1" '^[A-Za-z0-9._-]{1,15}$' "an interface name"; shape "${id}_NIC_2" '^[A-Za-z0-9._-]{1,15}$' "an interface name"
  shape "${id}_ROLE" '^(master|arbiter|worker)$' "master, arbiter or worker"
  shape "${id}_ROOT_SERIAL" '^[A-Za-z0-9._:-]+$' "a serial number"
  shape "${id}_ROOT_WWN" '^(0x[0-9a-fA-F]+|eui\.[0-9a-fA-F]+)$' "a WWN (0x... or eui....)"
  shape "${id}_DATA_DEVICES" '^/dev/disk/by-[a-z]+/[A-Za-z0-9._:+=@-]+$' "a /dev/disk/by-* path"
  shape "${id}_BMC_ADDRESS" '^[A-Za-z0-9+.-]+://[][A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?$' "a BMC URL"
  shape "${id}_VMEDIA" '^https?://[][A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?$' "a URL"
done

# credential files
if command -v jq >/dev/null; then
  jq -e .auths "${PULL_SECRET_FILE:-}" >/dev/null 2>&1 || bad "pull secret unreadable or not JSON: ${PULL_SECRET_FILE:-}"
fi
[ -r "${SSH_PUB_KEY_FILE:-}" ] || bad "ssh public key unreadable: ${SSH_PUB_KEY_FILE:-}"
if [ -e "$secrets" ] && [ "$(stat -c %a "$secrets")" != 600 ]; then bad "$secrets should be mode 600 (chmod 600 $secrets)"; fi
if git -C "$ROOT" ls-files --error-unmatch "$secrets" >/dev/null 2>&1; then bad "$secrets is tracked by git - remove it from the index"; fi

# tools
for t in openshift-install oc yq jq butane envsubst curl; do
  command -v "$t" >/dev/null || bad "missing tool: $t (make clients)"
done
if command -v yq >/dev/null && ! yq --version 2>&1 | grep -q mikefarah; then bad "yq must be mikefarah/yq v4 (make clients)"; fi
command -v nmstatectl >/dev/null || echo "ℹ nmstatectl not found: network configs will not be validated locally"
if command -v openshift-install >/dev/null; then
  v=$(openshift-install version | head -1 | awk '{print $2}')
  case "$v" in "${RELEASE_VERSION:-}"*) ;; *) bad "openshift-install is $v, RELEASE_VERSION is ${RELEASE_VERSION:-} (make clients)" ;; esac
fi

if [ "$rc" -eq 0 ]; then
  echo "✅ environment OK: ${CLUSTER_NAME}.${BASE_DOMAIN}, ${TOPOLOGY}, nodes: $(for id in $ids; do hv "$id" HOSTNAME; echo -n ' '; done)"
fi
exit "$rc"
