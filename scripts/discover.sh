#!/usr/bin/env bash
# shellcheck disable=SC2034  # many variables here are read by discover-common.sh, sourced at the end
#
# discover.sh [<BMnn|hostname> | --bmc <address>] [options]
#
# Ask a machine's BMC which network ports and disks it has, let you pick the ones the install
# should use, and print the result three ways: a cluster.env host block, an agent-config.yaml
# host entry, and install-config.yaml fragments. Read-only: nothing on the BMC is changed.
#
#   <BMnn|hostname>     a host block that already has BMnn_BMC_ADDRESS
#   --bmc <address>     a BMC not in the env file yet: a host name or IP, a URL, or any address
#                       form the installer accepts (redfish+https://..., idrac-virtualmedia://...,
#                       ilo5-virtualmedia://..., ipmi://...). Prompted for when neither is given.
#   --id BMnn  --hostname <name>  --role master|arbiter|worker     identity for the output
#   --nic1 N  --nic2 N|none  --disk N  --data "N N"|none            answers, to skip the prompts
#   --protocol auto|redfish|ipmi                                    default auto
#   --list              print the inventory and stop
#
# Credentials: BMC_USER / BMC_PASS from the environment or secrets.env; whatever is missing is
# prompted for (the password without echo) and is not stored. They reach curl on stdin and
# ipmitool through its environment, never a command line.
#
# How it asks:
#   Redfish (any vendor)  Systems/<id>/EthernetInterfaces, Storage/*/Drives and Volumes,
#                         Managers/*/VirtualMedia
#   HPE iLO additions     Systems/<id>/BaseNetworkAdapters (link state per port) and
#                         SmartStorage/ArrayControllers (drives and logical drives behind a
#                         Smart Array, which iLO 5 does not list under Storage)
#   Dell iDRAC            the standard resources are complete; nothing extra is needed
#   IPMI (ipmitool)       model and serial from the FRU, the BMC's own MAC, and on Dell the host
#                         NIC MACs (delloem). IPMI has no command for host NICs in general or for
#                         disks at all, so this path is a fallback and says what it cannot see.
#
# What no BMC knows: the kernel's interface names (eno1, ens1f0) and the node's IP address.
# Output goes to stdout and to $TMP_DIR/discover/<hostname>.*; tables and prompts go to stderr.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

target="" bmc="" id="" hostname="" role="" nic1="" nic2="" disk="" data="" protocol=auto list="" extra=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bmc) bmc="${2:?--bmc needs an address}"; shift 2 ;;
    --id) id="${2:?}"; shift 2 ;;
    --hostname) hostname="${2:?}"; shift 2 ;;
    --role) role="${2:?}"; shift 2 ;;
    --nic1) nic1="${2:?}"; shift 2 ;;
    --nic2) nic2="${2:?}"; shift 2 ;;
    --disk) disk="${2:?}"; shift 2 ;;
    --data) data="${2:?}"; shift 2 ;;
    --protocol) protocol="${2:?}"; shift 2 ;;
    --list) list=yes; shift ;;
    -h|--help) sed -n '3,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "discover: unknown option $1" ;;
    *) [ -z "$target" ] || die "discover: one host at a time"; target="$1"; shift ;;
  esac
done


#---- which machine -------------------------------------------------------------------------------
if [ -n "$target" ]; then
  [ -z "$bmc" ] || die "discover: give a host or --bmc, not both"
  id=$(resolve_host "$target")
  hostname=$(hv "$id" HOSTNAME); role="${role:-$(host_role "$id")}"
  bmc=$(hv "$id" BMC_ADDRESS)
  [ -n "$bmc" ] || die "${id}_BMC_ADDRESS is not set; use --bmc <address>"
fi
[ -n "$bmc" ] || bmc=$(ask "BMC address (host, IP or URL)")
[ -n "$bmc" ] || die "discover: no BMC address"

# the scheme decides the protocol; the rest is host[:port] and an optional path
bmc_split "$bmc"
[ "$BMC_PROTO" != ipmi ] || protocol=ipmi
bmc_host="$BMC_HOSTPORT"; bmc_path="$BMC_PATH"; base="$BMC_BASE"; scheme="${BMC_BASE%%://*}"
bmc_tls

#---- credentials ---------------------------------------------------------------------------------
load_secrets
if [ -z "${BMC_USER:-}" ]; then BMC_USER=$(ask "BMC user for $bmc_host"); fi
if [ -z "${BMC_PASS:-}" ]; then
  printf 'BMC password for %s@%s: ' "$BMC_USER" "$bmc_host" >&2
  IFS= read -rs BMC_PASS || true; echo >&2
fi
[ -n "${BMC_USER:-}" ] && [ -n "${BMC_PASS:-}" ] || die "discover: BMC user and password are needed (secrets.env, or answer the prompts)"

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
: > "$work/nics.tsv"; : > "$work/disks.tsv"
# nics.tsv:  id  mac  link  speed  description
# disks.tsv: kind  id  model  serial  wwn  size_gb  media  bus  note      ("-" = unknown)

BMC_CURL_ERR="$work/curl.err"
rf_raw() { BMC_TIMEOUT="${RF_TIMEOUT:-60}" bmc_curl GET "$base$1"; }   # body, then the HTTP code on a last line
get() { # get <path> - the JSON body, or fail quietly (optional resources)
  local r code; r=$(rf_raw "$1"); code=$(tail -n1 <<<"$r")
  case "$code" in 2??) sed '$d' <<<"$r" ;; *) return 1 ;; esac
}
must() { # must <path> - the JSON body, or stop with the reason
  local r code; r=$(rf_raw "$1"); code=$(tail -n1 <<<"$r")
  case "$code" in
    2??) sed '$d' <<<"$r" ;;
    401|403) die "discover: $bmc_host refused the credentials (HTTP $code)" ;;
    ""|000) die "discover: no answer from $base$1: $(bmc_why)" ;;
    *) die "discover: HTTP $code from $base$1" ;;
  esac
}
members() { jq -r '.Members[]?."@odata.id" // empty'; }

JQ_LIB='
  def clean: if . == null then "-" else (tostring | gsub("[\t\r\n]"; " ") | gsub("^ +| +$"; "") | if . == "" then "-" else . end) end;
  def hex: ascii_downcase | sub("^(naa\\.|eui\\.|0x)"; "") | gsub("[^0-9a-f]"; "");
  def wwn:
    [.Identifiers[]? | select((.DurableName // "") != "")] as $i
    | ([$i[] | select(.DurableNameFormat == "NAA") | "0x" + (.DurableName | hex)][0])
      // ([$i[] | select(.DurableNameFormat == "EUI" or .DurableNameFormat == "NGUID") | "eui." + (.DurableName | hex)][0])
      // "-";
  # MegaRAID-family controllers (Dell PERC and others) invent a SAS address 0x44332211<nn>000000 for
  # each SATA drive and report it as the WWN. The operating system never sees it.
  def realwwn: wwn | if test("^0x44332211[0-9a-f]{2}000000$") then "-" else . end;
  def gb: if . == null then "-" else (. / 1e9 | floor) end;
'

#---- Redfish -------------------------------------------------------------------------------------
redfish_discover() {
  local root sys sysj mgr e s sj d v vols c seen_hpe=""
  root=$(must /redfish/v1/)
  # a replaced system board can leave Vendor, Manufacturer and Model blank: fall back to the Oem key
  vendor=$(jq -r '[(.Vendor // "" | gsub("^ +| +$"; "")), ((.Oem // {}) | keys[0] // ""), "unknown"] | map(select(. != "")) | .[0]' <<<"$root")
  case "$bmc_path" in
    */redfish/v1/Systems/*) sys="/redfish/v1/Systems/${bmc_path#*/redfish/v1/Systems/}"; sys="${sys%/}" ;;
    *) sys=$(must /redfish/v1/Systems | members | head -1) ;;
  esac
  [ -n "$sys" ] || die "discover: $bmc_host lists no system under /redfish/v1/Systems"
  sys="${sys%/}"
  sysj=$(must "$sys")
  model=$(jq -r --arg v "$vendor" "$JQ_LIB"'"\(.Manufacturer | clean | if . == "-" then $v else . end) \(.Model | clean)"' <<<"$sysj")
  # Dell: SerialNumber is the system board's; the service tag, which is what the operating system
  # reports as the product serial, is in SKU
  serial=$(jq -r "$JQ_LIB"'if (.Oem.Dell // null) != null and (.SKU | clean) != "-" then (.SKU | clean) else (.SerialNumber | clean) end' <<<"$sysj")
  bmc_hostname=$(jq -r '.HostName // ""' <<<"$sysj")
  power=$(jq -r '.PowerState // "unknown"' <<<"$sysj")
  extra=$(jq -r '"bios=\(.BiosVersion // "-")  health=\(.Status.HealthRollup // .Status.Health // "-")  cpu=\(.ProcessorSummary.Count // "-") x \(.ProcessorSummary.Model // "-" | gsub("^ +| +$"; ""))  memory=\(.MemorySummary.TotalSystemMemoryGiB // "-") GiB"' <<<"$sysj")

  # virtual CD: the first VirtualMedia member of a manager that can hold a CD or DVD image
  vmedia=""
  for mgr in $(get /redfish/v1/Managers | members); do
    for v in $(get "${mgr%/}/VirtualMedia" | members); do
      if get "$v" | jq -e '[.MediaTypes[]? | ascii_downcase] | any(. == "cd" or . == "dvd")' >/dev/null 2>&1; then
        vmedia="$base${v%/}"; break 2
      fi
    done
  done

  # network ports
  for e in $(get "$sys/EthernetInterfaces" | members); do
    get "$e" | jq -r "$JQ_LIB"'select((.MACAddress // "") != "")
      | [(.Id | clean), (.MACAddress | ascii_downcase), (.LinkStatus | clean), (.SpeedMbps | clean), (.Description // .Name | clean)] | @tsv' >> "$work/nics.tsv" || true
  done
  # HPE: link state and speed per physical port, and ports EthernetInterfaces may not list
  if get "$sys/BaseNetworkAdapters" > "$work/bna.json" 2>/dev/null; then
    for e in $(members < "$work/bna.json"); do
      get "$e" | jq -r "$JQ_LIB"'. as $a | .PhysicalPorts // [] | to_entries[] | select((.value.MacAddress // "") != "")
        | [("\($a.Id)-\(.key + 1)"), (.value.MacAddress | ascii_downcase), (.value.LinkStatus | clean), (.value.SpeedMbps | clean), ($a.Name | clean)] | @tsv' >> "$work/hpe-nics.tsv" || true
    done
    if [ -s "$work/hpe-nics.tsv" ]; then
      # per MAC: keep the standard row, but take link and speed from the HPE row when it knows them
      awk -F'\t' -v OFS='\t' 'NR == FNR { h[$2] = $0; next }
        { if ($2 in h) { split(h[$2], x, "\t"); if ($3 == "-") $3 = x[3]; if ($4 == "-") $4 = x[4]; if ($5 == "-") $5 = x[5]; delete h[$2] } print }
        END { for (m in h) print h[m] }' "$work/hpe-nics.tsv" "$work/nics.tsv" > "$work/n2" && mv "$work/n2" "$work/nics.tsv"
    fi
  fi

  # disks: physical drives, and the volumes a RAID controller presents in their place
  for s in $(get "$sys/Storage" | members); do
    sj=$(get "$s") || continue
    c=$(jq -r "$JQ_LIB"'.Id | clean' <<<"$sj")
    for d in $(jq -r '.Drives[]?."@odata.id" // empty' <<<"$sj"); do
      get "$d" | jq -r --arg c "$c" "$JQ_LIB"'["drive", (.Id | clean), (.Model | clean), (.SerialNumber | clean), realwwn, (.CapacityBytes | gb),
        (.MediaType | clean), (.Protocol | clean), $c] | map(tostring) | @tsv' >> "$work/disks.tsv" || true
    done
    vols=$(jq -r '.Volumes."@odata.id" // empty' <<<"$sj")
    [ -n "$vols" ] || continue
    for v in $(get "$vols" | members); do
      # a RawDevice "volume" is a pass-through (non-RAID) drive listed a second time: the drive row is the truth
      get "$v" | jq -r --arg c "$c" "$JQ_LIB"'select((.VolumeType // "") != "RawDevice") | ["volume", (.Id | clean), (.Name | clean), "-", wwn, (.CapacityBytes | gb),
        "-", (.RAIDType // .VolumeType | clean), $c] | map(tostring) | @tsv' >> "$work/disks.tsv" || true
    done
  done
  # HPE Smart Array (iLO 5): not under Storage
  for c in $(get "$sys/SmartStorage/ArrayControllers" | members); do
    seen_hpe=yes
    for d in $(get "${c%/}/DiskDrives" | members); do
      get "$d" | jq -r "$JQ_LIB"'["drive", (.Location // .Id | clean), (.Model | clean), (.SerialNumber | clean), "-", (.CapacityGB | clean),
        (.MediaType | clean), (.InterfaceType | clean), "smart array"] | map(tostring) | @tsv' >> "$work/disks.tsv" || true
    done
    for d in $(get "${c%/}/LogicalDrives" | members); do
      get "$d" | jq -r "$JQ_LIB"'["volume", (.Id | clean), (.LogicalDriveName | clean), "-",
        (if (.VolumeUniqueIdentifier // "") == "" then "-" else "0x" + (.VolumeUniqueIdentifier | hex) end),
        (if .CapacityMiB == null then "-" else (.CapacityMiB * 1048576 / 1e9 | floor) end), "-", ("RAID" + (.Raid | clean)), "smart array"] | map(tostring) | @tsv' >> "$work/disks.tsv" || true
    done
  done
  [ -z "$seen_hpe" ] || vendor="${vendor} (Smart Array)"
  bmc_address="redfish+$scheme://$bmc_host$sys"
}

#---- IPMI ----------------------------------------------------------------------------------------
ipmi() { IPMI_PASSWORD="$BMC_PASS" ipmitool -I lanplus -H "${bmc_host%%:*}" -U "$BMC_USER" -E "$@" 2>"$work/ipmi.err"; }
ipmi_discover() {
  local fru
  command -v ipmitool >/dev/null || die "discover: IPMI needs ipmitool"
  fru=$(ipmi fru print 0) || die "discover: IPMI to $bmc_host failed: $(head -1 "$work/ipmi.err")"
  vendor=$(awk -F': *' '/Product Manufacturer/ {print $2; exit}' <<<"$fru"); vendor="${vendor:-unknown}"
  model="$vendor $(awk -F': *' '/Product Name/ {print $2; exit}' <<<"$fru")"
  serial=$(awk -F': *' '/Product Serial/ {print $2; exit}' <<<"$fru"); serial="${serial:--}"
  power=$(ipmi chassis power status | awk '{print $NF}' || echo unknown)
  bmc_hostname=""; vmedia=""
  bmc_address="ipmi://$bmc_host"
  # Dell publishes the host NIC MACs through an OEM command; nothing comparable is standard
  ipmi delloem mac list 2>/dev/null | awk 'tolower($2) ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/ {
      printf "NIC.%s\t%s\t%s\t-\tdelloem\n", $1, tolower($2), ($3 == "" ? "-" : $3) }' >> "$work/nics.tsv" || true
  say "ℹ IPMI: the BMC's own MAC is $(ipmi lan print 2>/dev/null | awk -F': *' '/^MAC Address/ {print tolower($2); exit}') (not a host NIC)"
  [ -s "$work/nics.tsv" ] || say "ℹ IPMI has no standard command for host NIC MACs (only Dell's OEM one). Use Redfish, the BIOS, or boot a live system and run: ip -br link"
  say "ℹ IPMI cannot list disks. Use Redfish, or on a live system: lsblk -dno NAME,SERIAL,WWN,SIZE,MODEL"
}

#---- ask the BMC ---------------------------------------------------------------------------------
if [ "$protocol" = auto ]; then
  # Some BMCs take more than 15 s to answer the first request after idling: one retry on a
  # timeout. An address that names a scheme (https://, redfish+...) or a port asked for Redfish,
  # so a failure there is reported, not hidden behind an IPMI attempt on another port.
  probe() { prc=0; curl -sS "${BMC_TLS[@]}" --max-time "${RF_PROBE_TIMEOUT:-30}" -o /dev/null "$base/redfish/v1/" 2>"$work/curl.err" || prc=$?; }
  probe; [ "$prc" != 28 ] || { say "ℹ $base is slow to answer - trying once more"; probe; }
  case "$prc" in 35|51|58|60|77) die "discover: $base: $(bmc_why)" ;; esac
  if [ "$prc" = 0 ]; then protocol=redfish
  elif [[ "$bmc" == *://* || "$bmc_host" == *:* ]]; then
    die "discover: no Redfish answer from $base: $(bmc_why) (for IPMI give ipmi://<host> or --protocol ipmi)"
  elif command -v ipmitool >/dev/null; then protocol=ipmi; say "ℹ no Redfish service at $base ($(bmc_why)) - trying IPMI"
  else die "discover: no Redfish service at $base ($(bmc_why)), and ipmitool is not installed"; fi
fi
case "$protocol" in
  redfish) redfish_discover ;;
  ipmi) ipmi_discover ;;
  *) die "discover: --protocol must be auto, redfish or ipmi" ;;
esac

source_desc="$bmc_host ($protocol, $vendor)"
if [ "${power,,}" != on ]; then
  say "ℹ The machine is powered off: link state and speed are what the BMC sees on standby power or"
  say "  remembers, not what the operating system will see."
  [ -s "$work/disks.tsv" ] || [ "$protocol" != redfish ] || say "ℹ No drives listed. Some BMCs (HPE iLO) only know the drives after the server has been through POST since the BMC last restarted: power it on once, or use make discover-live."
fi
# shellcheck source=discover-common.sh
. "$here/discover-common.sh"
