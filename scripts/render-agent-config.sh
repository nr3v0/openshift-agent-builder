#!/usr/bin/env bash
#
# render-agent-config.sh <output file>
#
# agent-config.yaml = templates/agent-config.yaml.tpl (header) + one host fragment per BMnn block
# (render-hosts.sh --layout). Lists and optional keys are then set with yq, because envsubst can
# neither loop nor omit a key:
#   NTP_SERVERS              space-separated -> additionalNTPSources (omitted when empty)
#   NAMESERVERS              space-separated -> dns-resolver.config.server of every static host
#   SEARCH_DOMAINS           space-separated -> dns-resolver.config.search (omitted when empty)
#   MINIMAL_ISO              true|false      -> minimalISO (omitted when empty)
#   BOOT_ARTIFACTS_BASE_URL  -> bootArtifactsBaseURL (PXE only, omitted when empty)
#   NIC_TSO_SG_OFF           space-separated interface names -> ethtool TSO and scatter-gather off
#                            on those ethernet interfaces of every host (omitted when empty)
#   NIC_UNUSED / BMnn_NIC_UNUSED   space-separated interface names -> a profile with no addressing,
#                            so NetworkManager does not auto-configure them

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
TEMPLATE_DIR="${TEMPLATE_DIR:-$here/../templates}"
out="${1:?usage: render-agent-config.sh <output file>}"

umask 077
{ "$here/render.sh" "$TEMPLATE_DIR/agent-config.yaml.tpl"; "$here/render-hosts.sh" --layout; } > "$out"

export NTP_SERVERS="${NTP_SERVERS:-}" NAMESERVERS="${NAMESERVERS:-}" SEARCH_DOMAINS="${SEARCH_DOMAINS:-}"
list='split(" ") | map(select(. != ""))'

if [ -n "$NTP_SERVERS" ]; then yq -i ".additionalNTPSources = (strenv(NTP_SERVERS) | $list)" "$out"; fi

if [ "$(yq '[.hosts[] | select(.networkConfig | has("dns-resolver"))] | length' "$out")" -gt 0 ]; then
  [ -n "$NAMESERVERS" ] || die "render-agent-config: NAMESERVERS is not set (needed by every static network layout)"
  yq -i "(.hosts[].networkConfig | select(has(\"dns-resolver\")) | .[\"dns-resolver\"].config.server) = (strenv(NAMESERVERS) | $list)" "$out"
  if [ -n "$SEARCH_DOMAINS" ]; then
    yq -i "(.hosts[].networkConfig | select(has(\"dns-resolver\")) | .[\"dns-resolver\"].config.search) = (strenv(SEARCH_DOMAINS) | $list)" "$out"
  fi
fi

# NICs whose segmentation offload hangs the transmitter (Realtek RTL8168h on r8169; docs/NETWORK-LAYOUTS.md).
# nmstate writes this into the NetworkManager profile, so it holds on the ISO and on the installed node.
export NIC_TSO_SG_OFF="${NIC_TSO_SG_OFF:-}"
if [ -n "$NIC_TSO_SG_OFF" ]; then
  yq -i "(.hosts[].networkConfig.interfaces[] | select(.type == \"ethernet\" and ([.name] - (strenv(NIC_TSO_SG_OFF) | $list) | length == 0)) | .ethtool.feature) = {\"tx-tcp-segmentation\": false, \"tx-tcp6-segmentation\": false, \"tx-scatter-gather\": false}" "$out"
fi

# NICs that are present (or may be plugged in later) and must stay unconfigured. Without a profile
# NetworkManager auto-activates "Wired connection N" on such a NIC: a DHCP lease and a second default
# route, and replies leave by the wrong interface. A profile with addressing disabled prevents that.
# NIC_UNUSED applies to every host; BMnn_NIC_UNUSED replaces it for one host.
for id in $(host_ids); do
  unused=$(hv "$id" NIC_UNUSED); unused=${unused:-${NIC_UNUSED:-}}
  [ -n "$unused" ] || continue
  h=$(hv "$id" HOSTNAME)
  if [ "$(H="$h" yq '[.hosts[] | select(.hostname == strenv(H)) | select(has("networkConfig"))] | length' "$out")" = 0 ]; then
    say "ℹ $h: NIC_UNUSED ignored, the host has no static networkConfig"; continue
  fi
  for n in $unused; do
    if [ "$(H="$h" N="$n" yq '[.hosts[] | select(.hostname == strenv(H)) | .networkConfig.interfaces[] | select(.name == strenv(N))] | length' "$out")" != 0 ]; then
      die "render-agent-config: $h: $n is in NIC_UNUSED and is also used by the network layout"
    fi
    H="$h" N="$n" yq -i '(.hosts[] | select(.hostname == strenv(H)) | .networkConfig.interfaces) += [{"name": strenv(N), "type": "ethernet", "state": "up", "ipv4": {"enabled": false}, "ipv6": {"enabled": false}}]' "$out"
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
