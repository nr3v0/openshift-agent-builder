#!/usr/bin/env bash
#
# cluster-run.sh
#
# The whole run in one go, and resumable. Each stage that finishes leaves a marker in
# tmp/<cluster>/run/; the next `make cluster CONFIRM=yes` continues after the last finished stage.
#
#   build    make install                    preflight, ISO, publish
#   boot     make bmc-boot-iso NODE=all      when every host has a BMC; otherwise it stops here and
#                                            asks you to boot the nodes, then to run it again
#   wait     make wait                       bootstrap-complete, install-complete
#   eject    make bmc-media-eject NODE=all   hosts with a BMC
#   pivot    make slb-pivot                  slb-vlan hosts with SLB_PIVOT=day2
#   day2     make day2
#   verify   make status, slb-check (slb-vlan), mtu-check, nic-check, smoke-test
#
#   FROM=<stage>   start at that stage: the earlier ones count as done (you did them by hand), its
#                  own marker and the later ones are dropped
#   RESTART=yes    drop every marker: a new run, with a new ISO
#
# A new ISO is a new cluster, so building one by hand (make agent-image, make install) drops the
# markers too. Every stage prints how long it took; the summary at the end shows where the time went.

set -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
run="${TMP_DIR:?TMP_DIR is not set - run this through make cluster}/run"
read -r -a stages <<< "${RUN_STAGES:-build boot wait eject pivot day2 verify}"
mk() { "${MAKE:-make}" --no-print-directory "$@"; }
fmt() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

total=0 bmcs=0 slb=0
for id in $(host_ids); do
  total=$((total + 1))
  [ -z "$(hv "$id" BMC_ADDRESS)" ] || bmcs=$((bmcs + 1))
  [ "$(host_layout "$id")" != slb-vlan ] || slb=1
done

# stage_run <stage>: 0 done, 1 failed, 2 does not apply to this cluster, 3 stop here (manual step)
stage_run() {
  case "$1" in
    build) mk install ;;
    boot)
      if [ "$bmcs" -eq "$total" ]; then mk bmc-boot-iso NODE=all CONFIRM=yes
      else
        say "▶ $((total - bmcs)) of $total hosts have no BMnn_BMC_ADDRESS: boot every node from the ISO, then run make cluster CONFIRM=yes again"
        return 3
      fi ;;
    wait) mk wait ;;
    eject) [ "$bmcs" -gt 0 ] || return 2; mk bmc-media-eject NODE=all CONFIRM=yes ;;
    pivot) { [ "$slb" = 1 ] && [ "${SLB_PIVOT:-day2}" = day2 ]; } || return 2; mk slb-pivot CONFIRM=yes ;;
    day2) mk day2 ;;
    verify)
      mk status || return 1
      if [ "$slb" = 1 ]; then mk slb-check || return 1; fi
      mk mtu-check && mk nic-check && mk smoke-test ;;
  esac
}

if [ "${RESTART:-}" = yes ]; then for s in "${stages[@]}"; do rm -f "$run/$s"; done; fi
if [ -n "${FROM:-}" ]; then
  [[ " ${stages[*]} " == *" $FROM "* ]] || die "cluster: FROM=$FROM is not a stage (${stages[*]})"
  drop=0; mkdir -p "$run"
  for s in "${stages[@]}"; do
    [ "$s" != "$FROM" ] || drop=1
    if [ "$drop" = 1 ]; then rm -f "$run/$s"; elif [ ! -f "$run/$s" ]; then echo "by hand (FROM=$FROM)" > "$run/$s"; fi
  done
fi

# No finished build means the next thing this does is build an ISO and boot every node from it.
# Say no when the cluster in ocp/ still answers, unless that was asked for.
if [ ! -f "$run/build" ] && [ "${REINSTALL:-}" != yes ] && [ -s "${KUBECONFIG:-}" ] &&
   oc --request-timeout=8s get clusterversion version >/dev/null 2>&1; then
  die "cluster: the cluster in ocp/ is running and no run is in progress. This would reinstall it: add REINSTALL=yes"
fi

for s in "${stages[@]}"; do
  if [ -f "$run/$s" ]; then say "✓ $s: done earlier ($(cat "$run/$s"))"; continue; fi
  say ""; say "=== make cluster: $s"
  t0=$(date +%s); stage_run "$s"; rc=$?; took=$(($(date +%s) - t0))
  mkdir -p "$run"   # a build moves ocp/ aside and drops the markers, this directory with them
  case "$rc" in
    0) echo "$(fmt "$took")" > "$run/$s"; say "✓ $s: $(fmt "$took")" ;;
    2) echo "not needed" > "$run/$s"; say "ℹ $s: not needed for this cluster" ;;
    3) echo "by hand" > "$run/$s"; exit 0 ;;
    *) die "cluster: stage $s failed after $(fmt "$took"). Fix it, then: make cluster CONFIRM=yes (continues at $s)" ;;
  esac
done

say ""; say "=== make cluster: finished"
for s in "${stages[@]}"; do printf '  %-7s %s\n' "$s" "$(cat "$run/$s")" >&2; done
