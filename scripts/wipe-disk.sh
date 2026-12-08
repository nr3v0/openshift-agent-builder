#!/usr/bin/env bash
#
# wipe-disk.sh <device path> [check|wipe|force]
#
# Clear a whole disk for reuse: signatures, then the first and last 32 MiB (MBR, primary and backup
# GPT). Runs ON THE NODE as root; `make storage-wipe` runs it with:
#   oc debug node/<node> -- chroot /host bash -c "$(cat scripts/wipe-disk.sh)" wipe-disk <path> <mode>
#
#   check   (default) show the disk - model, serial, size, what is on it - and change nothing
#   wipe    wipe it, unless something on it looks alive (see below)
#   force   wipe it even then
#
# Always refused: anything that is not a whole-disk block device, and a disk with a mounted
# filesystem or swap on it or on its partitions, in this mount namespace or the host's (so never
# the root disk).
# Refused unless "force": a disk the kernel is using right now (device-mapper, LVM, MD RAID or DRBD
# on top of it), and a disk that carries the signature of a storage system (LVM physical volume,
# Ceph BlueStore, MD RAID member, DRBD). Such a disk may be the leftover you want gone - or a disk
# another system still owns. The script cannot tell; you can, from the model and serial it prints.

set -o errexit -o nounset -o pipefail

p="${1:?usage: wipe-disk.sh <device path> [check|wipe|force]}"
mode="${2:-check}"
die() { echo "wipe-disk: $(hostname -s): $*" >&2; exit 1; }
case "$mode" in check|wipe|force) ;; *) die "mode must be check, wipe or force, not $mode" ;; esac

[ -e "$p" ] || die "$p does not exist"
d=$(readlink -f -- "$p")
[ -b "$d" ] || die "$p -> $d is not a block device"
[ "$(lsblk -dno TYPE "$d")" = disk ] || die "$d is not a whole disk"

echo "wipe-disk: $(hostname -s): $p -> $d  $(lsblk -dno SIZE,MODEL,SERIAL "$d" | xargs)"
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS "$d" | sed 's/^/    /'

if lsblk -nro MOUNTPOINTS "$d" | grep -q .; then
  die "$d (or a partition on it) is mounted or in use as swap - refusing"
fi
# the same question asked of the host's own mount table: this may run in a container's namespace
for mm in $(lsblk -nro MAJ:MIN "$d"); do
  if awk -v m="$mm" '$3 == m { f = 1 } END { exit !f }' /proc/1/mountinfo 2>/dev/null; then
    die "$d (or a partition on it) is mounted on the host - refusing"
  fi
done

alive=""
holders=$(lsblk -nro NAME,TYPE "$d" | awk '$2 != "disk" && $2 != "part" { printf "%s(%s) ", $1, $2 }')
[ -z "$holders" ] || alive="in use by the kernel: $holders"
sigs=$(lsblk -nro FSTYPE "$d" | grep -E '^(LVM2_member|ceph_bluestore|linux_raid_member|drbd)$' | sort -u | xargs || true)
[ -z "$sigs" ] || alive="${alive:+$alive; }carries: $sigs"

if [ "$mode" = check ]; then
  if [ -n "$alive" ]; then echo "wipe-disk: ⚠ $d is $alive (needs FORCE=yes)"; else echo "wipe-disk: $d can be wiped"; fi
  exit 0
fi
if [ -n "$alive" ] && [ "$mode" != force ]; then
  die "$d is $alive - refusing. If this is a leftover and the disk is the one you mean, re-run with FORCE=yes"
fi

sectors=$(blockdev --getsz "$d")
(( sectors > 131072 )) || die "$d is too small ($sectors sectors)"

echo "wipe-disk: wiping $d ($((sectors / 2048)) MiB)"
for part in $(lsblk -lnpo NAME "$d" | tail -n +2 | tac); do wipefs -af "$part" >/dev/null; done
wipefs -af "$d"
dd if=/dev/zero of="$d" bs=1M count=32 oflag=direct conv=fsync status=none
dd if=/dev/zero of="$d" bs=512 seek=$((sectors - 65536)) count=65536 oflag=direct conv=fsync status=none
blockdev --rereadpt "$d" 2>/dev/null || true
udevadm settle 2>/dev/null || true
lsblk -o NAME,SIZE,TYPE,FSTYPE "$d"
echo "wipe-disk: signatures left: $(wipefs -n "$d" | tail -n +2 | wc -l)"
