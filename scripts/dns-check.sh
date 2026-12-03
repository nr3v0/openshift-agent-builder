#!/usr/bin/env bash
#
# dns-check.sh - verify the DNS records an agent-based install needs, before building anything.
#
#   api.<cluster>.<domain>        -> VIP_API       (platform none / SNO: any answer is accepted
#   api-int.<cluster>.<domain>    -> VIP_API        and shown, because there is no VIP to compare)
#   test.apps.<cluster>.<domain>  -> VIP_INGRESS   (proves the *.apps wildcard)
#   <host>.<NODE_DOMAIN>          -> BMnn_IP, and the PTR back   (hosts with a static IP)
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
chk() { # chk <name> <expected ip, or empty to accept any>
  local got; got=$(q "$1")
  if [ -z "$got" ]; then echo "❗$1 -> no answer from $ns"; rc=1
  elif [ -z "$2" ]; then echo "✓ $1 -> $got"
  elif [ "$got" = "$2" ]; then echo "✓ $1 -> $got"
  else echo "❗$1 -> $got, want $2"; rc=1; fi
}

echo "DNS server $ns, cluster domain $d, node domain $nd"
chk "api.$d" "${VIP_API:-}"; chk "api-int.$d" "${VIP_API:-}"; chk "test.apps.$d" "${VIP_INGRESS:-}"
for id in $(host_ids); do
  h=$(hv "$id" HOSTNAME); ip=$(hv "$id" IP); fq="${h%%.*}.$nd"
  [[ "$h" == *.* ]] && fq="$h"
  chk "$fq" "$ip"
  [ -n "$ip" ] || continue
  r=$(q -x "$ip")
  if [ "$r" = "$fq." ]; then echo "✓ PTR $ip -> $r"; else echo "❗PTR $ip -> '${r}', want $fq."; rc=1; fi
done
exit "$rc"
