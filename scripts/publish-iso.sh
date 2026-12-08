#!/usr/bin/env bash
#
# publish-iso.sh publish <iso file> <name>     copy to ISO_PUBLISH_DIR; with ISO_URL, check it is served
# publish-iso.sh unpublish <name>              remove it from ISO_PUBLISH_DIR (and PXE_PUBLISH_DIR's files)
#
# The agent ISO is a secret: its ignition holds the pull secret, and on a two-node-with-fencing
# cluster the BMC credentials. Serve it only where the BMCs can reach it, and unpublish it when the
# install is done. `make wait` does that for you after install-complete (KEEP_ISO=yes keeps it).

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
usage="usage: publish-iso.sh publish <iso file> <name> | unpublish <name>"
case "${1:?$usage}" in
  publish)
    publish_iso "${2:?$usage}" "${ISO_PUBLISH_DIR:-}" "${3:?$usage}" "${ISO_URL:-}"
    case "${ISO_URL:-}" in http://*) say "ℹ $ISO_URL is plain http: anyone on that network can fetch the ISO, and with it the pull secret. make unpublish-iso removes it." ;; esac ;;
  unpublish)
    n=0
    if [ -n "${ISO_PUBLISH_DIR:-}" ] && [ -e "$ISO_PUBLISH_DIR/${2:?$usage}" ]; then rm -f "$ISO_PUBLISH_DIR/$2"; say "✓ removed $ISO_PUBLISH_DIR/$2"; n=1; fi
    if [ -n "${PXE_PUBLISH_DIR:-}" ] && [ -d "$PXE_PUBLISH_DIR" ] && [ -d "$ROOT/ocp/boot-artifacts" ]; then
      for f in "$ROOT"/ocp/boot-artifacts/*; do
        [ -e "$PXE_PUBLISH_DIR/${f##*/}" ] || continue
        rm -f "$PXE_PUBLISH_DIR/${f##*/}"; say "✓ removed $PXE_PUBLISH_DIR/${f##*/}"; n=1
      done
    fi
    [ "$n" = 1 ] || say "ℹ nothing published to remove" ;;
  *) die "$usage" ;;
esac
