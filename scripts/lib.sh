#!/usr/bin/env bash
# lib.sh - helpers shared by the scripts. Source it; do not run it.
#
# Hosts are described by BMnn_* variables in the environment (BM01..BM32), exported by the
# Makefile from the env file. A slot exists when BMnn_HOSTNAME is set.

die() { echo "❗$*" >&2; exit 1; }
say() { echo "$*" >&2; }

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
  for i in $(seq -w 1 32); do
    v="BM${i}_HOSTNAME"
    if [ -n "${!v:-}" ]; then echo "BM${i}"; fi
  done
}

# hv BM01 IP - value of BM01_IP, empty if unset
hv() { local v="${1}_${2}"; printf '%s' "${!v:-}"; }

host_role()   { local r; r=$(hv "$1" ROLE); echo "${r:-master}"; }
host_layout() { local l; l=$(hv "$1" NET_LAYOUT); echo "${l:-${NET_LAYOUT:-}}"; }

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
