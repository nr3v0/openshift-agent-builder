#!/usr/bin/env bash
#
# wipe-root.sh <BMnn|hostname|all>
#
# Clear the install disk of a node that is about to be reinstalled, then power it off through its
# BMC. With the boot loader and the partition tables gone the firmware finds nothing to boot on
# that disk and falls through to the next boot device, so a node with the agent ISO attached as
# virtual media starts the installer by itself instead of booting the old system again.
#
# On the node (as core, with sudo): the disk named by BMnn_ROOT_SERIAL / _WWN / _DEVICE loses its
# partition-table signatures and its first and last 32 MiB (MBR, both GPT copies, the start of the
# EFI system partition). The old system keeps running from memory until the power-off and cannot
# boot again; that is the point. Nothing else on the node is touched (data disks: make storage-wipe).
#
# Refuses a node whose root disk hint matches no disk, or more than one.

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
usage="usage: wipe-root.sh <BMnn|hostname|all>"
if [ "${1:?$usage}" = all ]; then ids=$(host_ids); else ids=$(resolve_host "$1"); fi

remote=$(cat <<'REMOTE'
set -o nounset
s="$1"; w="$2"; d="${3#/dev/}"
# -P prints NAME="x" SERIAL="y" WWN="z": split on the quotes, so an empty value cannot shift the columns
hit=$(lsblk -dn -e 7,11 -P -o NAME,SERIAL,WWN | awk -F'"' -v s="$s" -v w="$w" -v d="$d" '(s != "" && $4 == s) || (w != "" && $6 == w) || (s == "" && w == "" && $2 == d) {print $2}')
[ "$(echo -n "$hit" | grep -c .)" = 1 ] || { echo "the root disk hint matches $(echo -n "$hit" | grep -c .) disks, not one"; exit 1; }
dev=/dev/$hit; mib=$(( $(sudo blockdev --getsize64 "$dev") / 1048576 ))
echo "wiping $dev ($(lsblk -dn -o SIZE,MODEL,SERIAL "$dev" | tr -s ' '))"
sudo wipefs -af "$dev" >/dev/null 2>&1
sudo dd if=/dev/zero of="$dev" bs=1M count=32 oflag=direct status=none &&
  sudo dd if=/dev/zero of="$dev" bs=1M count=32 seek=$((mib - 32)) oflag=direct status=none &&
  echo "wiped"
REMOTE
)

rc=0
for id in $ids; do
  h=$(host_short "$id"); a=$(host_addr "$id")
  out=$(node_ssh "$a" "bash -s -- '$(hv "$id" ROOT_SERIAL)' '$(hv "$id" ROOT_WWN)' '$(hv "$id" ROOT_DEVICE)'" <<< "$remote" 2>&1)
  if [ "$(echo "$out" | tail -1)" != wiped ]; then echo "❗$h: not wiped: $(echo "$out" | tail -2 | tr '\n' ' ')"; rc=1; continue; fi
  echo "✓ $h: $(echo "$out" | head -1)"
  if [ -n "$(hv "$id" BMC_ADDRESS)" ]; then "$here/redfish.sh" "$id" off || rc=1
  else echo "▶ $h has no BMC in the env file: power it off by hand"; fi
done
exit "$rc"
