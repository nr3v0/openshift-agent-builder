#!/usr/bin/env bash
# discover-common.sh - the part of hardware discovery that is the same whether the facts came from
# a BMC (discover.sh) or from the booted machine (discover-live.sh): show the tables, ask which
# ports and disks to use, print the three output formats. Source it; do not run it.
#
# The caller provides:
#   $work/nics.tsv    id  mac  link  speed  description
#   $work/disks.tsv   kind  id  model  serial  wwn  size_gb  media  bus  note  [by-id path]
#   source_desc model serial power vmedia bmc_address bmc_hostname   what was asked, and what it said
#   id hostname role nic1 nic2 disk data list                         answers already given, or ""
#   live=yes          the ids in nics.tsv are kernel interface names; by-id paths were observed
#   def_nic1 def_nic2 optional default rows for the NIC questions
#   extra             optional second header line (BIOS, health, CPU, memory)
# shellcheck shell=bash disable=SC2154

#---- show ----------------------------------------------------------------------------------------
say ""
say "== $source_desc: $model  serial=$serial  power=$power"
[ -z "${extra:-}" ] || say "   $extra"
[ -z "$vmedia" ] || say "   virtual CD: $vmedia"
say ""
say "Network ports"
if [ -s "$work/nics.tsv" ]; then
  awk -F'\t' '{ printf "  %2d) %-22s %-18s link=%-10s %6s Mb/s  %s\n", NR, $1, $2, $3, $4, $5 }' "$work/nics.tsv" >&2
else say "  (none reported)"; fi
say ""
say "Disks"
if [ -s "$work/disks.tsv" ]; then
  awk -F'\t' '{ printf "  %2d) %-6s %-22s %-24s serial=%-22s wwn=%-36s %6s GB %-4s %-6s %s\n", NR, $1, $2, $3, $4, $5, $6, $7, $8, $9; if ($10 != "" && $10 != "-") printf "      %s\n", $10 }' "$work/disks.tsv" >&2
else say "  (none reported)"; fi
if grep -q '^volume' "$work/disks.tsv"; then
  say ""
  say "ℹ A RAID controller presents volumes. The operating system sees a volume, not the drives in"
  say "  it: pick the volume, and identify it by WWN. Drives in HBA / pass-through (non-RAID) mode are"
  say "  seen as themselves: pick the drive, and identify it by serial."
fi
[ -z "$list" ] || return 0

#---- choose --------------------------------------------------------------------------------------
n_nics=$(wc -l < "$work/nics.tsv"); n_disks=$(wc -l < "$work/disks.tsv")
valid() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le "$2" ]; }
choose() { # choose <prompt> <default> <max> <given> [optional] - a row number, or "" for none
  local a="$4" tries=0
  while :; do
    [ -n "$a" ] || a=$(ask "$1" "$2")
    case "$a" in none|"") if [ -n "${5:-}" ]; then echo ""; return 0; fi ;; esac
    if valid "$a" "$3"; then echo "$a"; return 0; fi
    tries=$((tries + 1)); [ "$tries" -lt 3 ] || die "discover: no valid choice for: $1"
    say "  enter a number from 1 to $3${5:+, or none}"; a=""
  done
}
field() { sed -n "${2}p" "$1" | cut -f"$3"; }

say ""
if [ -z "$id" ]; then
  next=$(free_host_id)
  id=$(ask "Host block" "${next:-BM01}")
fi
valid_host_id "$id" || die "discover: host block must be BM01..BM$MAX_HOSTS, not $id"
if [ -z "$hostname" ]; then
  d="${bmc_hostname%%.*}"; d="${d,,}"
  hostname=$(ask "Hostname (short)" "$d")
fi
[[ "$hostname" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "discover: '$hostname' is not a valid short hostname"
[ -n "$role" ] || role=$(ask "Role (master, arbiter, worker)" master)
case "$role" in master|arbiter|worker) ;; *) die "discover: role must be master, arbiter or worker" ;; esac

mac1="" mac2="" nicid1="" nicid2=""
if [ "$n_nics" -gt 0 ]; then
  up=$(awk -F'\t' 'tolower($3) ~ /up/ { print NR }' "$work/nics.tsv" | xargs)
  read -r d1 d2 _ <<<"$up" || true
  if [ -n "${def_nic1:-}" ]; then d1="$def_nic1"; d2="${def_nic2:-}"; fi
  nic1=$(choose "First install NIC (MAC_1)" "${d1:-1}" "$n_nics" "$nic1")
  [ "${d2:-}" != "$nic1" ] || d2=""
  nic2=$(choose "Second NIC for a bond (MAC_2), or none" "${d2:-none}" "$n_nics" "$nic2" optional)
  [ "$nic2" != "$nic1" ] || die "discover: the second NIC must differ from the first"
  mac1=$(field "$work/nics.tsv" "$nic1" 2); nicid1=$(field "$work/nics.tsv" "$nic1" 1)
  if [ -n "$nic2" ]; then mac2=$(field "$work/nics.tsv" "$nic2" 2); nicid2=$(field "$work/nics.tsv" "$nic2" 1); fi
  for n in $nic1 $nic2; do
    case "$(field "$work/nics.tsv" "$n" 3 | tr '[:upper:]' '[:lower:]')" in *up*|-) ;; *) say "⚠ port $(field "$work/nics.tsv" "$n" 1) reports link $(field "$work/nics.tsv" "$n" 3) - is it cabled?" ;; esac
  done
fi

root_serial="" root_wwn="" data_paths=""
byid() { # byid <row> - the /dev/disk/by-id path the row will have on the node, if it can be told
  local w p; p=$(field "$work/disks.tsv" "$1" 10)
  if [ -n "$p" ] && [ "$p" != - ]; then echo "$p"; return 0; fi   # observed on the node
  w=$(field "$work/disks.tsv" "$1" 5)
  case "$w" in 0x*) echo "/dev/disk/by-id/wwn-$w" ;; eui.*) echo "/dev/disk/by-id/nvme-$w" ;; esac
}
if [ "$n_disks" -gt 0 ]; then
  d=""; [ "$n_disks" -ne 1 ] || d=1
  disk=$(choose "Install disk" "$d" "$n_disks" "$disk")
  s=$(field "$work/disks.tsv" "$disk" 4); w=$(field "$work/disks.tsv" "$disk" 5)
  # serial first: it identifies SATA, SAS and NVMe alike. A RAID volume has none, so its WWN.
  if [ "$s" != - ]; then root_serial="$s"; elif [[ "$w" == 0x* || "$w" == eui.* ]]; then root_wwn="$w"
  else say "⚠ the BMC reports neither a serial nor a WWN for that disk: set ${id}_ROOT_SERIAL by hand (lsblk -dno NAME,SERIAL,WWN on a live system)"; fi
  if [ "$data" != none ] && [ "$n_disks" -gt 1 ]; then
    [ -n "$data" ] || data=$(ask "Data disks for storage (numbers separated by spaces), or none" none)
    if [ "$data" != none ]; then
      for n in $data; do
        valid "$n" "$n_disks" || die "discover: data disk '$n' is not a number from 1 to $n_disks"
        [ "$n" != "$disk" ] || die "discover: disk $n is the install disk"
        p=$(byid "$n")
        if [ -n "$p" ]; then data_paths="${data_paths:+$data_paths }$p"
        else say "⚠ disk $n has no WWN at the BMC: its /dev/disk/by-id name cannot be derived. Look it up on the node (serial $(field "$work/disks.tsv" "$n" 4))"; fi
      done
    fi
  fi
fi

#---- print ---------------------------------------------------------------------------------------
verify=$(bmc_verify) || exit 1    # true|false, default from defaults.mk
insecure=true; [ "$verify" != true ] || insecure=false
fencing_verify=Disabled; [ "$verify" != true ] || fencing_verify=Enabled
out="${TMP_DIR:-$ROOT/tmp}/discover"; mkdir -p "$out"
# What a BMC or a disk reports ends up in a file that Make includes. Keep only the characters such
# values legitimately have, so nothing in them can be read as Make syntax.
safe() { printf '%s' "$1" | tr -cd 'A-Za-z0-9._:/+@=,-'; }
safe_text() { printf '%s' "$1" | tr -d '$\\`' ; }
root_serial=$(safe "$root_serial"); root_wwn=$(safe "$root_wwn"); bmc_address=$(safe "$bmc_address"); vmedia=$(safe "$vmedia")
mac1=$(safe "$mac1"); mac2=$(safe "$mac2"); nicid1=$(safe "$nicid1"); nicid2=$(safe "$nicid2")
data_paths=$(for p in $data_paths; do safe "$p"; echo; done | xargs)

{
  echo "# $id $hostname - $(safe_text "$model, serial $serial (from $source_desc)")"
  echo "${id}_HOSTNAME=$hostname"
  [ "$role" = master ] || echo "${id}_ROLE=$role"
  if [ -n "${live:-}" ]; then
    # the port ids ARE the kernel's interface names
    [ -z "$mac1" ] || { echo "${id}_NIC_1=$nicid1"; echo "${id}_MAC_1=$mac1"; }
    [ -z "$mac2" ] || { echo "${id}_NIC_2=$nicid2"; echo "${id}_MAC_2=$mac2"; }
  else
    echo "# ${id}_IP=   the BMC does not know the node's address"
    [ -z "$mac1" ] || { echo "# $nicid1"; echo "${id}_MAC_1=$mac1"; }
    [ -z "$mac2" ] || { echo "# $nicid2"; echo "${id}_MAC_2=$mac2"; }
    [ -z "$mac1" ] || echo "# ${id}_NIC_1 / ${id}_NIC_2: kernel interface names, needed for NET_LAYOUT=slb-vlan only. The BMC does not know them (make discover-live does)."
  fi
  [ -z "$root_serial" ] || echo "${id}_ROOT_SERIAL=$root_serial"
  [ -z "$root_wwn" ] || echo "${id}_ROOT_WWN=$root_wwn"
  [ -z "$bmc_address" ] || echo "${id}_BMC_ADDRESS=$bmc_address"
  [ -z "$vmedia" ] || echo "${id}_VMEDIA=$vmedia"
  if [ -n "$data_paths" ]; then
    [ -n "${live:-}" ] || echo "# derived from the WWNs; confirm on the node with: ls -l /dev/disk/by-id (or make discover-live)"
    echo "${id}_DATA_DEVICES=$data_paths"
  fi
} > "$out/$hostname.env"

hints() { # hints <indent>
  if [ -n "$root_serial" ]; then printf '%srootDeviceHints:\n%s  serialNumber: "%s"\n' "$1" "$1" "$root_serial"
  elif [ -n "$root_wwn" ]; then printf '%srootDeviceHints:\n%s  wwn: "%s"\n' "$1" "$1" "$root_wwn"; fi
}
{
  echo "# agent-config.yaml - an entry for hosts:. This builder generates it from the env block and"
  echo "# adds networkConfig from the NET_LAYOUT template; \"name\" is a label matched by MAC, not the"
  echo "# kernel's interface name."
  echo "- hostname: $hostname"
  echo "  role: $role"
  hints "  "
  if [ -n "$mac1" ]; then
    echo "  interfaces:"
    n1=eno1; n2=eno2; if [ -n "${live:-}" ]; then n1="$nicid1"; n2="$nicid2"; fi
    printf '    - name: %s\n      macAddress: %s\n' "$n1" "$mac1"
    [ -z "$mac2" ] || printf '    - name: %s\n      macAddress: %s\n' "$n2" "$mac2"
  fi
} > "$out/$hostname.agent-config.yaml"

{
  echo "# install-config.yaml - an entry for platform.baremetal.hosts:"
  echo "- name: $hostname"
  echo "  role: $role"
  [ -z "$mac1" ] || echo "  bootMACAddress: $mac1"
  if [ -n "$bmc_address" ]; then
    echo "  bmc:"
    echo "    address: $bmc_address"
    echo "    username: <BMC_USER>"
    echo "    password: <BMC_PASS>"
    echo "    disableCertificateVerification: $insecure"
  fi
  hints "  "
  if [[ "$bmc_address" == redfish* ]]; then
    echo
    echo "# install-config.yaml - an entry for controlPlane.fencing.credentials: (two-node with fencing;"
    echo "# this builder writes it from ${id}_BMC_ADDRESS and secrets.env)"
    echo "- hostName: $hostname"
    echo "  address: $bmc_address"
    echo "  username: <BMC_USER>"
    echo "  password: <BMC_PASS>"
    echo "  certificateVerification: $fencing_verify"
  fi
} > "$out/$hostname.install-config.yaml"

say ""
echo "#==== cluster.env ($out/$hostname.env) ===="
cat "$out/$hostname.env"
echo
echo "#==== agent-config.yaml ($out/$hostname.agent-config.yaml) ===="
cat "$out/$hostname.agent-config.yaml"
echo
echo "#==== install-config.yaml ($out/$hostname.install-config.yaml) ===="
cat "$out/$hostname.install-config.yaml"
say ""
if [ -n "${live:-}" ]; then say "▶ update the ${id}_ lines in ${ENVFILE:-cluster.env} with the block above, then: make configs"
else say "▶ paste the cluster.env block into ${ENVFILE:-cluster.env}, add ${id}_IP, then: make configs"; fi
