#!/usr/bin/env bash
#
# check-config.sh <install-config.yaml> <agent-config.yaml>
#
# Fail if a rendered config is invalid, incomplete or inconsistent with itself. Every check here
# is for a mistake that openshift-install either accepts or reports late and unhelpfully.
# All problems are listed before exiting, so one run shows everything there is to fix.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
ic="${1:?usage: check-config.sh <install-config.yaml> <agent-config.yaml>}"
ac="${2:?usage: check-config.sh <install-config.yaml> <agent-config.yaml>}"

rc=0
fail() { echo "❗$*" >&2; rc=1; }

for f in "$ic" "$ac"; do
  yq -e . "$f" >/dev/null 2>&1 || { fail "$f is not valid YAML"; continue; }
  # Secret fields are removed before looking: a password may legitimately contain "${", and a
  # matching line is printed.
  ph=$(yq 'del(.pullSecret, .additionalTrustBundle, .controlPlane.fencing.credentials[]?.password, .controlPlane.fencing.credentials[]?.username)' "$f" \
        | grep -E 'CHANGEME|\$\{' || true)
  if [ -n "$ph" ]; then fail "$f has placeholders:"; sed 's/^ */    /' <<<"$ph" >&2; fi
done
[ "$rc" -eq 0 ] || exit 1

# host counts: agent-config vs install-config
for pair in master:.controlPlane.replicas worker:.compute[0].replicas arbiter:.arbiter.replicas; do
  role=${pair%%:*}; path=${pair#*:}
  have=$(R="$role" yq '[.hosts[] | select(.role == strenv(R))] | length' "$ac")
  want=$(yq "$path // 0" "$ic")
  [ "$have" = "$want" ] || fail "$have $role host(s) in agent-config, install-config expects $want"
done

dups=$(yq '.hosts[].hostname' "$ac" | sort | uniq -d | xargs)
[ -z "$dups" ] || fail "duplicate hostname: $dups"
dups=$(yq '.hosts[].interfaces[].macAddress' "$ac" | tr 'A-F' 'a-f' | sort | uniq -d | xargs)
[ -z "$dups" ] || fail "duplicate MAC address: $dups"
dups=$(yq '.hosts[].networkConfig.interfaces[].ipv4.address[]?.ip' "$ac" | sort | uniq -d | xargs)
[ -z "$dups" ] || fail "duplicate IP address: $dups"

# deviceName accepts /dev/... and /dev/disk/by-path/... only
if yq '.hosts[].rootDeviceHints.deviceName // ""' "$ac" | grep -q '^/dev/disk/by-id/'; then
  fail "rootDeviceHints.deviceName does not accept /dev/disk/by-id; use BMnn_ROOT_SERIAL or BMnn_ROOT_WWN"
fi

# The rendezvous host becomes the bootstrap node; it must be a master. With DHCP the address is
# not in the file, so it can only be checked against the BMnn_IP documentation value, if given.
rip=$(yq '.rendezvousIP' "$ac")
static_ips=$(yq '.hosts[] | select(.role == "master") | .networkConfig.interfaces[].ipv4.address[]?.ip' "$ac")
if [ -n "$static_ips" ]; then
  grep -qxF "$rip" <<<"$static_ips" || fail "rendezvousIP $rip is not the address of a master (masters: $(xargs <<<"$static_ips"))"
else
  echo "ℹ DHCP layout: make sure $rip is the reserved address of a master" >&2
fi

# OVN-Kubernetes Geneve needs 100 bytes; a pod MTU above machine MTU - 100 drops large packets
if [ -n "${CLUSTER_NETWORK_MTU:-}" ] && [ -n "${MACHINE_MTU:-}" ]; then
  [ "$CLUSTER_NETWORK_MTU" -le "$((MACHINE_MTU - 100))" ] || fail "CLUSTER_NETWORK_MTU $CLUSTER_NETWORK_MTU > MACHINE_MTU $MACHINE_MTU - 100 (OVN Geneve overhead)"
fi
if [ -n "${MACHINE_MTU:-}" ]; then
  n=$(M="$MACHINE_MTU" yq '[.hosts[].networkConfig.interfaces[] | select(has("mtu") and .mtu != env(M))] | length' "$ac")
  [ "$n" = 0 ] || fail "$n interface(s) in agent-config have an mtu other than MACHINE_MTU=$MACHINE_MTU"
fi

# Every static node address must be inside one of the machine networks, and its gateway on its own
# subnet: with nodes in different networks a typo here gives a node that installs and then cannot
# reach the others.
nets=$(yq '.networking.machineNetwork[].cidr' "$ic" | xargs)
in_nets() { local n; for n in $nets; do if ip_in_cidr "$1" "$n"; then return 0; fi; done; return 1; }
while read -r h ip plen gw; do
  [ -n "$ip" ] || continue
  in_nets "$ip" || fail "$h: address $ip is in none of the machine networks ($nets)"
  if [ -n "$gw" ] && [ "$gw" != null ]; then
    ip_in_cidr "$gw" "$ip/$plen" || fail "$h: gateway $gw is not in the subnet of $ip/$plen"
  fi
done < <(yq '.hosts[] | .hostname as $h | (.networkConfig.routes.config[0]."next-hop-address" // "null") as $g
  | .networkConfig.interfaces[] | select(.ipv4.address) | [$h, .ipv4.address[0].ip, .ipv4.address[0]."prefix-length", $g] | join(" ")' "$ac")

# VIPs must not be a node address. With the cluster's own load balancer they are two different free
# addresses in the (first) machine network. With a load balancer you run (loadBalancer.type
# UserManaged) they are that balancer's address: both may be the same, and the install service
# on the node still wants each one inside a machine network (assisted-service
# VerifyVipWithMachineNetworkList), so the balancer's network is listed in MACHINE_NETWORK_CIDR.
lb=$(yq '.platform.baremetal.loadBalancer.type // "ClusterManaged"' "$ic")
for vip in $(yq '.platform.baremetal.apiVIPs[]?, .platform.baremetal.ingressVIPs[]?' "$ic"); do
  if yq '.hosts[].networkConfig.interfaces[].ipv4.address[]?.ip' "$ac" | grep -qxF "$vip"; then fail "VIP $vip is also a node address"; fi
  if ! in_nets "$vip"; then
    if [ "$lb" = UserManaged ]; then
      fail "VIP $vip (your load balancer) is in none of the machine networks ($nets): add the load balancer's network to MACHINE_NETWORK_CIDR, or the install stops at 'api vip ... does not belong to machine-network-cidr'"
    else
      fail "VIP $vip is in none of the machine networks ($nets)"
    fi
  fi
done
if [ "$lb" != UserManaged ] && [ "$(yq '.platform.baremetal.apiVIPs[0] // ""' "$ic")" != "" ] && \
   [ "$(yq '.platform.baremetal.apiVIPs[0]' "$ic")" = "$(yq '.platform.baremetal.ingressVIPs[0]' "$ic")" ]; then
  fail "VIP_API and VIP_INGRESS are the same address (allowed only with LOAD_BALANCER=UserManaged)"
fi
if [ "$lb" != UserManaged ] && [ "$(yq '.platform | has("baremetal")' "$ic")" = true ] && [ "$(wc -w <<<"$nets")" -gt 1 ]; then
  echo "⚠  several machine networks with the cluster's own load balancer: its VIPs cannot move between subnets, so every control-plane node must be in the VIPs' network (or set LOAD_BALANCER=UserManaged)" >&2
fi

# two-node with fencing: one credential per master, names matching, nothing empty
if [ "$(yq '.controlPlane | has("fencing")' "$ic")" = true ]; then
  hosts=$(yq '.hosts[] | select(.role == "master") | .hostname' "$ac" | sort | xargs)
  fence=$(yq '.controlPlane.fencing.credentials[].hostName' "$ic" | sort | xargs)
  [ "$hosts" = "$fence" ] || fail "fencing hostNames ($fence) != master hostnames ($hosts)"
  n=$(yq '[.controlPlane.fencing.credentials[] | select(.username == "" or .password == "" or .address == "")] | length' "$ic")
  [ "$n" = 0 ] || fail "$n fencing credential(s) with an empty address, username or password"
fi

[ "$(yq '.pullSecret | length' "$ic")" -gt 10 ] || fail "empty pullSecret"
yq '.pullSecret' "$ic" | jq -e '.auths | length > 0' >/dev/null 2>&1 || fail "pullSecret has no .auths entries"
[ "$(yq '.sshKey | length' "$ic")" -gt 20 ] || fail "empty sshKey"

# the installer only warns about this one; a mirror it cannot authenticate to fails much later
for reg in $(yq '.imageDigestSources[]?.mirrors[]' "$ic" | cut -d/ -f1 | sort -u); do
  yq '.pullSecret' "$ic" | R="$reg" jq -e '.auths | has(env.R)' >/dev/null 2>&1 || fail "mirror registry $reg has no entry in the pull secret ($PULL_SECRET_FILE)"
done
if [ "$(yq 'has("imageDigestSources")' "$ic")" = true ] && [ "$(yq 'has("additionalTrustBundle")' "$ic")" != true ]; then
  echo "⚠  imageDigestSources is set but there is no additionalTrustBundle: fine only if the mirror's certificate is publicly trusted" >&2
fi

if [ "$rc" -eq 0 ]; then echo "✓ rendered configs are complete and consistent"; fi
exit "$rc"
