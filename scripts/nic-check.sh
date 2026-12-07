#!/usr/bin/env bash
#
# nic-check.sh
#
# For every physical NIC on every node: driver, link speed, MTU, TSO / scatter-gather state, error
# and drop counters, and how many "NETDEV WATCHDOG ... transmit queue timed out" messages the
# kernel has logged for it since boot. Any watchdog is reported as a failure: it means the NIC's
# transmitter hangs and is being reset (docs/NETWORK-LAYOUTS.md, NIC offload quirks).
# Works on the agent live ISO and on installed nodes.
#
#   SSH_OPTS, NODE_DOMAIN

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
read -r -a sshopts <<< "${SSH_OPTS:-}"

# Runs on the node; one line per NIC: name driver speed mtu tso sg errors drops watchdogs
remote=$(cat <<'REMOTE'
for d in /sys/class/net/*/device; do
  s=${d%/device}; n=${s##*/}
  [ -e "$s/wireless" ] && continue
  drv=$(readlink "$d/driver" 2>/dev/null); drv=${drv##*/}
  k=$(sudo ethtool -k "$n" 2>/dev/null)
  tso=$(echo "$k" | awk '/^tcp-segmentation-offload:/{print $2}')
  sg=$(echo "$k" | awk '/^scatter-gather:/{print $2}')
  err=$(( $(cat "$s/statistics/rx_errors") + $(cat "$s/statistics/tx_errors") ))
  drop=$(( $(cat "$s/statistics/rx_dropped") + $(cat "$s/statistics/tx_dropped") ))
  wd=$(sudo journalctl -k -b --no-pager 2>/dev/null | grep -c "NETDEV WATCHDOG: $n")
  echo "$n ${drv:--} $(cat "$s/speed" 2>/dev/null || echo -) $(cat "$s/mtu") ${tso:--} ${sg:--} $err $drop $wd"
done
REMOTE
)

rc=0; bad=""
fmt='%-12s %-14s %-10s %7s %6s %-4s %-4s %7s %7s %9s\n'
# shellcheck disable=SC2059
printf "$fmt" NODE NIC DRIVER SPEED MTU TSO SG ERRORS DROPS WATCHDOGS
for id in $(host_ids); do
  h=$(hv "$id" HOSTNAME); a=$(hv "$id" IP); a=${a:-$h.${NODE_DOMAIN:-}}
  out=$(timeout 60 ssh "${sshopts[@]}" "core@$a" "$remote" 2>/dev/null) || { echo "❗${h%%.*}: cannot ssh to $a"; rc=1; continue; }
  while read -r n drv speed mtu tso sg err drop wd; do
    [ -n "$n" ] || continue
    # shellcheck disable=SC2059
    printf "$fmt" "${h%%.*}" "$n" "$drv" "$speed" "$mtu" "$tso" "$sg" "$err" "$drop" "$wd"
    if [ "${wd:-0}" -gt 0 ]; then rc=1; bad="$bad ${h%%.*}/$n"; fi
  done <<< "$out"
done
if [ -n "$bad" ]; then
  echo "❗transmit watchdogs on:$bad  (see NIC_TSO_SG_OFF in docs/NETWORK-LAYOUTS.md)"
else
  echo "✓ no transmit watchdogs"
fi
exit $rc
