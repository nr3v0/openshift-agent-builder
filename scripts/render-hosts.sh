#!/usr/bin/env bash
#
# render-hosts.sh <template | --layout> [role ...]
#
# Render one fragment per BMnn block in the environment, optionally only for the given roles.
# With --layout the template is templates/hosts/<layout>.yaml.tpl, where <layout> is the host's
# BMnn_NET_LAYOUT or the global NET_LAYOUT.
#
# For each host these are exported, then the template goes through render.sh (which fails on any
# variable the template references that is unset):
#   H_ID H_HOSTNAME H_ROLE                    always
#   H_IP H_MAC_1 H_MAC_2 H_BMC_ADDRESS        when BMnn_<same> is set
#   H_NIC_1 H_NIC_2                           BMnn_NIC_n, default eno1 / eno2
#   H_VLAN H_PREFIX H_GATEWAY                 BMnn_VLAN / _PREFIX / _GATEWAY, else the cluster-wide
#                                             MACHINE_VLAN / MACHINE_PREFIX / GATEWAY
#   H_ROOT_HINT                               a whole rootDeviceHints line, first match wins:
#       BMnn_ROOT_SERIAL -> serialNumber: "<serial>"
#       BMnn_ROOT_WWN    -> wwn: "<wwn>"
#       BMnn_ROOT_DEVICE -> deviceName: <path>   (/dev/... or /dev/disk/by-path/... only;
#                           openshift-install rejects /dev/disk/by-id under deviceName)
#
# So a template only demands what it uses: single-dhcp needs no IP, a bond needs MAC_2, and a
# missing value fails here by name instead of rendering `macAddress:` with nothing after it.
# Every H_ variable is cleared between hosts, so one host's value can never leak into the next.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
TEMPLATE_DIR="${TEMPLATE_DIR:-$here/../templates}"

tpl_arg="${1:?usage: render-hosts.sh <template | --layout> [role ...]}"; shift
roles=("$@")

n=0
for id in $(host_ids); do
  role=$(host_role "$id")
  case "$role" in master|arbiter|worker) ;; *) die "render-hosts: ${id}_ROLE=$role (want master, arbiter or worker)" ;; esac
  if [ "${#roles[@]}" -gt 0 ] && [[ ! " ${roles[*]} " == *" $role "* ]]; then continue; fi

  for v in $(compgen -v H_ || true); do unset "$v"; done
  export H_ID="$id" H_ROLE="$role"
  for f in HOSTNAME IP MAC_1 MAC_2 BMC_ADDRESS; do
    val=$(hv "$id" "$f")
    if [ -n "$val" ]; then export "H_${f}=${val}"; fi
  done
  for f in vlan prefix gateway; do
    val=$("host_$f" "$id")
    if [ -n "$val" ]; then export "H_${f^^}=${val}"; fi
  done
  n1=$(hv "$id" NIC_1); n2=$(hv "$id" NIC_2)
  export H_NIC_1="${n1:-eno1}" H_NIC_2="${n2:-eno2}"

  s=$(hv "$id" ROOT_SERIAL); w=$(hv "$id" ROOT_WWN); d=$(hv "$id" ROOT_DEVICE)
  if   [ -n "$s" ]; then export H_ROOT_HINT="serialNumber: \"$s\""
  elif [ -n "$w" ]; then export H_ROOT_HINT="wwn: \"$w\""
  elif [ -n "$d" ]; then
    case "$d" in
      /dev/disk/by-id/*) die "render-hosts: ${id}_ROOT_DEVICE=$d: by-id is not accepted as deviceName; use ${id}_ROOT_SERIAL or ${id}_ROOT_WWN" ;;
      *) export H_ROOT_HINT="deviceName: $d" ;;
    esac
  fi

  if [ "$tpl_arg" = --layout ]; then
    layout=$(host_layout "$id")
    [ -n "$layout" ] || die "render-hosts: set NET_LAYOUT (or ${id}_NET_LAYOUT)"
    tpl="$TEMPLATE_DIR/hosts/$layout.yaml.tpl"
    [ -r "$tpl" ] || die "render-hosts: no layout '$layout' (have: $(cd "$TEMPLATE_DIR/hosts" && ls | sed 's/\.yaml\.tpl$//' | xargs))"
  else
    tpl="$tpl_arg"
  fi

  "$here/render.sh" "$tpl" || die "render-hosts: $id ($(hv "$id" HOSTNAME)) is incomplete for $(basename "$tpl"): H_<NAME> comes from ${id}_<NAME> (H_VLAN, H_PREFIX, H_GATEWAY also from MACHINE_VLAN, MACHINE_PREFIX, GATEWAY); H_ROOT_HINT from ${id}_ROOT_SERIAL, _ROOT_WWN or _ROOT_DEVICE"
  n=$((n + 1))
done

[ "$n" -gt 0 ] || die "render-hosts: no matching BMnn_HOSTNAME in the environment"
