#!/usr/bin/env bash
#
# wipe-disk.sh <device path> - clear a whole disk for reuse: signatures, then the first and last
# 32 MiB (MBR, primary and backup GPT). Runs ON THE NODE as root; `make storage-wipe` runs it with:
#   oc debug node/<node> -- chroot /host bash -c "$(cat scripts/wipe-disk.sh)" wipe-disk <path>
#
# Refuses anything that is not a whole-disk block device, and any disk with a mounted filesystem
# or swap on it or on its children (so never the root disk).

set -o errexit -o nounset -o pipefail

p="${1:?usage: wipe-disk.sh <device path>}"
die() { echo "wipe-disk: $(hostname -s): $*" >&2; exit 1; }

[ -e "$p" ] || die "$p does not exist"
d=$(readlink -f -- "$p")
[ -b "$d" ] || die "$p -> $d is not a block device"
[ "$(lsblk -dno TYPE "$d")" = disk ] || die "$d is not a whole disk"
if lsblk -nro MOUNTPOINTS "$d" | grep -q .; then
  die "$d (or a partition on it) is mounted or in use as swap - refusing"
fi

sectors=$(blockdev --getsz "$d")
(( sectors > 131072 )) || die "$d is too small ($sectors sectors)"

echo "wipe-disk: $(hostname -s): $p -> $d ($((sectors / 2048)) MiB)"
for part in $(lsblk -lnpo NAME "$d" | tail -n +2 | tac); do wipefs -af "$part" >/dev/null; done
wipefs -af "$d"
dd if=/dev/zero of="$d" bs=1M count=32 oflag=direct conv=fsync status=none
dd if=/dev/zero of="$d" bs=512 seek=$((sectors - 65536)) count=65536 oflag=direct conv=fsync status=none
blockdev --rereadpt "$d" 2>/dev/null || true
udevadm settle 2>/dev/null || true
lsblk -o NAME,SIZE,TYPE,FSTYPE "$d"
echo "wipe-disk: signatures left: $(wipefs -n "$d" | tail -n +2 | wc -l)"
