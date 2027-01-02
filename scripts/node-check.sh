#!/usr/bin/env bash
#
# node-check.sh
#
# Compare every node as it really is with the env file, before an install wipes it:
#
#   NICs       BMnn_NIC_1/2 exist under that name, carry BMnn_MAC_1/2 and have link. A NIC that
#              moved to another USB or PCI port keeps its MAC and changes its name: reported with
#              the name to put in the env file.
#   root disk  BMnn_ROOT_SERIAL / _WWN / _DEVICE matches exactly one disk.
#   LLDP       the switch and port each NIC reports. When NICs of several hosts report the same
#              port there is another switch in between that forwards LLDP, and whatever that
#              switch does (jumbo frames, VLANs) cannot be seen from here: run make mtu-check.
#
# Works on installed nodes and on the agent or discovery live ISO (anything that takes ssh as core).
# Read-only.

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

# One line per fact, so the answer stays small: nic <name> <permanent mac> <carrier> <speed>,
# lldp <nic> <system>|<port>, disk|<name>|<serial>|<wwn>|<size model>
remote=$(cat <<'REMOTE'
for d in /sys/class/net/*/device; do
  s=${d%/device}; n=${s##*/}; [ -e "$s/wireless" ] && continue
  m=$(sudo ethtool -P "$n" 2>/dev/null | awk '{print $3}'); m=${m:-$(cat "$s/address")}
  echo "nic $n $m $(cat "$s/carrier" 2>/dev/null || echo 0) $(cat "$s/speed" 2>/dev/null || echo -)"
  l=$(nmcli -t -f all device lldp list ifname "$n" 2>/dev/null | awk -F: '/SYSTEM-NAME/{s=$2} /\.PORT-ID:/{p=$2} END{if (s != "" || p != "") print s "|" p}')
  echo "lldp $n ${l:--}"
done
lsblk -dn -e 7,11 -P -o NAME,SERIAL,WWN,SIZE,MODEL | awk -F'"' '{ print "disk|" $2 "|" $4 "|" $6 "|" $8 " " $10 }'
REMOTE
)

rc=0; seen=""
for id in $(host_ids); do
  h=$(host_short "$id"); a=$(host_addr "$id")
  out=$(node_ssh "$a" "$remote" 2>/dev/null) || { echo "❗$h: cannot ssh to $a"; rc=1; continue; }
  for k in 1 2; do
    nic=$(hv "$id" "NIC_$k"); mac=$(hv "$id" "MAC_$k"); mac=${mac,,}
    [ -n "$nic" ] || [ -n "$mac" ] || continue
    read -r _ rn rm rc_ rs <<< "$(echo "$out" | awk -v n="$nic" '$1 == "nic" && $2 == n')"
    if [ -z "${rn:-}" ]; then
      other=$(echo "$out" | awk -v m="$mac" '$1 == "nic" && tolower($3) == m {print $2}')
      if [ -n "$mac" ] && [ -n "$other" ]; then echo "❗$h: ${id}_NIC_$k=$nic does not exist; the NIC with MAC $mac is $other (set ${id}_NIC_$k=$other)"
      else echo "❗$h: ${id}_NIC_$k=${nic:-unset} does not exist${mac:+, and no NIC has MAC $mac} (has: $(echo "$out" | awk '$1 == "nic" {printf "%s ", $2}'))"; fi
      rc=1; continue
    fi
    if [ -n "$mac" ] && [ "${rm,,}" != "$mac" ]; then echo "❗$h: $nic has MAC ${rm,,}, ${id}_MAC_$k is $mac"; rc=1; continue; fi
    if [ "$rc_" != 1 ]; then echo "❗$h: $nic ($rm) has no link"; rc=1; continue; fi
    sw=$(echo "$out" | awk -v n="$nic" '$1 == "lldp" && $2 == n {print $3}')
    echo "✓ $h: NIC_$k $nic ${rm,,} link ${rs} Mb/s, switch port ${sw:--}"
    [ -z "$sw" ] || [ "$sw" = - ] || seen="$seen$sw"$'\n'
  done
  s=$(hv "$id" ROOT_SERIAL); w=$(hv "$id" ROOT_WWN); d=$(hv "$id" ROOT_DEVICE); d=${d#/dev/}
  hit=$(echo "$out" | awk -F'|' -v s="$s" -v w="$w" -v d="$d" '$1 == "disk" && ((s != "" && $3 == s) || (w != "" && $4 == w) || (s == "" && w == "" && $2 == d))')
  case "$(echo -n "$hit" | grep -c .)" in
    1) echo "✓ $h: root disk $(echo "$hit" | awk -F'|' '{print "/dev/" $2 " serial " $3 " wwn " $4 " " $5}' | tr -s ' ')" ;;
    0) echo "❗$h: no disk matches the root disk hint (serial '${s}' wwn '${w}' device '${d}'); has:$(echo "$out" | awk -F'|' '$1 == "disk" {printf " %s(%s)", $2, $3}')"; rc=1 ;;
    *) echo "❗$h: more than one disk matches the root disk hint"; rc=1 ;;
  esac
done
dup=$(echo -n "$seen" | sort | uniq -c | awk '$1 > 1 {printf "%s (%d NICs) ", $2, $1}')
if [ -n "$dup" ]; then
  echo "⚠ the same switch port is reported by several NICs: $dup"
  echo "  another switch sits between the nodes and that port. Its settings (jumbo frames, VLANs) are not visible here: make mtu-check"
fi
exit "$rc"
