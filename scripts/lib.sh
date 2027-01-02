#!/usr/bin/env bash
# lib.sh - helpers shared by the scripts. Source it; do not run it.
# shellcheck disable=SC2034  # variables set here are read by the scripts that source this file
#
# Hosts are described by BMnn_* variables in the environment (BM01..BM32), exported by the
# Makefile from the env file. A slot exists when BMnn_HOSTNAME is set.

die() { echo "❗$*" >&2; exit 1; }
say() { echo "$*" >&2; }

LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT="${ROOT:-$(cd "$LIB_DIR/.." && pwd)}"

# Tool defaults come from defaults.mk (NAME ?= value), the file the Makefile includes, so a script
# run by hand behaves like the make target. A value already in the environment wins.
while IFS= read -r _l; do
  if [[ "$_l" =~ ^([A-Z][A-Z0-9_]*)[[:space:]]*\?=[[:space:]]*(.*)$ ]]; then
    [ -n "${!BASH_REMATCH[1]:-}" ] || export "${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"
  fi
done < "$ROOT/defaults.mk"
unset _l

# ask <prompt> [default] - answer on stdout; the default on an empty answer or at end of input
ask() {
  local a=""
  printf '%s%s: ' "$1" "${2:+ [$2]}" >&2
  IFS= read -r a || true
  [ -t 0 ] || echo >&2
  printf '%s' "${a:-${2:-}}"
}

# host_ids - print every BMnn slot that has a hostname
host_ids() {
  local i v
  for i in $(seq -f %02g 1 "$MAX_HOSTS"); do
    v="BM${i}_HOSTNAME"
    if [ -n "${!v:-}" ]; then echo "BM${i}"; fi
  done
}

# free_host_id - the first BMnn slot without a hostname, empty when all are taken
free_host_id() {
  local i v
  for i in $(seq -f %02g 1 "$MAX_HOSTS"); do
    v="BM${i}_HOSTNAME"
    if [ -z "${!v:-}" ]; then echo "BM${i}"; return 0; fi
  done
}

# valid_host_id BMnn - true for BM01 .. BM<MAX_HOSTS>
valid_host_id() { [[ "$1" =~ ^BM([0-9]{2})$ ]] && [ "$((10#${BASH_REMATCH[1]}))" -ge 1 ] && [ "$((10#${BASH_REMATCH[1]}))" -le "$MAX_HOSTS" ]; }

# hv BM01 IP - value of BM01_IP, empty if unset
hv() { local v="${1}_${2}"; printf '%s' "${!v:-}"; }

host_role()   { local r; r=$(hv "$1" ROLE); echo "${r:-master}"; }
host_layout() { local l; l=$(hv "$1" NET_LAYOUT); echo "${l:-${NET_LAYOUT:-}}"; }

# Per-host network values: BMnn_VLAN, BMnn_PREFIX, BMnn_GATEWAY and BMnn_NAMESERVERS replace the
# cluster-wide MACHINE_VLAN, MACHINE_PREFIX, GATEWAY and NAMESERVERS for one host, so nodes can sit
# in different networks (one VLAN and subnet per site or zone). Unset, the cluster-wide value holds.
host_vlan()        { local v; v=$(hv "$1" VLAN);        echo "${v:-${MACHINE_VLAN:-}}"; }
host_prefix()      { local v; v=$(hv "$1" PREFIX);      echo "${v:-${MACHINE_PREFIX:-}}"; }
host_gateway()     { local v; v=$(hv "$1" GATEWAY);     echo "${v:-${GATEWAY:-}}"; }
host_nameservers() { local v; v=$(hv "$1" NAMESERVERS); echo "${v:-${NAMESERVERS:-}}"; }

# ip_in_cidr <ipv4> <cidr> - true when the address is inside the network
ip_in_cidr() {
  local a b c d n ip net mask
  IFS=. read -r a b c d <<<"$1"; ip=$(( (a << 24) | (b << 16) | (c << 8) | d ))
  n=${2#*/}; IFS=. read -r a b c d <<<"${2%/*}"; net=$(( (a << 24) | (b << 16) | (c << 8) | d ))
  mask=$(( n == 0 ? 0 : (0xffffffff << (32 - n)) & 0xffffffff ))
  [ $(( ip & mask )) -eq $(( net & mask )) ]
}
# user_lb - true when the cluster is installed behind a load balancer you run (LOAD_BALANCER=UserManaged)
user_lb() {
  case "${LOAD_BALANCER:-ClusterManaged}" in
    UserManaged) return 0 ;; ClusterManaged) return 1 ;;
    *) die "LOAD_BALANCER must be ClusterManaged or UserManaged, not ${LOAD_BALANCER}" ;;
  esac
}

# host_fqdn BM01 - the node's full name: BMnn_HOSTNAME when it already has a domain, otherwise
# <hostname>.<NODE_DOMAIN>, which defaults to the cluster domain
host_fqdn() {
  local h; h=$(hv "$1" HOSTNAME)
  case "$h" in *.*) echo "$h" ;; *) echo "$h.${NODE_DOMAIN:-${CLUSTER_NAME:-}.${BASE_DOMAIN:-}}" ;; esac
}
# host_short BM01 - the hostname without a domain
host_short() { local h; h=$(hv "$1" HOSTNAME); echo "${h%%.*}"; }
# host_addr BM01 - what to ssh to: the static address, or the full name for a DHCP host
host_addr() { local a; a=$(hv "$1" IP); echo "${a:-$(host_fqdn "$1")}"; }

# ids_with_role master|arbiter|worker
ids_with_role() {
  local id
  for id in $(host_ids); do
    if [ "$(host_role "$id")" = "$1" ]; then echo "$id"; fi
  done
}

count_role() { ids_with_role "$1" | wc -l; }

# roles_present - the distinct roles in use, in a fixed order
roles_present() {
  local r
  for r in master arbiter worker; do
    if [ "$(count_role "$r")" -gt 0 ]; then echo "$r"; fi
  done
}

# resolve_host <BMnn|hostname> - print the BMnn id, or fail
resolve_host() {
  local id
  for id in $(host_ids); do
    if [ "$id" = "$1" ] || [ "$(hv "$id" HOSTNAME)" = "$1" ]; then echo "$id"; return 0; fi
  done
  die "no BMnn block with HOSTNAME=$1 (have: $(for id in $(host_ids); do hv "$id" HOSTNAME; echo -n ' '; done))"
}

# load_secrets - read KEY=VALUE lines from SECRETS_FILE into the environment without evaluating
# them, so a password may contain $, #, quotes or spaces. Values already in the environment win.
load_secrets() {
  local f="${SECRETS_FILE:-secrets.env}" line key val
  [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ "$val" == \"*\" && ${#val} -ge 2 ]] || [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then val="${val:1:-1}"; fi
    if [ -z "${!key:-}" ]; then export "$key=$val"; fi
  done < "$f"
}

# curl_user - a curl config line with the BMC credentials, for `curl -K -`. In a quoted curl config
# value only backslash and double quote are special; both are escaped so any password survives.
curl_user() {
  local c="${BMC_USER}:${BMC_PASS}"
  c="${c//\\/\\\\}"; c="${c//\"/\\\"}"
  printf 'user = "%s"\n' "$c"
}

#---- ssh to a node ---------------------------------------------------------------------------------
# node_ssh <address> [command] - as core, with SSH_PRIVATE_KEY_FILE when set.
#
# Host keys: a node has one key while it runs the agent or discovery ISO and another once it is
# installed, so nothing can be pinned before the install is done. From then on it can:
#   - while <ocp>/known_hosts does not exist, host keys are not checked;
#   - `make wait` creates it after install-complete (`make ssh-pin` does so by hand). From then on
#     each node's key is recorded at the first connection and a different key later is refused.
# The file lives in ocp/, which is moved aside when a new ISO is built, so a reinstall starts clean.
known_hosts_file() { echo "${SSH_KNOWN_HOSTS:-${OCP_DIR:-$ROOT/ocp}/known_hosts}"; }
node_ssh() {
  local a="$1" kh; shift
  local o=(-o LogLevel=ERROR -o ConnectTimeout=10
           -o ServerAliveInterval=15 -o ServerAliveCountMax=3)   # a dead connection ends after 45 s instead of hanging
  kh=$(known_hosts_file)
  if [ -f "$kh" ]; then o+=(-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$kh")
  else o+=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null); fi
  [ -z "${SSH_PRIVATE_KEY_FILE:-}" ] || o+=(-i "$SSH_PRIVATE_KEY_FILE")
  # NODE_SSH_OPTS: extra ssh options, split on spaces. The one that matters: when the path to the
  # nodes drops full-size packets (an MTU mismatch), the default post-quantum key exchange does not
  # fit in one packet and every login hangs. A small one gets through:
  #   NODE_SSH_OPTS="-o KexAlgorithms=curve25519-sha256 -o HostKeyAlgorithms=ssh-ed25519"
  local x=(); read -r -a x <<< "${NODE_SSH_OPTS:-}"
  ssh "${o[@]}" "${x[@]}" "core@$a" "$@"
}
# ssh_pin [BMnn] - start checking host keys (create the file), or forget one node's key so that
# its next connection records a new one (a node that was reinstalled or replaced)
ssh_pin() {
  local kh; kh=$(known_hosts_file)
  mkdir -p "$(dirname "$kh")"; [ -f "$kh" ] || { : > "$kh"; chmod 600 "$kh"; }
  if [ -n "${1:-}" ]; then
    ssh-keygen -q -R "$(host_addr "$1")" -f "$kh" >/dev/null 2>&1 || true; rm -f "$kh.old"
    say "✓ $(hv "$1" HOSTNAME): host key forgotten; the next connection records the current one"
  else
    say "✓ node host keys are checked from now on ($kh: $(grep -c . "$kh" || true) recorded; each node's key is recorded at its first connection)"
  fi
}

# ceph_settled [timeout s] - on a cluster that runs Ceph (a CephCluster in openshift-storage), wait
# until Ceph reports no placement-group, OSD, object or monitor problem in a health check taken after
# this call started, so a node is not drained while the only up-to-date copy of some data is on it.
# Two-node ODF has no PodDisruptionBudgets to stop that, and the drain then deadlocks (placement
# groups down, RBD volumes that cannot unmap). Returns 0 at once when there is no CephCluster.
CEPH_PROBLEMS='^(PG_|OSD_|OBJECT_|MON_DOWN|SLOW_OPS)'
ceph_problems() { # prints what is wrong, nothing when settled; "stale" when there is no check newer than $1
  oc --request-timeout=15s get cephcluster -n openshift-storage -o json 2>/dev/null |
    SINCE="$1" P="$CEPH_PROBLEMS" jq -r '.items[0].status.ceph as $c
      | if $c == null then "no status"
        elif ($c.lastChecked // "") <= env.SINCE then "stale"
        else ([if ($c.health // "") == "HEALTH_ERR" then "HEALTH_ERR" else empty end]
              + [($c.details // {}) | keys[] | select(test(env.P))]) | join(" ") end'
}
ceph_settled() {
  local timeout="${1:-1800}" since end p=""
  [ -n "$(oc --request-timeout=15s get cephcluster -n openshift-storage -o name 2>/dev/null)" ] || return 0
  # "after this call started" by the cluster's own clock: the check that is current now does not count
  since=$(oc --request-timeout=15s get cephcluster -n openshift-storage -o jsonpath='{.items[0].status.ceph.lastChecked}' 2>/dev/null)
  end=$(( $(date +%s) + timeout ))
  while [ "$(date +%s)" -lt "$end" ]; do
    p=$(ceph_problems "$since")
    [ -z "$p" ] && return 0
    sleep 20
  done
  say "❗Ceph is not settled after ${timeout}s: ${p:-no answer}"
  return 1
}

#---- BMC transport ---------------------------------------------------------------------------------
# bmc_split <address> - split any address form the installer accepts (redfish+https://host/path,
# idrac-virtualmedia://host/path, https://host, ipmi://host, or a bare host) into
#   BMC_PROTO (redfish|ipmi)  BMC_BASE (scheme://host[:port])  BMC_HOSTPORT  BMC_PATH (may be empty)
bmc_split() {
  local a="$1" scheme=https rest
  BMC_PROTO=redfish
  case "$a" in
    ipmi://*) BMC_PROTO=ipmi; rest="${a#ipmi://}" ;;
    *+http://*|http://*) scheme=http; rest="${a#*://}" ;;
    *://*) rest="${a#*://}" ;;
    *) rest="$a" ;;
  esac
  BMC_HOSTPORT="${rest%%/*}"; BMC_PATH=""
  case "$rest" in */*) BMC_PATH="/${rest#*/}" ;; esac
  [ -n "$BMC_HOSTPORT" ] || die "'$a' is not a BMC address"
  BMC_BASE="$scheme://$BMC_HOSTPORT"
  if [ "$scheme" = http ] && [ "$BMC_PROTO" = redfish ] && [ -z "${_bmc_http_warned:-}" ]; then
    say "⚠ $BMC_HOSTPORT is addressed over http: the BMC user and password cross the network in clear text"
    _bmc_http_warned=1
  fi
}

# bmc_verify - BMC_CERT_VERIFICATION as true or false. The installer's fencing field wants
# Enabled/Disabled; render-install-config.sh maps to that. Enabled/Disabled are still read here,
# so an env file written before the change keeps working.
bmc_verify() {
  case "${BMC_CERT_VERIFICATION:-true}" in
    true|True|TRUE|Enabled) echo true ;;
    false|False|FALSE|Disabled) echo false ;;
    *) die "BMC_CERT_VERIFICATION must be true or false, not ${BMC_CERT_VERIFICATION}" ;;
  esac
}

# bmc_tls - curl options for the BMC's certificate, into the array BMC_TLS.
#   BMC_CERT_VERIFICATION=true   verify it (against BMC_CA_FILE when set, else the system CAs)
#   BMC_CERT_VERIFICATION=false  accept any certificate (self-signed BMCs)
bmc_tls() {
  local v; v=$(bmc_verify) || exit 1
  BMC_TLS=()
  if [ "$v" = false ]; then BMC_TLS=(-k)
  elif [ -n "${BMC_CA_FILE:-}" ]; then
    [ -r "$BMC_CA_FILE" ] || die "BMC_CA_FILE $BMC_CA_FILE is not readable"
    BMC_TLS=(--cacert "$BMC_CA_FILE")
  fi
}
BMC_TLS_HINT="the BMC's certificate was not accepted: set BMC_CA_FILE to the CA that signed it, or BMC_CERT_VERIFICATION=false for a self-signed BMC"

# bmc_why - one line saying why the last bmc_curl got no answer (curl's message, and for a
# certificate problem what to do about it)
bmc_why() {
  local m="" c=""
  [ -z "${BMC_CURL_ERR:-}" ] || m=$(head -1 "$BMC_CURL_ERR" 2>/dev/null)
  c=$(sed -n 's/^curl: (\([0-9]*\)).*/\1/p' <<<"$m")
  case "$c" in 35|51|58|60|77) m="$m. $BMC_TLS_HINT" ;; esac
  echo "${m:-no reason given}"
}

# bmc_curl <method> <url> [json] - one authenticated Redfish request. Prints the body, then the
# HTTP code on a last line ("000" when there was no answer: bmc_why then says why, from the file
# BMC_CURL_ERR names). BMC_TIMEOUT overrides the 90 s limit. Never fails: callers read the code.
bmc_curl() {
  local m="$1" u="$2" d="${3:-}" out
  [ -n "${BMC_TLS+x}" ] || bmc_tls
  out=$(curl_user | curl -sS "${BMC_TLS[@]}" -K - -X "$m" --max-time "${BMC_TIMEOUT:-90}" \
    -H 'Content-Type: application/json' -H 'Accept: application/json' ${d:+--data "$d"} -w '\n%{http_code}' "$u" \
    2>"${BMC_CURL_ERR:-/dev/null}") || true
  [ -n "$out" ] || out=$'\n000'
  printf '%s\n' "$out"
}

#---- waiting on the cluster ------------------------------------------------------------------------
# wait_for <seconds> <description> <command...> - poll every 10 s until the command succeeds
wait_for() {
  local limit="$1" what="$2" t=0; shift 2
  echo "waiting for $what"
  until "$@" >/dev/null 2>&1; do
    t=$((t + 10)); [ "$t" -le "$limit" ] || die "timeout after ${limit}s waiting for $what"
    sleep 10
  done
}
# wait_crd <name> [seconds] - `oc wait` fails outright on a CRD that does not exist yet
crd_ready() { oc wait --for condition=established --timeout=5s "crd/$1"; }
wait_crd() { wait_for "${2:-900}" "CRD $1" crd_ready "$1"; }
# apply_retry <-f file | -k dir> - an operator's webhook lags its CRD: retry instead of sleeping
apply_retry() {
  local t=0
  until oc apply "$@"; do
    t=$((t + 15)); [ "$t" -le 600 ] || die "giving up on: oc apply $*"
    echo "retrying in 15s"; sleep 15
  done
}
# default_sc - name of the default StorageClass, empty when there is none
default_sc() { oc get sc -o json | jq -r '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true") | .metadata.name][0] // ""'; }
# sc_access_mode <storageclass> - ReadWriteMany for the shared-filesystem provisioners, else ReadWriteOnce
sc_access_mode() {
  case "$(oc get sc "$1" -o jsonpath='{.provisioner}')" in *cephfs*|nfs.csi.k8s.io) echo ReadWriteMany ;; *) echo ReadWriteOnce ;; esac
}

#---- yq fragments ----------------------------------------------------------------------------------
# a space-separated string -> a YAML list
YQ_LIST='split(" ") | map(select(. != ""))'
# tso_sg_off <file> <yq path to the interfaces list> - turn TCP segmentation offload and
# scatter-gather off on the ethernet interfaces named in NIC_TSO_SG_OFF (docs/NETWORK-LAYOUTS.md)
tso_sg_off() {
  N="${NIC_TSO_SG_OFF:-}" yq -i "($2[] | select(.type == \"ethernet\" and ([.name] - (strenv(N) | $YQ_LIST) | length == 0)) | .ethtool.feature) = {\"tx-tcp-segmentation\": false, \"tx-tcp6-segmentation\": false, \"tx-scatter-gather\": false}" "$1"
}

#---- coreos-installer ------------------------------------------------------------------------------
# coreos_installer <args...> - from PATH, or its container image with podman. Give absolute paths;
# with podman every directory in the array CI_DIRS is mounted at its own path, so they mean the same
# in both cases. SELinux labels are left alone (label=disable): relabelling ocp/ would be a side effect.
coreos_installer() {
  if command -v coreos-installer >/dev/null; then coreos-installer "$@"; return; fi
  command -v podman >/dev/null || die "needs coreos-installer or podman"
  local d m=()
  for d in "${CI_DIRS[@]}"; do m+=(-v "$d:$d"); done
  podman run --rm --network=none --security-opt label=disable "${m[@]}" \
    "${COREOS_INSTALLER_IMAGE:-quay.io/coreos/coreos-installer:release}" "$@"
}

#---- publishing an ISO -----------------------------------------------------------------------------
# url_size <url> - the Content-Length the URL answers a HEAD with (after redirects), or empty.
# Parsed from the headers: curl's %header{} needs 7.84, and RHEL 9 ships 7.76.
url_size() { curl -skIL -m 20 "$1" 2>/dev/null | tr -d '\r' | awk -F': *' 'tolower($1) == "content-length" { v = $2 } END { print v }'; }

# publish_iso <file> <directory> <name> [url] - copy to .part and rename, so a BMC is never handed
# a half-written file; with a URL, check that it serves the same number of bytes.
# The agent ISO carries the pull secret: publish it where only the BMCs can fetch it, and remove it
# when the install is done (make unpublish-iso).
publish_iso() {
  local f="$1" dir="$2" name="$3" url="${4:-}" want got
  [ -r "$f" ] || die "no ISO at $f"
  [ -n "$dir" ] && [ -d "$dir" ] || die "ISO_PUBLISH_DIR '$dir' is not a directory"
  cp "$f" "$dir/$name.part" && mv -f "$dir/$name.part" "$dir/$name"
  say "✓ published $dir/$name"
  [ -n "$url" ] || return 0
  want=$(stat -c %s "$f"); got=$(url_size "$url")
  [ "$got" = "$want" ] || die "$url serves '$got' bytes, want $want"
  say "✓ $url serves $got bytes"
}

#---- balance-slb -----------------------------------------------------------------------------------
# Runs on a node as root: `bash -c "$SLB_VERIFY" slb-verify [expected MTU]`. Proves the node is on
# the balance-slb state: br-phy exists, every bond member is a real NIC (OVS invents an internal
# port for a name that is not), the MTU is right when one is given, and br-ex has its address.
SLB_VERIFY='
ovs-vsctl br-exists br-phy || { echo "❗br-phy is missing"; exit 2; }
ovs-appctl bond/show ovs-bond | grep -E "^(bond_mode|member|  may_enable)"
members=$(ovs-vsctl list-ifaces br-phy | grep -v ^patch)
for m in $members; do
  [ -e "/sys/class/net/$m/device" ] && echo "✓ $m is a physical NIC" || { echo "❗$m is NOT a physical NIC (OVS made it up)"; exit 3; }
done
if [ -n "${1:-}" ]; then
  for m in br-ex $members; do
    [ "$(cat "/sys/class/net/$m/mtu")" = "$1" ] && echo "✓ $m MTU $1" || { echo "❗$m MTU is $(cat "/sys/class/net/$m/mtu"), expected $1"; exit 4; }
  done
fi
ip -4 -br addr show br-ex'
