#!/usr/bin/env bash
#
# render-agent-config.sh <output file>
#
# agent-config.yaml = templates/agent-config.yaml.tpl (header) + one host fragment per BMnn block
# (render-hosts.sh --layout). Lists and optional keys are then set with yq, because envsubst can
# neither loop nor omit a key:
#   NTP_SERVERS              space-separated -> additionalNTPSources (omitted when empty)
#   NAMESERVERS              space-separated -> dns-resolver.config.server of every static host
#   BMnn_NAMESERVERS         the same for one host (nodes in different networks, each with its own resolver)
#   SEARCH_DOMAINS           space-separated -> dns-resolver.config.search (omitted when empty)
#   MINIMAL_ISO              true|false      -> minimalISO (omitted when empty)
#   BOOT_ARTIFACTS_BASE_URL  -> bootArtifactsBaseURL (PXE only, omitted when empty)
#   NIC_TSO_SG_OFF           space-separated interface names -> ethtool TSO and scatter-gather off
#                            on those ethernet interfaces of every host (omitted when empty)
#   NIC_UNUSED / BMnn_NIC_UNUSED   space-separated interface names -> a profile with no addressing
#                            and MTU MACHINE_MTU, so NetworkManager does not auto-configure them

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
TEMPLATE_DIR="${TEMPLATE_DIR:-$here/../templates}"
out="${1:?usage: render-agent-config.sh <output file>}"

umask 077
{ "$here/render.sh" "$TEMPLATE_DIR/agent-config.yaml.tpl"; "$here/render-hosts.sh" --layout; } > "$out"

export NTP_SERVERS="${NTP_SERVERS:-}" NAMESERVERS="${NAMESERVERS:-}" SEARCH_DOMAINS="${SEARCH_DOMAINS:-}"
list="$YQ_LIST"

if [ -n "$NTP_SERVERS" ]; then yq -i ".additionalNTPSources = (strenv(NTP_SERVERS) | $list)" "$out"; fi

for id in $(host_ids); do
  h=$(hv "$id" HOSTNAME)
  [ "$(H="$h" yq '[.hosts[] | select(.hostname == strenv(H)) | .networkConfig | select(has("dns-resolver"))] | length' "$out")" -gt 0 ] || continue
  ns=$(host_nameservers "$id")
  [ -n "$ns" ] || die "render-agent-config: NAMESERVERS (or ${id}_NAMESERVERS) is not set (needed by every static network layout)"
  H="$h" NS="$ns" yq -i "(.hosts[] | select(.hostname == strenv(H)) | .networkConfig.[\"dns-resolver\"].config.server) = (strenv(NS) | $list)" "$out"
  if [ -n "$SEARCH_DOMAINS" ]; then
    H="$h" yq -i "(.hosts[] | select(.hostname == strenv(H)) | .networkConfig.[\"dns-resolver\"].config.search) = (strenv(SEARCH_DOMAINS) | $list)" "$out"
  fi
done

# NICs whose segmentation offload hangs the transmitter (Realtek RTL8168h on r8169; docs/NETWORK-LAYOUTS.md).
# nmstate writes this into the NetworkManager profile, so it holds on the ISO and on the installed node.
if [ -n "${NIC_TSO_SG_OFF:-}" ]; then tso_sg_off "$out" '.hosts[].networkConfig.interfaces'; fi

# NICs that are present (or may be plugged in later) and must stay unconfigured. Without a profile
# NetworkManager auto-activates "Wired connection N" on such a NIC: a DHCP lease and a second default
# route, and replies leave by the wrong interface. A profile with addressing disabled prevents that.
# NIC_UNUSED applies to every host; BMnn_NIC_UNUSED replaces it for one host.
# The profile also carries MACHINE_MTU: a port that is cabled but left at 1500 on a jumbo-frame
# network counts every jumbo frame it receives as an error (NodeNetworkReceiveErrs), and ODF alerts
# on any interface under 9000 (ODFNodeMTULessThan9000).
for id in $(host_ids); do
  unused=$(hv "$id" NIC_UNUSED); unused=${unused:-${NIC_UNUSED:-}}
  [ -n "$unused" ] || continue
  h=$(hv "$id" HOSTNAME)
  for n in $unused; do
    if [ "$(H="$h" N="$n" yq '[.hosts[] | select(.hostname == strenv(H)) | .networkConfig.interfaces[] | select(.name == strenv(N))] | length' "$out")" != 0 ]; then
      die "render-agent-config: $h: $n is in NIC_UNUSED and is also used by the network layout"
    fi
    H="$h" N="$n" MTU="${MACHINE_MTU:?render-agent-config: MACHINE_MTU is not set}" yq -i '(.hosts[] | select(.hostname == strenv(H)) | .networkConfig.interfaces) += [{"name": strenv(N), "type": "ethernet", "state": "up", "mtu": (strenv(MTU) | tonumber), "ipv4": {"enabled": false}, "ipv6": {"enabled": false}}]' "$out"
  done
done

case "${MINIMAL_ISO:-}" in
  '') ;;
  true|false) yq -i ".minimalISO = ${MINIMAL_ISO}" "$out" ;;
  *) die "render-agent-config: MINIMAL_ISO must be true or false" ;;
esac

if [ -n "${BOOT_ARTIFACTS_BASE_URL:-}" ]; then
  yq -i '.bootArtifactsBaseURL = strenv(BOOT_ARTIFACTS_BASE_URL)' "$out"
fi
