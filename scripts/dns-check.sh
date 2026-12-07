#!/usr/bin/env bash
#
# dns-check.sh - verify the DNS records an agent-based install needs, before building anything.
#
#   api.<cluster>.<domain>        -> VIP_API       (platform none / SNO: any answer is accepted
#   api-int.<cluster>.<domain>    -> VIP_API        and shown, because there is no VIP to compare)
#   test.apps.<cluster>.<domain>  -> VIP_INGRESS   (proves the *.apps wildcard)
#   <host>.<NODE_DOMAIN>          -> BMnn_IP, and the PTR back   (hosts with a static IP)
#
# A load balancer in front of the cluster: DNS then points at the balancer, not at the VIPs.
#   DNS_API_IP       what api must resolve to (default VIP_API). api-int may resolve to it or to
#                    VIP_API: both work, the nodes answer api-int themselves on a bare-metal platform
#   DNS_INGRESS_IP   what *.apps must resolve to (default VIP_INGRESS)
# On a single-node / platform-none cluster, where there are no VIPs, setting them turns "any
# answer" into a comparison.
#
# Queries go to the first of NAMESERVERS, the server the nodes themselves will use. A missing
# record does not stop the installer from starting; it stops it 40 minutes in.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
command -v dig >/dev/null || die "dns-check needs dig (bind-utils)"
ns="${DNS_CHECK_SERVER:-}"; [ -n "$ns" ] || { read -r ns _ <<<"${NAMESERVERS:-}"; }
[ -n "$ns" ] || die "NAMESERVERS is not set (or pass DNS_CHECK_SERVER=<ip>)"
d="${CLUSTER_NAME:?}.${BASE_DOMAIN:?}"; nd="${NODE_DOMAIN:-$d}"
rc=0
q() { dig +short +time=2 +tries=1 "@$ns" "$@" | tail -1; }
chk() { # chk <name> <expected ip, or empty to accept any> [second acceptable ip]
  local got; got=$(q "$1")
  if [ -z "$got" ]; then echo "❗$1 -> no answer from $ns"; rc=1
  elif [ -z "$2" ]; then echo "✓ $1 -> $got"
  elif [ "$got" = "$2" ] || { [ -n "${3:-}" ] && [ "$got" = "$3" ]; }; then echo "✓ $1 -> $got"
  else echo "❗$1 -> $got, want $2${3:+ or $3}"; rc=1; fi
}
api="${DNS_API_IP:-${VIP_API:-}}"; apps="${DNS_INGRESS_IP:-${VIP_INGRESS:-}}"

echo "DNS server $ns, cluster domain $d, node domain $nd"
[ -z "${DNS_API_IP:-}" ] || echo "load balancer for the API: DNS should give $DNS_API_IP${VIP_API:+ (in front of VIP $VIP_API)}"
[ -z "${DNS_INGRESS_IP:-}" ] || echo "load balancer for ingress: DNS should give $DNS_INGRESS_IP${VIP_INGRESS:+ (in front of VIP $VIP_INGRESS)}"
chk "api.$d" "$api"
if [ -n "${DNS_API_IP:-}" ] && [ -n "${VIP_API:-}" ] && [ "$DNS_API_IP" != "$VIP_API" ]; then chk "api-int.$d" "$api" "$VIP_API"; else chk "api-int.$d" "$api"; fi
chk "test.apps.$d" "$apps"
for id in $(host_ids); do
  h=$(hv "$id" HOSTNAME); ip=$(hv "$id" IP); fq="${h%%.*}.$nd"
  [[ "$h" == *.* ]] && fq="$h"
  chk "$fq" "$ip"
  [ -n "$ip" ] || continue
  r=$(q -x "$ip")
  if [ "$r" = "$fq." ]; then echo "✓ PTR $ip -> $r"; else echo "❗PTR $ip -> '${r}', want $fq."; rc=1; fi
done
exit "$rc"
