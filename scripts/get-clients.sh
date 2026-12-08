#!/usr/bin/env bash
#
# get-clients.sh [client ...]     clients: ocp butane yq oc-mirror   (default: ocp butane yq)
#
# Download the command-line tools this builder needs into ./bin, which the Makefile puts first on
# PATH. The installer must match the release being installed - openshift-install embeds the
# release image it deploys - so the tools live per clone, not system-wide.
#
#   RELEASE_VERSION   5.0 (with RELEASE_CHANNEL, default stable -> stable-5.0) or an exact 5.0.1
#   ARCHITECTURE      architecture of the CLUSTER (amd64, arm64; default amd64): selects the mirror
#                     directory, because the installer embeds the release image of that architecture
#   CLIENT_ARCH       architecture of THIS workstation (default: detected): selects the archive
#   MIRROR_URL        default https://mirror.openshift.com/pub
#
# The mirror path follows the major version (openshift-v4, openshift-v5). curl -f is used
# throughout so an HTTP error page is never saved as a binary.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
bin="${BIN_DIR:-$here/../bin}"; mkdir -p "$bin"; bin=$(cd "$bin" && pwd)
: "${RELEASE_VERSION:?RELEASE_VERSION is not set (e.g. 5.0 or 5.0.1)}"
channel="${RELEASE_CHANNEL:-stable}"
mirror="${MIRROR_URL:-https://mirror.openshift.com/pub}"
case "${CLIENT_ARCH:-$(uname -m)}" in
  x86_64|amd64) marchs=amd64; suffix="" ;;
  aarch64|arm64) marchs=arm64; suffix="-arm64" ;;
  *) echo "get-clients: unsupported workstation architecture $(uname -m)" >&2; exit 1 ;;
esac
case "${ARCHITECTURE:-amd64}" in
  amd64) ocp_arch=x86_64 ;; arm64) ocp_arch=aarch64 ;; *) ocp_arch="$ARCHITECTURE" ;;
esac
major="${RELEASE_VERSION%%.*}"
if [[ "$RELEASE_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then rel="$channel-$RELEASE_VERSION"; else rel="$RELEASE_VERSION"; fi
ocp_url="$mirror/openshift-v$major/$ocp_arch/clients/ocp/$rel"

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fetch() { echo "  $1"; curl -fsSL --retry 3 -o "$2" "$1"; }

get_ocp() {
  echo "OpenShift clients $rel for $ocp_arch clusters"
  fetch "$ocp_url/sha256sum.txt" "$work/sha256sum.txt"
  for t in openshift-client-linux openshift-install-linux; do
    f="$t$suffix.tar.gz"
    grep -q " $f\$" "$work/sha256sum.txt" || { echo "get-clients: $f is not listed at $ocp_url" >&2; exit 1; }
    fetch "$ocp_url/$f" "$work/$f"
    (cd "$work" && grep " $f\$" sha256sum.txt | sha256sum -c --quiet -)
    tar -xzf "$work/$f" -C "$bin" --exclude README.md
    rm -f "$work/$f"
  done
}

get_oc_mirror() {
  echo "oc-mirror $rel"
  f=$(curl -fsSL "$ocp_url/sha256sum.txt" | awk '{print $2}' | grep -E '^oc-mirror(\.rhel9)?\.tar\.gz$' | sort | tail -1)
  [ -n "$f" ] || { echo "get-clients: no oc-mirror archive listed at $ocp_url" >&2; exit 1; }
  fetch "$ocp_url/$f" "$work/$f"; tar -xzf "$work/$f" -C "$bin" oc-mirror; chmod +x "$bin/oc-mirror"
}

get_butane() {
  echo "butane (latest)"
  fetch "${BUTANE_URL:-$mirror/openshift-v4/clients/butane/latest/butane-$marchs}" "$bin/butane"; chmod +x "$bin/butane"
}

get_yq() {
  echo "yq (mikefarah, latest)"
  fetch "${YQ_URL:-https://github.com/mikefarah/yq/releases/latest/download/yq_linux_$marchs}" "$bin/yq"; chmod +x "$bin/yq"
}

[ $# -gt 0 ] || set -- ocp butane yq
for c in "$@"; do
  case "$c" in
    ocp) get_ocp ;; butane) get_butane ;; yq) get_yq ;; oc-mirror) get_oc_mirror ;;
    *) echo "get-clients: unknown client '$c' (ocp butane yq oc-mirror)" >&2; exit 1 ;;
  esac
done

echo "installed in $bin:"
for t in openshift-install oc butane yq oc-mirror; do
  [ -x "$bin/$t" ] || continue
  case "$t" in
    openshift-install) v=$("$bin/$t" version | head -1) ;;
    oc) v=$("$bin/$t" version --client 2>/dev/null | head -1) ;;
    oc-mirror) v="oc-mirror present" ;;
    *) v=$("$bin/$t" --version 2>&1 | head -1) ;;
  esac
  printf '  %-18s %s\n' "$t" "$v"
done
