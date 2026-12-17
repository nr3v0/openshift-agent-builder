#!/usr/bin/env bash
#
# fencing-test.sh <BMnn|hostname>
#
# Two-node with fencing: have the peer fence <node> through pacemaker (a real power cycle), wait for
# the node to boot again, then check how it went down.
#
# Fencing must cut power. Some BMCs carry out a Redfish ForceOff as a press of the power button: the
# node logs "Power key pressed" and starts a clean shutdown in the seconds before power is cut. The
# test fails in that case, because a fenced node that still runs, even briefly, is what fencing is
# there to prevent. Fix it on the BMC (firmware, or its power-button / power-off behaviour setting),
# then test again.
#
#   FENCE_TIMEOUT   seconds to wait for the node to boot again (default 1200)

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

id=$(resolve_host "${1:?usage: fencing-test.sh <BMnn|hostname>}")
node=$(hv "$id" HOSTNAME); addr=$(host_addr "$id")
peer=""
for p in $(host_ids); do
  [ "$p" != "$id" ] && [ "$(hv "$p" ROLE)" != arbiter ] && [ "$(hv "$p" ROLE)" != worker ] && { peer=$p; break; }
done
[ -n "$peer" ] || die "fencing-test: no other master to fence $node from"
timeout_s="${FENCE_TIMEOUT:-1200}"
log() { echo "$(date +%T) $*"; }

boot0=$(node_ssh "$addr" 'cat /proc/sys/kernel/random/boot_id') || die "fencing-test: cannot ssh to $node ($addr) before the test"
log "fencing $node from $(hv "$peer" HOSTNAME)"
node_ssh "$(host_addr "$peer")" "sudo pcs stonith fence $node" || die "fencing-test: pcs stonith fence $node failed"

log "waiting up to ${timeout_s}s for $node to boot again"
end=$(( $(date +%s) + timeout_s )); boot1=""
while [ "$(date +%s)" -lt "$end" ]; do
  boot1=$(node_ssh "$addr" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null) && [ -n "$boot1" ] && [ "$boot1" != "$boot0" ] && break
  boot1=""; sleep 15
done
[ -n "$boot1" ] || die "fencing-test: $node did not come back within ${timeout_s}s. If it is on but OFFLINE in pcs status, see \"Two-node with fencing\" in docs/TROUBLESHOOTING.md"
log "$node booted again"

rc=0
keys=$(node_ssh "$addr" 'sudo journalctl -b -1 -o cat --no-pager 2>/dev/null | grep -c "Power key pressed"' 2>/dev/null) || keys=""
case "$keys" in
  "") say "❗could not read the previous boot's journal on $node; check by hand: journalctl -b -1 | grep 'Power key pressed'"; rc=1 ;;
  0)  log "✓ $node was powered off hard (no power-button event in the previous boot)" ;;
  *)  say "❗$node logged \"Power key pressed\" before it went down: its BMC treats power-off as a power-button press,"
      say "   so a fenced node starts a clean shutdown instead of stopping. Fix the BMC's power-off behaviour and test again."
      rc=1 ;;
esac
node_ssh "$(host_addr "$peer")" 'sudo pcs status' || true
exit "$rc"
