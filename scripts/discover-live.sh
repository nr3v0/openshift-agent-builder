#!/usr/bin/env bash
# shellcheck disable=SC2034  # many variables here are read by discover-common.sh, sourced in do_gather
#
# discover-live.sh <iso|boot|gather|finish> <BMnn|hostname> [--nic1 N --nic2 N|none --disk N --data "N N"|none --list]
#
# Second stage of hardware discovery: boot the machine from a plain RHCOS live ISO and ask the
# running kernel, which knows what no BMC does - the interface names, the real /dev/disk/by-id
# paths, what is on each disk, which switch port each NIC is cabled to - and, on the way, prove
# that the host's network layout works before an installation depends on it.
# The live system runs in RAM. Nothing is written to the machine's disks.
#
#   iso     build <cluster>-discover-<host>.<arch>.iso: the RHCOS live ISO of this release with
#           your SSH key (user core) and the host's network configuration, and publish it to
#           ISO_PUBLISH_DIR when that is set
#   boot    through the BMC: attach the published ISO, one-time CD boot, power on or restart
#   gather  wait for ssh, collect, show, ask which ports and disks to use, print the env block,
#           the agent-config entry and the install-config fragments (as `make discover` does)
#   finish  eject the virtual CD, power the machine off, remove the published ISO
#
# No DHCP is assumed. The ISO carries NetworkManager keyfiles for the host's NET_LAYOUT with its
# static address, matched to the NICs by MAC address, so it needs from the host block:
#   BMnn_MAC_1 (and _MAC_2 for bond layouts)   from `make discover`, the BIOS, or the switch
#   BMnn_IP                                     or LIVE_IP=<temporary address>
# and the cluster's MACHINE_PREFIX, GATEWAY, NAMESERVERS, MACHINE_VLAN, MACHINE_MTU, BOND_MODE as
# the layout requires. Because addresses are per host, so is the ISO.
#   LIVE_LAYOUT   use another layout for discovery only, e.g. single-static-vlan to come up on one
#                 port while the switch side of a bond is not ready
#   LIVE_SSH_HOST / LIVE_SSH_PORT   reach the node somewhere else than <ip>:22 (NAT, port forward)
#   LIVE_TIMEOUT  seconds to wait for ssh (default 900)     LLDP_WAIT  seconds to listen (default 35)
#   RHCOS_LIVE_ISO   path of an already downloaded live ISO (disconnected sites)
#   LIVE_PASSWORD=yes  prompt for a console password for user core, for when the node boots but
#                 cannot be reached over ssh (log in on the BMC console, check `ip -br addr`,
#                 `nmcli`). Only the hash goes into the ISO; anyone who has the ISO can read it.
#   PROBE_VLANS   VLAN ids to ask for, e.g. "200 300-310": those that stayed silent while listening
#   LACP_PROBE=no do not put idle ports in a temporary 802.3ad bond to ask the switch for LACP
# gather also reports, per port, whether the switch negotiates LACP and with which port-channel,
# and which VLANs it names (LLDP), sends (tagged frames seen) or answers on (PROBE_VLANS), and
# saves everything as <TMP_DIR>/discover/<hostname>.report.md.
# With NET_LAYOUT=single-dhcp the node's address is not known in advance: read it from the node's
# console after boot and pass LIVE_IP.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

usage="usage: discover-live.sh <iso|boot|gather|finish> <BMnn|hostname> [options]"
action="${1:?$usage}"; target="${2:?$usage}"; shift 2
nic1="" nic2="" disk="" data="" list=""
while [ $# -gt 0 ]; do
  case "$1" in
    --nic1) nic1="${2:?}"; shift 2 ;;
    --nic2) nic2="${2:?}"; shift 2 ;;
    --disk) disk="${2:?}"; shift 2 ;;
    --data) data="${2:?}"; shift 2 ;;
    --list) list=yes; shift ;;
    *) die "discover-live: unknown option $1" ;;
  esac
done

id=$(resolve_host "$target")
hostname=$(hv "$id" HOSTNAME); role=$(host_role "$id")
layout="${LIVE_LAYOUT:-$(host_layout "$id")}"
ip="${LIVE_IP:-$(hv "$id" IP)}"
mac_1=$(hv "$id" MAC_1); mac_2=$(hv "$id" MAC_2)
# this host's own network where it has one (BMnn_VLAN, _PREFIX, _GATEWAY, _NAMESERVERS)
MACHINE_VLAN=$(host_vlan "$id"); MACHINE_PREFIX=$(host_prefix "$id"); GATEWAY=$(host_gateway "$id"); NAMESERVERS=$(host_nameservers "$id")
arch="${ISO_ARCH:-x86_64}"
root="$ROOT"
out="${TMP_DIR:-$root/tmp}/discover"; mkdir -p "$out"
iso_name="${CLUSTER_NAME:-cluster}-discover-$hostname.$arch.iso"
iso="$out/$iso_name"
iso_url=""; [ -z "${ISO_URL:-}" ] || iso_url="${ISO_URL%/*}/$iso_name"
ssh_host="${LIVE_SSH_HOST:-$ip}"
ssh_opts=(-p "${LIVE_SSH_PORT:-22}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 -o BatchMode=yes)
[ -z "${SSH_PRIVATE_KEY_FILE:-}" ] || ssh_opts+=(-i "$SSH_PRIVATE_KEY_FILE")
rf() { "$here/redfish.sh" "$id" "$@"; }

#---- iso -----------------------------------------------------------------------------------------
base_iso() { # print the path of the RHCOS live ISO for this release, downloading it once
  if [ -n "${RHCOS_LIVE_ISO:-}" ]; then [ -r "$RHCOS_LIVE_ISO" ] || die "RHCOS_LIVE_ISO=$RHCOS_LIVE_ISO is not readable"; echo "$RHCOS_LIVE_ISO"; return; fi
  local meta url sum dir f
  command -v openshift-install >/dev/null || die "discover-live: openshift-install not found (make clients), or set RHCOS_LIVE_ISO"
  meta=$(openshift-install coreos print-stream-json | jq -c --arg a "$arch" '.architectures[$a].artifacts.metal.formats.iso.disk')
  url=$(jq -r '.location // ""' <<<"$meta"); sum=$(jq -r '.sha256 // ""' <<<"$meta")
  [ -n "$url" ] || die "discover-live: this openshift-install lists no live ISO for $arch"
  dir="$root/tmp/rhcos"; mkdir -p "$dir"; f="$dir/${url##*/}"
  if [ ! -f "$f.ok" ]; then
    say "downloading $url (about 800 MB, once)"
    local bar=-sS; [ ! -t 2 ] || bar='-#'   # a progress bar only when someone is watching
    curl -fL "$bar" --retry 3 -C - -o "$f.part" "$url" >&2
    echo "$sum  $f.part" | sha256sum -c --quiet - >&2 || die "discover-live: checksum mismatch for $f.part - delete it and retry"
    mv "$f.part" "$f"; : > "$f.ok"
  fi
  echo "$f"
}

keyfiles() { # write NetworkManager keyfiles for the layout into $1
  local d="$1" u_eth u_bond v4 mtu="" bondmode
  rm -rf "$d"; mkdir -p "$d"
  [ -n "$mac_1" ] || die "discover-live: ${id}_MAC_1 is not set (make discover NODE=$hostname reads it from the BMC)"
  [ -z "${MACHINE_MTU:-}" ] || mtu="mtu=$MACHINE_MTU"
  if [ "$layout" = single-dhcp ]; then
    v4=$'[ipv4]\nmethod=auto'
  else
    [ -n "$ip" ] || die "discover-live: ${id}_IP is not set; give a temporary address with LIVE_IP="
    : "${MACHINE_PREFIX:?MACHINE_PREFIX is not set}" "${GATEWAY:?GATEWAY is not set}"
    v4=$(printf '[ipv4]\nmethod=manual\naddress1=%s/%s,%s\ndns=%s;\n%s' "$ip" "$MACHINE_PREFIX" "$GATEWAY" \
      "$(tr -s ' ' ';' <<<"${NAMESERVERS:-}")" "${SEARCH_DOMAINS:+dns-search=$(tr -s ' ' ';' <<<"$SEARCH_DOMAINS");}")
  fi
  local none=$'[ipv4]\nmethod=disabled'
  u_eth=$(uuidgen); u_bond=$(uuidgen)
  eth() { # eth <file> <mac> <uuid> <ip section | "port">
    { printf '[connection]\nid=%s\nuuid=%s\ntype=ethernet\nautoconnect=true\nlldp=1\n' "$1" "$3"
      [ "$4" != port ] || printf 'master=%s\nslave-type=bond\n' "$u_bond"
      printf '\n[ethernet]\nmac-address=%s\n%s\n' "${2^^}" "$mtu"
      [ "$4" = port ] || printf '\n%s\n\n[ipv6]\nmethod=disabled\n' "$4"
    } > "$d/$1.nmconnection"
  }
  bond() { # bond <mode> <ip section>
    printf '[connection]\nid=bond0\nuuid=%s\ntype=bond\ninterface-name=bond0\nautoconnect=true\n\n[ethernet]\n%s\n\n[bond]\nmode=%s\nmiimon=100\n\n%s\n\n[ipv6]\nmethod=disabled\n' \
      "$u_bond" "$mtu" "$1" "$2" > "$d/bond0.nmconnection"
    [ -n "$mac_2" ] || die "discover-live: layout $layout needs ${id}_MAC_2 (or LIVE_LAYOUT=single-static / single-static-vlan to use one port)"
    eth port1 "$mac_1" "$(uuidgen)" port; eth port2 "$mac_2" "$(uuidgen)" port
  }
  vlan() { # vlan <parent uuid>
    : "${MACHINE_VLAN:?MACHINE_VLAN is not set}"
    printf '[connection]\nid=vlan%s\nuuid=%s\ntype=vlan\ninterface-name=vlan%s\nautoconnect=true\n\n[ethernet]\n%s\n\n[vlan]\nid=%s\nparent=%s\nflags=1\n\n%s\n\n[ipv6]\nmethod=disabled\n' \
      "$MACHINE_VLAN" "$(uuidgen)" "$MACHINE_VLAN" "$mtu" "$MACHINE_VLAN" "$1" "$v4" > "$d/vlan.nmconnection"
  }
  case "$layout" in
    single-static|single-dhcp) eth nic1 "$mac_1" "$u_eth" "$v4" ;;
    single-static-vlan) eth nic1 "$mac_1" "$u_eth" "$none"; vlan "$u_eth" ;;
    bond) bondmode="${BOND_MODE:?BOND_MODE is not set}"; bond "$bondmode" "$v4" ;;
    bond-lacp-vlan) bond 802.3ad "$none"; vlan "$u_bond" ;;
    slb-vlan) bond active-backup "$none"; vlan "$u_bond" ;;   # the layout's day-0 form
    *) die "discover-live: no live network recipe for layout '$layout' (set LIVE_LAYOUT)" ;;
  esac
  chmod 600 "$d"/*.nmconnection
}

do_iso() {
  local base w args=() f
  : "${SSH_PUB_KEY_FILE:?SSH_PUB_KEY_FILE is not set}"; [ -r "$SSH_PUB_KEY_FILE" ] || die "ssh public key unreadable: $SSH_PUB_KEY_FILE"
  w="$out/live-$hostname"; keyfiles "$w/net"
  jq -n --arg k "$(head -1 "$SSH_PUB_KEY_FILE")" --arg h "discover-$hostname" '{ignition: {version: "3.2.0"},
    passwd: {users: [{name: "core", sshAuthorizedKeys: [$k]}]},
    storage: {files: [
      {path: "/etc/hostname", mode: 420, overwrite: true, contents: {source: ("data:," + $h + "%0A")}},
      # no DHCP profile on the ports the layout does not use, and listen for LLDP on every profile
      {path: "/etc/NetworkManager/conf.d/90-discover.conf", mode: 420, overwrite: true,
       contents: {source: "data:,%5Bmain%5D%0Ano-auto-default%3D*%0A%0A%5Bconnection%5D%0Aconnection.lldp%3D1%0A"}}]}}' > "$w/live.ign"
  if [ "${LIVE_PASSWORD:-no}" = yes ]; then
    local pw hash
    read -rsp "Console password for user core on the discovery ISO: " pw </dev/tty; echo >&2
    [ -n "$pw" ] || die "discover-live: empty password"
    hash=$(openssl passwd -6 -stdin <<<"$pw"); unset pw
    H="$hash" jq '.passwd.users[0].passwordHash = env.H' "$w/live.ign" > "$w/live.ign.new" && mv "$w/live.ign.new" "$w/live.ign"
    say "ℹ console login enabled: user core, the password you typed (hash in the ISO; delete the ISO after use)"
  fi
  base=$(base_iso)
  rm -f "$iso"
  for f in "$w"/net/*.nmconnection; do args+=(--network-keyfile "$f"); done
  CI_DIRS=("$w" "$out" "$(cd "$(dirname "$base")" && pwd)")
  coreos_installer iso customize --live-ignition "$w/live.ign" "${args[@]}" -o "$iso" "$(cd "$(dirname "$base")" && pwd)/$(basename "$base")"
  rm -f "$w/live.ign"   # the keyfiles stay in $w/net for review
  say "✓ $iso  (layout $layout, ${ip:-dhcp}, $mac_1${mac_2:+ + $mac_2})"
  if [ -n "${ISO_PUBLISH_DIR:-}" ]; then
    publish_iso "$iso" "$ISO_PUBLISH_DIR" "$iso_name" "$iso_url"
  else
    say "▶ ISO_PUBLISH_DIR is not set: boot the machine from that file yourself (USB, BMC console), then: make discover-live-gather NODE=$hostname"
  fi
}

#---- boot / finish -------------------------------------------------------------------------------
do_boot() {
  [ -n "$(hv "$id" BMC_ADDRESS)" ] || die "${id}_BMC_ADDRESS is not set: boot $iso by hand, then make discover-live-gather NODE=$hostname"
  [ -n "$iso_url" ] || die "ISO_URL is not set: the BMC needs a URL to fetch the ISO from"
  rf boot-iso "$iso_url"
}

do_finish() { # report what really happened: a BMC error must not read as "powered off"
  local rc=0 done_=""
  if [ -n "$(hv "$id" BMC_ADDRESS)" ]; then
    if rf eject; then done_="virtual CD ejected"; else rc=1; say "❗$hostname: the virtual CD was NOT ejected - the machine boots the live ISO again next time"; fi
    if rf off; then done_="${done_:+$done_, }powered off"; else rc=1; say "❗$hostname: power-off was NOT accepted - the machine may still be running the live ISO"; fi
  else
    say "ℹ $hostname: no ${id}_BMC_ADDRESS - remove the boot media and power the machine off yourself"
  fi
  if [ -n "${ISO_PUBLISH_DIR:-}" ]; then rm -f "$ISO_PUBLISH_DIR/$iso_name"; fi
  rm -rf "$iso" "$out/live-$hostname"
  done_="${done_:+$done_, }discovery ISO removed"
  if [ "$rc" = 0 ]; then say "✓ $hostname: $done_"; else say "❗$hostname: $done_ - see the errors above (make bmc-status, make bmc-media-status)"; fi
  return "$rc"
}

#---- gather --------------------------------------------------------------------------------------
# Runs on the node as root. Prints tab-separated records: INFO, NIC, DISK, CHECK.
node_script() { cat <<'NODE'
set -u
lldp_wait="$1"; gateway="$2"; mtu="$3"; apiname="$4"; probe_vlans="$5"; lacp_probe="$6"
t() { tr '\t\r\n' '   ' | sed 's/^ *//; s/ *$//'; }
v() { [ -n "$1" ] && printf '%s' "$1" || printf -- '-'; }
w=$(mktemp -d)
phys=""; for d in /sys/class/net/*; do [ -e "$d/device" ] && phys="$phys ${d##*/}"; done
carrier() { [ "$(cat "/sys/class/net/$1/carrier" 2>/dev/null)" = 1 ]; }
master() { [ ! -e "/sys/class/net/$1/master" ] || basename "$(readlink -f "/sys/class/net/$1/master")"; }
# bring up every port that has no profile, with LLDP reception and no addresses, to see carrier
# and the switch on the other end
free=""
for n in $phys; do
  con=$(nmcli -g GENERAL.CONNECTION device show "$n" 2>/dev/null)
  case "$con" in "Wired connection"*) nmcli connection delete "$con" >/dev/null 2>&1; con="" ;; probe-*) free="$free $n" ;; esac
  if [ -z "$con" ]; then
    nmcli device set "$n" managed yes >/dev/null 2>&1
    nmcli connection add type ethernet ifname "$n" con-name "probe-$n" ipv4.method disabled ipv6.method disabled \
      connection.lldp enable-rx >/dev/null 2>&1 || ip link set "$n" up >/dev/null 2>&1
    free="$free $n"
  fi
done
# Listen on every port for what the switch sends by itself: LACPDUs (a switch in LACP active mode
# sends them whether or not anything answers) and 802.1Q-tagged frames (which VLANs are trunked
# here). Counted by an nftables ingress hook - it sees a frame before a bond or a VLAN device
# does, and it copes with NICs that strip the tag in hardware. Promiscuous mode, because a NIC
# otherwise drops the VLANs it has no interface for.
capture=no
if [ -n "$phys" ] && command -v nft >/dev/null 2>&1; then
  for n in $phys; do ip link set "$n" promisc on 2>/dev/null; done
  devs=$(for n in $phys; do printf '"%s", ' "$n"; done)
  nft -f - <<EOF && capture=yes
table netdev discover {
  set vlans { typeof iifname . vlan id; flags dynamic; size 65535; counter; }
  set lacp { typeof iifname . @ll,160,48 . @ll,208,16 . @ll,256,8; flags dynamic; size 4096; counter; }
  chain in { type filter hook ingress devices = { ${devs%, } } priority -500;
    ether type 8021q update @vlans { iifname . vlan id }
    ether type 0x8809 @ll,112,8 1 update @lacp { iifname . @ll,160,48 . @ll,208,16 . @ll,256,8 }
  }
}
EOF
fi
sleep "$lldp_wait"
lldp=$(nmcli -t -e no -f all device lldp list 2>/dev/null)
: > "$w/seen"; : > "$w/heard"; : > "$w/lacp"; : > "$w/probe"
# every VLAN the switch names in LLDP (nmcli shows only the first one; D-Bus has the list)
for n in $phys; do
  p=$(nmcli -g GENERAL.DBUS-PATH device show "$n" 2>/dev/null)
  [ -n "$p" ] || continue
  busctl -j get-property org.freedesktop.NetworkManager "$p" org.freedesktop.NetworkManager.Device LldpNeighbors 2>/dev/null |
    jq -r '(.data[0] // {}) | [((.["ieee-802-1-pvid"].data // "-") | tostring),
           (((.["ieee-802-1-vlans"].data // []) | map((.vid.data | tostring) + (if (.name.data // "") != "" then "(" + .name.data + ")" else "" end)) | join(" ")) as $l | if $l == "" then "-" else $l end)] | @tsv' \
    > "$w/lldp.$n" 2>/dev/null
done
dmi() { local f x; for f in "$@"; do x=$(cat "/sys/class/dmi/id/$f" 2>/dev/null | t); [ -z "$x" ] || { printf '%s' "$x"; return; }; done; }
# a replaced system board can leave the system vendor and product blank: fall back to board and chassis
printf 'INFO\t%s\t%s\t%s\t%s\t%s\n' "$(v "$(dmi sys_vendor board_vendor chassis_vendor)")" "$(v "$(dmi product_name board_name)")" \
  "$(v "$(cat /sys/class/dmi/id/product_serial 2>/dev/null | t)")" "$([ -d /sys/firmware/efi ] && echo UEFI || echo BIOS)" "$(uname -r)"
for n in $phys; do
  s=/sys/class/net/$n
  mac=$(cat "$s/bonding_slave/perm_hwaddr" 2>/dev/null || cat "$s/address")
  car=down; carrier "$n" && car=up
  spd=$(cat "$s/speed" 2>/dev/null); case "$spd" in ''|-1) spd=- ;; esac
  drv=$(basename "$(readlink -f "$s/device/driver" 2>/dev/null)" 2>/dev/null)
  mdl=$(udevadm info -q property -p "$s" 2>/dev/null | sed -n 's/^ID_MODEL_FROM_DATABASE=//p' | head -1)
  mst=$(master "$n")
  nb=$(awk -v dev="$n" -F: '
      { k = $1; sub(/^[^.]*\./, "", k); val = substr($0, length($1) + 2); idx = $1; sub(/\..*/, "", idx) }
      k == "DEVICE" { cur[idx] = val }
      { f[idx, k] = val }
      END { for (i in cur) if (cur[i] == dev) { printf "%s port %s", f[i, "SYSTEM-NAME"], f[i, "PORT-ID"]
              if (f[i, "PORT-DESCRIPTION"] != "") printf " (%s)", f[i, "PORT-DESCRIPTION"]; exit } }' <<<"$lldp")
  desc="$drv${mdl:+ $mdl}${mst:+ [in $mst]}${nb:+ <-> $nb}"
  printf 'NIC\t%s\t%s\t%s\t%s\t%s\n' "$n" "$mac" "$car" "$spd" "$(v "$(printf '%s' "$desc" | t)")"
done

# Ask for VLANs that stayed silent: a VLAN interface per id, then an IPv6 all-nodes ping. Anything
# with IPv6 enabled on that VLAN answers, which proves the VLAN reaches this port. Silence proves
# nothing. Needs no address and leaves the IPv4 network alone.
if [ -n "$probe_vlans" ]; then
  bases=""
  for n in $phys; do
    carrier "$n" || continue
    b=$(master "$n"); b="${b:-$n}"
    case " $bases " in *" $b "*) ;; *) bases="$bases $b" ;; esac
  done
  i=0; : > "$w/vl"
  for b in $bases; do for vid in $probe_vlans; do
    i=$((i + 1))
    if ip link add link "$b" name "dv$i" type vlan id "$vid" 2>/dev/null; then
      ip link set "dv$i" addrgenmode eui64 2>/dev/null; ip link set "dv$i" up; printf '%s %s %s\n' "dv$i" "$b" "$vid" >> "$w/vl"
    else printf '%s\t%s\tused\n' "$b" "$vid" >> "$w/probe"; fi
  done; done
  sleep 4
  while read -r d b vid; do ping -6 -c 3 -i 0.5 -W 1 -I "$d" ff02::1 > "$w/$d.out" 2>&1 & done < "$w/vl"; wait
  while read -r d b vid; do
    own=$(ip -6 -o addr show dev "$d" scope link | awk '{ sub(/\/.*/, "", $4); print $4 }')
    c=$(grep -o 'bytes from [^ ]*' "$w/$d.out" | sed 's/^bytes from //; s/%.*//; s/:$//' | grep -vxF -e "$own" | sort -u | grep -c .)
    printf '%s\t%s\t%s\n' "$b" "$vid" "$c" >> "$w/probe"
    ip link del "$d" 2>/dev/null
  done < "$w/vl"
fi

# LACP. A bond in 802.3ad mode knows exactly what the switch answered: read it. Ports that are
# idle are put in a throw-away 802.3ad bond for a few seconds so that a switch in LACP passive
# mode, which never speaks first, answers too. A port carrying the live connection is left alone.
bond_partners() { # <bond> <source>: port source aggregator partner-mac partner-key partner-port partner-state
  awk -v src="$2" '
    /^Slave Interface:/ { s = $3; sec = "" }
    /^Aggregator ID:/ && s != "" { agg[s] = $3 }
    /details actor lacp pdu:/ { sec = "a" }
    /details partner lacp pdu:/ { sec = "p" }
    sec == "p" && /system mac address:/ { mac[s] = $4 }
    sec == "p" && /oper key:/ { key[s] = $3 }
    sec == "p" && /port number:/ { pn[s] = $3 }
    sec == "p" && /port state:/ { st[s] = $3 }
    END { for (s in agg) printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", s, src, agg[s], (mac[s] == "" ? "00:00:00:00:00:00" : mac[s]), key[s] + 0, pn[s] + 0, st[s] + 0 }' "/proc/net/bonding/$1" 2>/dev/null
}
for b in /sys/class/net/*/bonding; do
  [ -e "$b/mode" ] || continue
  case "$(cat "$b/mode")" in 802.3ad*) b="${b%/bonding}"; bond_partners "${b##*/}" bond >> "$w/lacp" ;; esac
done
idle=""; for n in $free; do if carrier "$n" && [ -z "$(master "$n")" ]; then idle="$idle $n"; fi; done
if [ "$lacp_probe" != no ] && [ -n "$idle" ] && ip link add lacpprobe type bond mode 802.3ad lacp_rate fast miimon 100 2>/dev/null; then
  for n in $idle; do
    nmcli device set "$n" managed no >/dev/null 2>&1
    ip link set "$n" down; ip link set "$n" master lacpprobe
  done
  ip link set lacpprobe up
  sleep 15
  bond_partners lacpprobe probe >> "$w/lacp"
  ip link del lacpprobe 2>/dev/null
  for n in $idle; do nmcli device set "$n" managed yes >/dev/null 2>&1; nmcli connection up "probe-$n" >/dev/null 2>&1; done
fi
# Read the capture only now, after the LACP probe: a switch keeps a port-channel member suspended
# until LACP is up, so an idle port passes its VLANs only while it sits in the temporary bond.
if [ "$capture" = yes ]; then
  cap=$(nft -j list table netdev discover 2>/dev/null)
  nft delete table netdev discover 2>/dev/null
  for n in $phys; do ip link set "$n" promisc off 2>/dev/null; done
  # port  vlan  frames
  jq -r '.nftables[] | .set? | select(.name == "vlans") | .elem[]? | [.elem.val.concat[0], .elem.val.concat[1], .elem.counter.packets] | @tsv' <<<"$cap" > "$w/seen" 2>/dev/null
  # port  system-mac  key  state  frames   (raw payload comes back as numbers or 0x strings)
  jq -r 'def num: if type == "number" then . else (tostring | ltrimstr("0x") | explode | reduce .[] as $c (0; . * 16 + (if $c > 96 then $c - 87 elif $c > 64 then $c - 55 else $c - 48 end))) end;
         def mac: num as $n | [range(5; -1; -1) | ($n / pow(256; .) | floor) % 256] | map(. as $b | "0123456789abcdef" | .[($b / 16 | floor):($b / 16 | floor) + 1] + .[($b % 16):($b % 16) + 1]) | join(":");
         .nftables[] | .set? | select(.name == "lacp") | .elem[]? | [.elem.val.concat[0], (.elem.val.concat[1] | mac), (.elem.val.concat[2] | num), (.elem.val.concat[3] | num), .elem.counter.packets] | @tsv' <<<"$cap" > "$w/heard" 2>/dev/null
fi
# SW  port  lacp-status  lag-id  lacp-text  lldp-pvid  lldp-vlans  tagged-vlans-seen  vlans-answered  vlans-silent
for n in $phys; do
  st=unknown; lag=-; txt=""
  IFS=$'\t' read -r _ src _ pmac pkey pport pstate < <(awk -F'\t' -v n="$n" '$1 == n' "$w/lacp") || true
  IFS=$'\t' read -r _ hmac hkey hstate hcount < <(awk -F'\t' -v n="$n" '$1 == n' "$w/heard" | sort -t$'\t' -k5,5nr | head -1) || true
  if [ -n "${src:-}" ]; then
    how="asked with a temporary bond"; [ "$src" = probe ] || how="from the $(master "$n") bond"
    if [ "$pmac" = 00:00:00:00:00:00 ]; then
      st=none; txt="no LACP partner ($how): the switch port does not speak LACP - no port-channel, or a static one (mode on)"
    else
      lag="$pmac/$pkey"; pm=passive; [ $((pstate & 1)) -eq 0 ] || pm=active
      if [ $((pstate & 4)) -eq 0 ]; then st=individual; txt="the switch answers LACP but marks the port individual, not aggregatable"
      elif [ $((pstate & 8)) -eq 0 ]; then st=nosync; txt="the switch answers LACP but is not in sync (suspended or mismatched port-channel)"
      else st=up; txt="LACP negotiated"; fi
      txt="$txt ($how): switch $pmac key $pkey port $pport, LACP $pm"
    fi
  elif [ -n "${hmac:-}" ]; then
    st=heard; lag="$hmac/$hkey"; txt="LACPDUs heard ($hcount in ${lldp_wait}s): switch $hmac key $hkey, LACP active; not negotiated here because the port is in use"
  elif ! carrier "$n"; then st=down; txt="no link"
  elif [ "$capture" != yes ]; then txt="could not listen (no nft on this live image)"
  else
    why="the port is in use, so it was not asked"; [ "$lacp_probe" != no ] || why="not asked (LACP_PROBE=no)"
    txt="no LACPDUs heard in ${lldp_wait}s; $why - a switch in LACP passive mode stays silent"
  fi
  unset src pmac pkey pport pstate hmac hkey hstate hcount
  IFS=$'\t' read -r pvid lv < "$w/lldp.$n" 2>/dev/null || { pvid=-; lv=-; }
  seen=$(awk -F'\t' -v n="$n" '$1 == n { print $2 }' "$w/seen" | sort -n | xargs)
  b=$(master "$n"); b="${b:-$n}"
  ans=$(awk -F'\t' -v b="$b" '$1 == b && $3 != "used" && $3 > 0 { print $2 }' "$w/probe" | sort -n | xargs)
  sil=$(awk -F'\t' -v b="$b" '$1 == b && $3 == 0 { print $2 }' "$w/probe" | sort -n | xargs)
  printf 'SW\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$st" "$lag" "$txt" "$(v "${pvid:-}")" "$(v "${lv:-}")" "$(v "$seen")" "$(v "$ans")" "$(v "$sil")"
done
lsblk -J -b -d -o NAME,TYPE,SIZE,MODEL,SERIAL,WWN,TRAN,ROTA 2>/dev/null | jq -r '.blockdevices[] | select(.type == "disk")
  | def e: if . == null or . == "" then "-" else (tostring | gsub("[\t ]+$"; "")) end;
    [.name, (.model | e), (.serial | e), (.wwn | e), ((.size | tonumber) / 1e9 | floor), (if (.rota | tostring) == "true" or (.rota | tostring) == "1" then "HDD" else "SSD" end), (.tran | e)] | @tsv' |
while IFS=$'\t' read -r name model serial wwn size media tran; do
  byid=""
  for pat in 'wwn-*' 'nvme-eui.*' 'nvme-*' 'scsi-*' 'ata-*' '*'; do
    for l in /dev/disk/by-id/$pat; do
      [ -e "$l" ] || continue
      case "$l" in *-part[0-9]*|*_[0-9]) continue ;; esac
      if [ "$(readlink -f "$l")" = "/dev/$name" ]; then byid="$l"; break 2; fi
    done
  done
  [ "$size" -gt 0 ] || continue                     # an empty card reader is not a disk
  # WWN: the kernel's value comes from the controller, and behind a RAID controller it is the
  # controller's invention. udev's wwn- link is what /dev/disk/by-id will show: trust that.
  case "$byid" in
    /dev/disk/by-id/wwn-*) wwn="${byid#/dev/disk/by-id/wwn-}" ;;
    *) case "$wwn" in 0x*) [ -e "/dev/disk/by-id/wwn-$wwn" ] || wwn=- ;; esac ;;
  esac
  case "$wwn" in 0x0000000000000000|0x) wwn=- ;; esac
  [ "$tran" != - ] || tran=$(v "$(udevadm info -q property -n "/dev/$name" 2>/dev/null | sed -n 's/^ID_BUS=//p' | head -1)")
  parts=$(lsblk -n -o TYPE "/dev/$name" | grep -c part)
  fs=$(lsblk -n -o FSTYPE "/dev/$name" | grep -v '^$' | sort -u | xargs | tr ' ' ',')
  mnt=$(lsblk -n -o MOUNTPOINT "/dev/$name" | grep -v '^$' | head -1)
  if [ -n "$mnt" ]; then note="IN USE by the live system ($mnt)"
  elif [ "$parts" -gt 0 ] || [ -n "$fs" ]; then note="not empty: $parts partition(s)${fs:+, $fs}"
  else note="empty"; fi
  printf 'DISK\tdisk\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$model" "$serial" "$wwn" "$size" "$media" "$tran" "$note" "$(v "$byid")"
done
# is the network this layout describes actually usable?
if [ -n "$gateway" ]; then
  if ping -c 2 -W 2 "$gateway" >/dev/null 2>&1; then printf 'CHECK\tok\tgateway %s answers\n' "$gateway"
  else printf 'CHECK\tfail\tgateway %s does not answer ping\n' "$gateway"; fi
  if [ -n "$mtu" ] && [ "$mtu" -gt 1500 ]; then
    if ping -c 2 -W 2 -M do -s $((mtu - 28)) "$gateway" >/dev/null 2>&1; then printf 'CHECK\tok\tMTU %s passes unfragmented to the gateway\n' "$mtu"
    else printf 'CHECK\tfail\tMTU %s does not pass to the gateway (a switch port or the gateway is at a smaller MTU)\n' "$mtu"; fi
  fi
fi
if [ -n "$apiname" ]; then
  a=$(getent ahostsv4 "$apiname" 2>/dev/null | awk 'NR == 1 {print $1}')
  if [ -n "$a" ]; then printf 'CHECK\tok\tDNS from the node: %s -> %s\n' "$apiname" "$a"
  else printf 'CHECK\tfail\tDNS from the node: %s does not resolve\n' "$apiname"; fi
fi
if chronyc -n tracking 2>/dev/null | grep -q 'Leap status *: Normal'; then printf 'CHECK\tok\ttime is synchronised (%s)\n' "$(chronyc -n tracking | awk -F': *' '/^Reference ID/ {print $2}')"
else printf 'CHECK\twarn\ttime is not synchronised yet (live default NTP servers; the install uses NTP_SERVERS)\n'; fi
rm -rf "$w"
NODE
}

vlan_list() { # "100 200-203,300" -> "100 200 201 202 203 300", at most 64 ids
  local out="" x a b n=0
  for x in ${1//,/ }; do
    a="${x%-*}"; b="${x#*-}"
    [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] && [ "$b" -le 4094 ] && [ "$a" -le "$b" ] || die "discover-live: PROBE_VLANS: '$x' is not a VLAN id or range (1-4094)"
    while [ "$a" -le "$b" ]; do out="$out $a"; a=$((a + 1)); n=$((n + 1)); done
  done
  [ "$n" -le 64 ] || die "discover-live: PROBE_VLANS names $n VLANs; at most 64 at a time"
  echo "${out# }"
}

do_gather() {
  local t=0 limit="${LIVE_TIMEOUT:-900}" raw apiname="" probe="" mv="${MACHINE_VLAN:-}" l1="" l2="" outdir report hl want
  probe=$(vlan_list "${PROBE_VLANS:-}")
  if [ -z "$ssh_host" ]; then
    ssh_host=$(ask "Address of the booted node (shown on its console)"); [ -n "$ssh_host" ] || die "discover-live: no address"
  fi
  say "waiting for ssh on $ssh_host (up to ${limit}s; a server takes several minutes to POST and boot)"
  until ssh -n "${ssh_opts[@]}" "core@$ssh_host" true 2>/dev/null; do
    t=$((t + 10)); [ "$t" -le "$limit" ] || die "discover-live: no ssh on $ssh_host after ${limit}s. On the node's console: is the ISO booted, and does 'ip -br addr' show the address? Layout '$layout' may not match the switch ports (try LIVE_LAYOUT=single-static-vlan or single-static). See docs/DISCOVERY.md"
    sleep 10
  done
  [ -z "${CLUSTER_NAME:-}" ] || [ -z "${BASE_DOMAIN:-}" ] || apiname="api.$CLUSTER_NAME.$BASE_DOMAIN"
  say "collecting (listening ${LLDP_WAIT:-35}s for LLDP, LACP and tagged frames${probe:+, then asking for VLANs $probe})"
  work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
  raw=$(node_script | ssh "${ssh_opts[@]}" "core@$ssh_host" sudo bash -s -- "${LLDP_WAIT:-35}" "'${GATEWAY:-}'" "'${MACHINE_MTU:-}'" "'$apiname'" "'$probe'" "'${LACP_PROBE:-yes}'") || die "discover-live: the collection script failed on $ssh_host"
  grep '^NIC' <<<"$raw" | cut -f2- > "$work/nics.tsv" || true
  grep '^DISK' <<<"$raw" | cut -f2- > "$work/disks.tsv" || true
  grep '^SW' <<<"$raw" | cut -f2- > "$work/sw.tsv" || true
  grep '^CHECK' <<<"$raw" | cut -f2- > "$work/checks.tsv" || true
  IFS=$'\t' read -r _ vendor product serial fw kernel < <(grep '^INFO' <<<"$raw") || true
  model="${vendor:-} ${product:-}"; serial="${serial:--}"; power="On, $fw boot, kernel $kernel"
  source_desc="$hostname at $ssh_host (live RHCOS)"
  bmc_address=$(hv "$id" BMC_ADDRESS); vmedia=$(hv "$id" VMEDIA); bmc_hostname="$hostname"
  live=yes
  # propose the ports the env block already names
  def_nic1=$(awk -F'\t' -v m="${mac_1,,}" 'tolower($2) == m { print NR; exit }' "$work/nics.tsv")
  def_nic2=$(awk -F'\t' -v m="${mac_2,,}" 'm != "" && tolower($2) == m { print NR; exit }' "$work/nics.tsv")
  # shellcheck source=discover-common.sh
  . "$here/discover-common.sh"

  # LIST=yes chooses nothing; the ports the env block names are then the ones to judge
  if [ -n "$list" ] && [ -z "${nicid1:-}" ] && [ -n "$def_nic1" ]; then
    nicid1=$(sed -n "${def_nic1}p" "$work/nics.tsv" | cut -f1)
    [ -z "$def_nic2" ] || nicid2=$(sed -n "${def_nic2}p" "$work/nics.tsv" | cut -f1)
  fi

  # what the chosen ports mean for the layout
  sw() { awk -F'\t' -v n="$1" -v c="$2" '$1 == n { print $c }' "$work/sw.tsv"; }
  has() { case " $(sw "$1" 6 | sed 's/([^)]*)//g') $(sw "$1" 7) $(sw "$1" 8) " in *" $2 "*) return 0 ;; esac; return 1; }
  hl="NET_LAYOUT=$(host_layout "$id")"; want=""
  case "$hl:${BOND_MODE:-}" in *=bond-lacp-vlan:*) want=yes ;; *=bond:802.3ad) want=yes; hl="$hl with BOND_MODE=802.3ad" ;; esac
  if [ -n "${nicid1:-}" ] && [ -n "${nicid2:-}" ]; then
    l1=$(sw "$nicid1" 3); l2=$(sw "$nicid2" 3)
    if [ "$l1" != - ] && [ "$l1" = "$l2" ]; then
      printf 'ok\tLACP: %s and %s are in the same port-channel (switch %s, key %s): NET_LAYOUT=bond-lacp-vlan fits\n' "$nicid1" "$nicid2" "${l1%/*}" "${l1#*/}"
    elif [ "$l1" != - ] && [ "$l2" != - ]; then
      printf 'fail\tLACP: %s (%s) and %s (%s) answer from different port-channels: an LACP bond over them would only ever use one port. Put both switch ports in one port-channel (across two switches: MLAG/vPC)\n' "$nicid1" "$l1" "$nicid2" "$l2"
    elif [ "$l1" != - ] || [ "$l2" != - ]; then
      printf 'fail\tLACP: only one of %s and %s has an LACP partner: the port-channel is configured on one switch port only\n' "$nicid1" "$nicid2"
    elif [ "$(sw "$nicid1" 2)" = none ] && [ "$(sw "$nicid2" 2)" = none ]; then
      if [ -n "$want" ]; then printf 'fail\tLACP: neither %s nor %s has an LACP partner, but %s is an LACP bond: it would not pass traffic. Have the port-channel configured, or use NET_LAYOUT=bond with BOND_MODE=active-backup, or slb-vlan\n' "$nicid1" "$nicid2" "$hl"
      else printf 'ok\tLACP: neither %s nor %s has an LACP partner, which is what %s needs (no port-channel on the switch)\n' "$nicid1" "$nicid2" "$hl"; fi
    else
      printf 'warn\tLACP: could not be determined for %s and %s (see the per-port lines)\n' "$nicid1" "$nicid2"
    fi >> "$work/checks.tsv"
    [ -n "$want" ] || [ "$l1$l2" = "--" ] || printf 'warn\tLACP is enabled on the switch ports but %s is not an LACP bond: a port-channel without LACP fallback passes no traffic to it\n' "$hl" >> "$work/checks.tsv"
  fi
  if [ -n "$mv" ]; then
    for n in ${nicid1:-} ${nicid2:-}; do
      if has "$n" "$mv"; then printf 'ok\tVLAN %s (MACHINE_VLAN) is trunked to %s\n' "$mv" "$n"
      elif [ "$(sw "$n" 5)" = "$mv" ]; then printf 'warn\tVLAN %s (MACHINE_VLAN) is the untagged (native) VLAN of %s according to LLDP: the VLAN layouts send it tagged\n' "$mv" "$n"
      else printf 'warn\tVLAN %s (MACHINE_VLAN): no sign of it on %s (not in LLDP, no tagged frame seen). A quiet VLAN looks the same; the gateway check is the proof, or ask with PROBE_VLANS=%s\n' "$mv" "$n" "$mv"; fi
    done >> "$work/checks.tsv"
  fi

  say ""
  say "Switch side, per port"
  while IFS=$'\t' read -r n _ _ txt pvid lv seen ans sil; do
    say "  $n"
    say "      LACP   $txt"
    [ "$pvid$lv" = "--" ] || say "      LLDP   untagged (native) VLAN ${pvid}; VLANs named by the switch: $lv"
    say "      VLANs  tagged frames seen: $([ "$seen" = - ] && echo none || echo "$seen")"
    [ "$ans" = - ] || say "             answered when asked: $ans"
    [ "$sil" = - ] || say "             silent when asked (not proof of absence): $sil"
  done < "$work/sw.tsv"
  say ""
  say "Checks from the node (layout $layout)"
  while IFS=$'\t' read -r st msg; do
    case "$st" in ok) say "  ✓ $msg" ;; warn) say "  ⚠ $msg" ;; *) say "  ❗$msg" ;; esac
  done < "$work/checks.tsv"

  # the whole report as one file
  outdir="${TMP_DIR:-$ROOT/tmp}/discover"; mkdir -p "$outdir"; report="$outdir/$hostname.report.md"
  cell() { sed 's/|/\\|/g'; }
  {
    echo "# Discovery report: $hostname"
    echo
    echo "- Collected: $(date -u +%Y-%m-%dT%H:%M:%SZ) from $ssh_host, booted from the RHCOS live ISO (layout \`$layout\`)"
    echo "- Machine: $model, serial $serial, $fw boot, kernel $kernel"
    echo
    echo "## Network ports"
    echo
    echo "| # | Interface | Permanent MAC | Link | Mb/s | Driver, model, switch port (LLDP) |"
    echo "|---|---|---|---|---|---|"
    cell < "$work/nics.tsv" | awk -F'\t' '{ printf "| %d | %s | %s | %s | %s | %s |\n", NR, $1, $2, $3, $4, $5 }'
    echo
    echo "## Switch side"
    echo
    echo "| Interface | LACP | Untagged VLAN (LLDP) | VLANs named by the switch (LLDP) | Tagged frames seen | Answered when asked | Silent when asked |"
    echo "|---|---|---|---|---|---|---|"
    cell < "$work/sw.tsv" | awk -F'\t' '{ printf "| %s | %s | %s | %s | %s | %s | %s |\n", $1, $4, $5, $6, $7, $8, $9 }'
    echo
    echo "Listening lasted ${LLDP_WAIT:-35} seconds. A VLAN with no traffic in that time, or with nothing that"
    echo "answers IPv6, is not shown although it may be trunked. A static port-channel (no LACP) cannot be"
    echo "told from a plain port."
    echo
    echo "## Disks"
    echo
    echo "| # | Device | Model | Serial | WWN | GB | Media | Bus | State | by-id path |"
    echo "|---|---|---|---|---|---|---|---|---|---|"
    cell < "$work/disks.tsv" | awk -F'\t' '{ printf "| %d | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", NR, $2, $3, $4, $5, $6, $7, $8, $9, $10 }'
    echo
    echo "## Checks"
    echo
    while IFS=$'\t' read -r st msg; do echo "- **$st**: $msg"; done < "$work/checks.tsv"
    if [ -z "$list" ]; then
      echo
      echo "## Chosen"
      echo
      echo "- Install NICs: ${nicid1:-none}${nicid2:+, $nicid2}"
      echo "- Install disk: row ${disk:-none}; data disks: ${data_paths:-none}"
      for f in env agent-config.yaml install-config.yaml; do
        echo; echo "### $hostname.$f"; echo; echo '```'; cat "$outdir/$hostname.$f"; echo '```'
      done
    fi
  } > "$report"
  say ""
  say "▶ report saved: $report"
}

case "$action" in
  iso) do_iso ;;
  boot) do_boot ;;
  gather) do_gather ;;
  finish) do_finish ;;
  *) die "$usage" ;;
esac
