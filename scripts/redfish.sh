#!/usr/bin/env bash
#
# redfish.sh <BMnn|hostname> <status|on|off|restart|boot-cd|media-status|insert <url>|eject|boot-iso <url>|cpus|memory>
#
# Talks Redfish to the node's BMC at BMnn_BMC_ADDRESS (the same value a two-node-with-fencing
# cluster uses as its fencing endpoint) with BMC_USER / BMC_PASS from secrets.env. The credentials
# go to curl on stdin (-K -), never on the command line.
#
# The BMC's certificate is verified unless BMC_CERT_VERIFICATION=Disabled (the same setting the
# fencing credentials get). BMCs ship self-signed: either set Disabled, or give the signing CA in
# BMC_CA_FILE. An http:// address works and is warned about: the password then travels in clear.
#
# There are no vendor branches. What differs between vendors is where things live, and that is
# data in the env file:
#                    system (in BMnn_BMC_ADDRESS)     virtual CD (BMnn_VMEDIA)
#   Dell iDRAC9      Systems/System.Embedded.1        Managers/iDRAC.Embedded.1/VirtualMedia/CD
#   HPE iLO 5        Systems/1                        Managers/1/VirtualMedia/2
# `make discover NODE=<name>` prints both for the machine it asks.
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
#   boot-iso <url>  eject what is attached, insert, boot-cd, then restart (if on) or power on
#   cpus          each CPU socket: model, cores/threads, rated and max speed, microcode, health (read-only)
#   memory        each populated DIMM: slot, size, type, rated and operating speed, part (read-only)
# NICs and drives: `make inventory` (discover.sh --list), which knows the vendor-specific places.

set -o errexit -o nounset -o pipefail

usage="usage: redfish.sh <BMnn|hostname> <status|on|off|restart|boot-cd|media-status|insert <url>|eject|boot-iso <url>|cpus|memory>"
node="${1:?$usage}"
action="${2:?$usage}"
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh disable=SC2034
. "$here/lib.sh"
load_secrets
: "${BMC_USER:?BMC_USER not set (${SECRETS_FILE:-secrets.env})}" "${BMC_PASS:?BMC_PASS not set (${SECRETS_FILE:-secrets.env})}"

id=$(resolve_host "$node")
a="${id}_BMC_ADDRESS"; bmc_split "${!a:?${a} not set}"
[ "$BMC_PROTO" = redfish ] || die "redfish: ${a} is an IPMI address; these actions need Redfish"
[ -n "$BMC_PATH" ] || die "redfish: ${a} must include the system path (.../redfish/v1/Systems/<id>); make discover NODE=$node prints it"
base="$BMC_BASE"; url="$BMC_BASE${BMC_PATH%/}"
bmc_tls
err=$(mktemp); trap 'rm -f "$err"' EXIT
export BMC_CURL_ERR="$err"   # read by bmc_curl

vmedia() { # the virtual CD resource; no vendor default is guessed
  local v="${id}_VMEDIA"
  [ -n "${!v:-}" ] || die "redfish: ${v} is not set (the BMC's virtual CD resource; make discover NODE=$node prints it)"
  echo "${!v%/}"
}

rf() { BMC_TIMEOUT="${RF_TIMEOUT:-90}" bmc_curl "$@"; }   # rf <method> <url> [json]

check() { # check <response-with-trailing-code>
  local code body; code=$(tail -n1 <<<"$1"); body=$(sed '$d' <<<"$1")
  case "$code" in
    2??) [ -n "$body" ] && echo "$body"; return 0 ;;
    000) echo "redfish: no answer from $base: $(bmc_why)" >&2; return 1 ;;
  esac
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
           vm=$(vmedia); out=$(check "$(rf GET "$vm")")
           printf '%-8s inserted=%s image=%s\n' "$node" "$(jq -r '.Inserted' <<<"$out")" "$(jq -r '.Image // ""' <<<"$out")" ;;
  insert)  img="${3:?$usage}"
           [[ "$img" =~ ^https?:// ]] || { echo "redfish: insert needs an http(s) URL" >&2; exit 1; }
           vm=$(vmedia); echo "$node: inserting $img"
           check "$(RF_TIMEOUT="${MEDIA_TIMEOUT:-1800}" rf POST "$vm/Actions/VirtualMedia.InsertMedia" "$(jq -cn --arg i "$img" '{Image:$i,Inserted:true,WriteProtected:true}')")" >/dev/null
           echo "$node: virtual CD attached" ;;
  eject)   vm=$(vmedia); check "$(RF_TIMEOUT=300 rf POST "$vm/Actions/VirtualMedia.EjectMedia" '{}')" >/dev/null
           echo "$node: virtual CD ejected" ;;
  boot-iso)
           img="${3:?$usage}"
           # a BMC refuses InsertMedia while an image is attached, often without saying so; the
           # host then boots the old ISO
           if "$0" "$node" media-status | grep -q 'inserted=true'; then "$0" "$node" eject; fi
           "$0" "$node" insert "$img"
           "$0" "$node" boot-cd
           if "$0" "$node" status | grep -qw On; then "$0" "$node" restart; else "$0" "$node" on; fi ;;
  cpus)
           echo "== $node (socket, model, cores/threads, rated MHz, max MHz, microcode, health)"
           for c in $(check "$(rf GET "$url/Processors")" | jq -r '.Members[]."@odata.id"'); do
             check "$(rf GET "$base$c")" | jq -r 'select((.ProcessorType // "CPU") == "CPU" and (.Status.State // "Enabled") != "Absent") |
               "   \(.Socket // .Id)\t\(.Model // "?" | gsub("^ +| +$";""))\t\(.TotalCores // "?")C/\(.TotalThreads // "?")T\trated=\(.OperatingSpeedMHz // .Oem.Hpe.RatedSpeedMHz // "?")\tmax=\(.MaxSpeedMHz // "?")\tucode=\(.ProcessorId.MicrocodeInfo // "?")\t\(.Status.Health // "")"'
           done ;;
  memory)  # MaxSpeedMHz/AllowedSpeedsMHz = the DIMM's rating; OperatingSpeedMhz = what it runs at now
           echo "== $node (slot, size, type, rated MT/s, operating MT/s, ranks, vendor, part)"
           for m in $(check "$(rf GET "$url/Memory")" | jq -r '.Members[]."@odata.id"'); do
             check "$(rf GET "$base$m")" | jq -r 'select((.CapacityMiB // 0) > 0 and (.Status.State // "Enabled") != "Absent") |
               "   \(.DeviceLocator // .Id)\t\((.CapacityMiB / 1024) | floor) GiB\t\(.MemoryDeviceType // "?")\trated=\(.MaxSpeedMHz // (.AllowedSpeedsMHz // [] | max) // "?")\top=\(.OperatingSpeedMhz // "?")\tranks=\(.RankCount // "?")\t\(.Manufacturer // "?" | gsub("^ +| +$";""))\t\(.PartNumber // "?" | gsub("^ +| +$";""))\t\(.Status.Health // "")"'
           done ;;
  *) echo "redfish: unknown action $action" >&2; exit 1 ;;
esac
