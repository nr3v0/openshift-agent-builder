#!/usr/bin/env bash
#
# redfish.sh <BMnn|hostname> <status|on|off|restart|boot-cd|media-status|insert <url>|eject>
#
# Talks Redfish to the node's BMC at BMnn_BMC_ADDRESS (the same value a two-node-with-fencing
# cluster uses as its fencing endpoint) with BMC_USER / BMC_PASS from secrets.env. The credentials
# go to curl on stdin (-K -), never on the command line. TLS is not verified: BMCs ship with
# self-signed certificates.
#
# There are no vendor branches. What differs between vendors is where things live, and that is
# data in the env file:
#                    system (in BMnn_BMC_ADDRESS)     virtual CD (BMnn_VMEDIA)
#   Dell iDRAC9      Systems/System.Embedded.1        Managers/iDRAC.Embedded.1/VirtualMedia/CD
#   HPE iLO 5        Systems/1                        Managers/1/VirtualMedia/2
# BMnn_VMEDIA defaults to <bmc>/redfish/v1/Managers/1/VirtualMedia/Cd. Find yours with
#   curl -sku USER https://<bmc>/redfish/v1/Managers   and follow VirtualMedia.
# BOOT_MODE (UEFI|Legacy) is sent with boot-cd only when set; some BMCs reject the property.
#
#   status   GET  <system> -> PowerState
#   on       POST ComputerSystem.Reset {"ResetType":"On"}
#   off      POST ComputerSystem.Reset {"ResetType":"ForceOff"}
#   restart  POST ComputerSystem.Reset {"ResetType":"ForceRestart"}
#   boot-cd  PATCH <system> Boot override Cd/Once (+ BootSourceOverrideMode only if BOOT_MODE is set)
#   media-status  GET  <vmedia> -> Inserted + Image   (<vmedia> = BMnn_VMEDIA, the BMC's virtual CD)
#   insert <url>  POST VirtualMedia.InsertMedia {"Image": url}. The BMC streams the http(s) ISO itself.
#                 Waits up to MEDIA_TIMEOUT (default 1800 s).
#   eject         POST VirtualMedia.EjectMedia
#   inventory     model, serial, power, health, CPU/memory, NIC MACs + links, drives (read-only)
#   cpus          each CPU socket: model, cores/threads, rated and max speed, microcode, health (read-only)
#   memory        each populated DIMM: slot, size, type, rated and operating speed, part (read-only)

set -o errexit -o nounset -o pipefail

usage="usage: redfish.sh <BMnn|hostname> <status|on|off|restart|boot-cd|media-status|insert <url>|eject|inventory|cpus|memory>"
node="${1:?$usage}"
action="${2:?$usage}"
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
load_secrets
: "${BMC_USER:?BMC_USER not set (${SECRETS_FILE:-secrets.env})}" "${BMC_PASS:?BMC_PASS not set (${SECRETS_FILE:-secrets.env})}"

id=$(resolve_host "$node")
a="${id}_BMC_ADDRESS"; url="${!a:?${a} not set}"
# every form install-config accepts: redfish+https://, redfish-virtualmedia+https://, and the bare
# redfish://, redfish-virtualmedia://, idrac-virtualmedia://, ilo5-virtualmedia:// (https implied)
case "$url" in
  *+http://*|*+https://*) url="${url#*+}" ;;
  http://*|https://*) ;;
  *://*) url="https://${url#*://}" ;;
  *) echo "redfish: ${a}=$url is not a URL" >&2; exit 1 ;;
esac
v="${id}_VMEDIA"; vmedia="${!v:-${url%/Systems/*}/Managers/1/VirtualMedia/Cd}"

rf() { # rf <method> <url> [json]   (RF_TIMEOUT overrides the 90 s limit)
  local m="$1" u="$2" d="${3:-}"
  curl_user | \
    curl -sSk -K - -X "$m" --max-time "${RF_TIMEOUT:-90}" -H 'Content-Type: application/json' \
      ${d:+--data "$d"} -w '\n%{http_code}' "$u"
}

check() { # check <response-with-trailing-code>
  local code body; code=$(tail -n1 <<<"$1"); body=$(sed '$d' <<<"$1")
  case "$code" in 2??) [ -n "$body" ] && echo "$body"; return 0 ;; esac
  echo "redfish: HTTP $code from $url: $body" >&2; return 1
}

reset() { check "$(rf POST "$url/Actions/ComputerSystem.Reset" "{\"ResetType\":\"$1\"}")" >/dev/null && echo "$node: $1 accepted"; }

case "$action" in
  status)  out=$(check "$(rf GET "$url")"); printf '%-8s %s\n' "$node" "$(jq -r '.PowerState // "unknown"' <<<"$out")" ;;
  on)      reset On ;;
  off)     reset ForceOff ;;
  restart) reset ForceRestart ;;
  boot-cd) mode="${BOOT_MODE:-}"; [[ -z "$mode" || "$mode" =~ ^(UEFI|Legacy)$ ]] || { echo "redfish: BOOT_MODE must be empty, UEFI or Legacy, not $mode" >&2; exit 1; }
           body=$(jq -cn --arg m "$mode" '{Boot:({BootSourceOverrideEnabled:"Once",BootSourceOverrideTarget:"Cd"} + (if $m == "" then {} else {BootSourceOverrideMode:$m} end))}')
           check "$(rf PATCH "$url" "$body")" >/dev/null
           echo "$node: one-time ${mode:+$mode }boot from CD set" ;;
  media-status)
           out=$(check "$(rf GET "$vmedia")")
           printf '%-8s inserted=%s image=%s\n' "$node" "$(jq -r '.Inserted' <<<"$out")" "$(jq -r '.Image // ""' <<<"$out")" ;;
  insert)  img="${3:?$usage}"
           [[ "$img" =~ ^https?:// ]] || { echo "redfish: insert needs an http(s) URL" >&2; exit 1; }
           echo "$node: inserting $img"
           check "$(RF_TIMEOUT="${MEDIA_TIMEOUT:-1800}" rf POST "$vmedia/Actions/VirtualMedia.InsertMedia" "$(jq -cn --arg i "$img" '{Image:$i,Inserted:true,WriteProtected:true}')")" >/dev/null
           echo "$node: virtual CD attached" ;;
  eject)   check "$(RF_TIMEOUT=300 rf POST "$vmedia/Actions/VirtualMedia.EjectMedia" '{}')" >/dev/null
           echo "$node: virtual CD ejected" ;;
  inventory)
           base="${url%%/redfish/*}"
           out=$(check "$(rf GET "$url")")
           jq -r --arg n "$node" '"== \($n): \(.Manufacturer // "" | gsub("^ +| +$";"")) \(.Model // "" | gsub("^ +| +$";"")) sku=\(.SKU) serial=\(.SerialNumber) bios=\(.BiosVersion) power=\(.PowerState) health=\(.Status.HealthRollup)\n   cpu: \(.ProcessorSummary.Count) x \(.ProcessorSummary.Model)  mem: \(.MemorySummary.TotalSystemMemoryGiB) GiB"' <<<"$out"
           for e in $(check "$(rf GET "$url/EthernetInterfaces")" | jq -r '.Members[]."@odata.id"'); do
             check "$(rf GET "$base$e")" | jq -r '"   nic  \(.Id)\t\(.MACAddress | ascii_downcase)\tlink=\(.LinkStatus // "n/a")"'
           done
           for st in $(check "$(rf GET "$url/Storage")" | jq -r '.Members[]."@odata.id"'); do
             for d in $(check "$(rf GET "$base$st")" | jq -r '.Drives[]?."@odata.id"'); do
               check "$(rf GET "$base$d")" | jq -r '"   disk \(.Id)\t\(.Model)\tserial=\(.SerialNumber)\t\((.CapacityBytes // 0) / 1e9 | floor) GB \(.MediaType)"'
             done
           done ;;
  cpus)
           base="${url%%/redfish/*}"
           echo "== $node (socket, model, cores/threads, rated MHz, max MHz, microcode, health)"
           for c in $(check "$(rf GET "$url/Processors")" | jq -r '.Members[]."@odata.id"'); do
             check "$(rf GET "$base$c")" | jq -r 'select((.ProcessorType // "CPU") == "CPU" and (.Status.State // "Enabled") != "Absent") |
               "   \(.Socket // .Id)\t\(.Model // "?" | gsub("^ +| +$";""))\t\(.TotalCores // "?")C/\(.TotalThreads // "?")T\trated=\(.OperatingSpeedMHz // .Oem.Hpe.RatedSpeedMHz // "?")\tmax=\(.MaxSpeedMHz // "?")\tucode=\(.ProcessorId.MicrocodeInfo // "?")\t\(.Status.Health // "")"'
           done ;;
  memory)  # MaxSpeedMHz/AllowedSpeedsMHz = the DIMM's rating; OperatingSpeedMhz = what it runs at now
           base="${url%%/redfish/*}"
           echo "== $node (slot, size, type, rated MT/s, operating MT/s, ranks, vendor, part)"
           for m in $(check "$(rf GET "$url/Memory")" | jq -r '.Members[]."@odata.id"'); do
             check "$(rf GET "$base$m")" | jq -r 'select((.CapacityMiB // 0) > 0 and (.Status.State // "Enabled") != "Absent") |
               "   \(.DeviceLocator // .Id)\t\((.CapacityMiB / 1024) | floor) GiB\t\(.MemoryDeviceType // "?")\trated=\(.MaxSpeedMHz // (.AllowedSpeedsMHz // [] | max) // "?")\top=\(.OperatingSpeedMhz // "?")\tranks=\(.RankCount // "?")\t\(.Manufacturer // "?" | gsub("^ +| +$";""))\t\(.PartNumber // "?" | gsub("^ +| +$";""))\t\(.Status.Health // "")"'
           done ;;
  *) echo "redfish: unknown action $action" >&2; exit 1 ;;
esac
