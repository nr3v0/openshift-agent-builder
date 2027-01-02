#!/usr/bin/env bash
#
# render-install-config.sh <output file>
#
# install-config.yaml = templates/install-config.yaml.tpl (what every cluster shares) + the parts
# that depend on TOPOLOGY, applied with yq. One base template instead of one per topology, so a
# fix to the shared part cannot be forgotten in a copy.
#
#   TOPOLOGY  masters  arbiter  workers  platform
#   sno       1        0        0        none (always)
#   tnf       2        0        0        baremetal + controlPlane.fencing.credentials
#   tna       2        1        0        baremetal + arbiter machine pool
#   compact   3        0        0-1      baremetal
#   standard  3-5      0        2+       baremetal
#
# The declared TOPOLOGY is checked against the roles in the BMnn blocks: stating the intent and
# deriving it are two views of the same fact, and a mismatch is a mistake worth stopping for.
# PLATFORM=none overrides baremetal for tna/compact/standard (you then bring your own load balancer);
# it is rejected for tnf.
#
# MACHINE_NETWORK_CIDR may list several networks, separated by spaces: one machineNetwork entry each.
# LOAD_BALANCER=UserManaged (platform baremetal) sets platform.baremetal.loadBalancer.type: the
# cluster then runs no keepalived and no haproxy of its own, VIP_API and VIP_INGRESS are the
# address(es) of your load balancer, and the nodes may be in different networks. See
# docs/NETWORK-LAYOUTS.md ("Nodes in different networks").
#
# Secrets are read here from files and set with yq strenv(), after templating. They never pass
# through envsubst, need no YAML quoting, and never appear on a command line.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
TEMPLATE_DIR="${TEMPLATE_DIR:-$here/../templates}"
out="${1:?usage: render-install-config.sh <output file>}"

m=$(count_role master); a=$(count_role arbiter); w=$(count_role worker)
bad() { die "TOPOLOGY=$TOPOLOGY needs $1; the BMnn blocks define $m master, $a arbiter, $w worker"; }
# "ha" was the name of "standard" in v0.1.0; still read so older env files keep working
if [ "${TOPOLOGY:-}" = ha ]; then say "ℹ TOPOLOGY=ha is now called standard"; TOPOLOGY=standard; fi
case "${TOPOLOGY:?TOPOLOGY is not set (sno, tnf, tna, compact or standard)}" in
  sno)     [ "$m" = 1 ] && [ "$a" = 0 ] && [ "$w" = 0 ] || bad "exactly 1 master" ;;
  tnf)     [ "$m" = 2 ] && [ "$a" = 0 ] && [ "$w" = 0 ] || bad "exactly 2 masters" ;;
  tna)     [ "$m" = 2 ] && [ "$a" = 1 ] && [ "$w" = 0 ] || bad "2 masters and 1 arbiter" ;;
  compact) [ "$m" = 3 ] && [ "$a" = 0 ] && [ "$w" -le 1 ] || bad "3 masters and at most 1 worker" ;;
  standard) [ "$m" -ge 3 ] && [ "$m" -le 5 ] && [ "$a" = 0 ] && [ "$w" -ge 2 ] || bad "3 to 5 masters and 2 or more workers" ;;
  *) die "TOPOLOGY=$TOPOLOGY is not one of sno, tnf, tna, compact, standard" ;;
esac

platform="${PLATFORM:-}"
if [ "$TOPOLOGY" = sno ]; then
  [ -z "$platform" ] || [ "$platform" = none ] || die "single-node OpenShift installs with platform none; remove PLATFORM=$platform"
  platform=none
fi
if [ "$TOPOLOGY" = tnf ] && [ "$platform" = none ]; then
  die "two-node with fencing needs platform baremetal (fencing is part of it); remove PLATFORM=none"
fi
platform="${platform:-baremetal}"

umask 077
"$here/render.sh" "$TEMPLATE_DIR/install-config.yaml.tpl" > "$out"
yq -i ".controlPlane.replicas = $m | .compute[0].replicas = $w" "$out"
export MACHINE_NETWORK_CIDR="${MACHINE_NETWORK_CIDR:?MACHINE_NETWORK_CIDR is not set}"
yq -i ".networking.machineNetwork = (strenv(MACHINE_NETWORK_CIDR) | $YQ_LIST | map({\"cidr\": .}))" "$out"

if [ "$TOPOLOGY" = tna ]; then
  yq -i '.arbiter = {"name": "arbiter", "architecture": .controlPlane.architecture, "hyperthreading": "Enabled", "platform": {}, "replicas": 1}' "$out"
fi

if [ "$platform" != baremetal ] && [ -n "${LOAD_BALANCER:-}" ] && user_lb; then
  die "LOAD_BALANCER=UserManaged is a setting of platform baremetal; with PLATFORM=none remove it (that platform has no load balancer of its own anyway)"
fi
case "$platform" in
  none) yq -i '.platform = {"none": {}}' "$out" ;;
  baremetal)
    : "${VIP_API:?VIP_API is not set (platform baremetal)}" "${VIP_INGRESS:?VIP_INGRESS is not set (platform baremetal)}"
    export VIP_API VIP_INGRESS
    yq -i '.platform = {"baremetal": {"apiVIPs": [strenv(VIP_API)], "ingressVIPs": [strenv(VIP_INGRESS)]}}' "$out"
    if user_lb; then yq -i '.platform.baremetal.loadBalancer.type = "UserManaged"' "$out"; fi ;;
  *) die "PLATFORM=$platform is not supported here (baremetal or none)" ;;
esac

if [ -n "${CPU_PARTITIONING_MODE:-}" ]; then
  export CPU_PARTITIONING_MODE
  yq -i '.cpuPartitioningMode = strenv(CPU_PARTITIONING_MODE)' "$out"
fi

if [ "$TOPOLOGY" = tnf ]; then
  load_secrets
  : "${BMC_USER:?BMC_USER is not set (${SECRETS_FILE:-secrets.env}) - TNF fencing needs it}" "${BMC_PASS:?BMC_PASS is not set (${SECRETS_FILE:-secrets.env})}"
  export BMC_USER BMC_PASS
  # BMC_CERT_VERIFICATION is true/false; the installer's field is Enabled/Disabled
  verify=$(bmc_verify) || exit 1
  CERT_VERIFICATION=Disabled; [ "$verify" != true ] || CERT_VERIFICATION=Enabled
  export CERT_VERIFICATION
  fencing=$(mktemp); trap 'rm -f "$fencing"' EXIT
  "$here/render-hosts.sh" "$TEMPLATE_DIR/fencing-credential.yaml.tpl" master > "$fencing"
  F="$fencing" yq -i '.controlPlane.fencing.credentials = load(strenv(F)) | .controlPlane.fencing.credentials[].username = strenv(BMC_USER) | .controlPlane.fencing.credentials[].password = strenv(BMC_PASS) | .controlPlane.fencing.credentials[].certificateVerification = strenv(CERT_VERIFICATION)' "$out"
fi

# Disconnected: the release payload only. Operator mirrors come from the IDMS/ITMS that oc-mirror
# generates (make mirror-apply), so there is one generated source of truth for those.
if [ -n "${MIRROR_REGISTRY:-}" ]; then
  export MIRROR_RELEASE_IMAGES_REPO="${MIRROR_RELEASE_IMAGES_REPO:-$MIRROR_REGISTRY/openshift/release-images}"
  export MIRROR_RELEASE_REPO="${MIRROR_RELEASE_REPO:-$MIRROR_REGISTRY/openshift/release}"
  yq -i '.imageDigestSources = [
    {"source": "quay.io/openshift-release-dev/ocp-release", "mirrors": [strenv(MIRROR_RELEASE_IMAGES_REPO)]},
    {"source": "quay.io/openshift-release-dev/ocp-v4.0-art-dev", "mirrors": [strenv(MIRROR_RELEASE_REPO)]}]' "$out"
fi

bundle=""
for f in "${CA_TRUST_BUNDLE_FILE:-}" "${MIRROR_CA_FILE:-}"; do
  [ -n "$f" ] || continue
  [ -r "$f" ] || die "CA file $f is not readable"
  bundle+="$(cat "$f")"$'\n'
done
if [ -n "$bundle" ]; then B="$bundle" yq -i '.additionalTrustBundle = strenv(B)' "$out"; fi

[ -r "${PULL_SECRET_FILE:?PULL_SECRET_FILE is not set}" ] || die "pull secret $PULL_SECRET_FILE is not readable"
[ -r "${SSH_PUB_KEY_FILE:?SSH_PUB_KEY_FILE is not set}" ] || die "ssh public key $SSH_PUB_KEY_FILE is not readable"
PS="$(jq -c . "$PULL_SECRET_FILE")" || die "$PULL_SECRET_FILE is not valid JSON"
PS="$PS" SK="$(cat "$SSH_PUB_KEY_FILE")" yq -i '.pullSecret = strenv(PS) | .sshKey = strenv(SK)' "$out"

# Escape hatch for anything this script does not model (proxy, capabilities, fips, ...).
# The default file is optional; a file you named must exist, or the patch would go missing silently.
patch="${INSTALL_CONFIG_PATCH:-}"
if [ -n "$patch" ]; then
  [ -r "$patch" ] || die "INSTALL_CONFIG_PATCH=$patch is not readable (a relative path is taken from $(pwd))"
elif [ -r custom/install-config-patch.yaml ]; then
  patch=custom/install-config-patch.yaml
fi
if [ -n "$patch" ]; then
  P="$patch" yq -i '. *= load(strenv(P))' "$out"
  echo "✓ merged $patch" >&2
fi
