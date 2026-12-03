#!/usr/bin/env bash
#
# iso-password.sh <agent iso> - write <name>_with_password.iso next to it, in which user core has
# a console password. For debugging a node that boots the ISO but never reaches the network, where
# ssh with the install key is not possible. Prompts for the password; nothing is stored.
#
# Use that copy for the failing boot only. The password hash is readable by anyone who holds
# the ISO, and the installed cluster is unaffected (it is the live environment's ignition).
# Uses coreos-installer from PATH, or its container image with podman.

set -o errexit -o nounset -o pipefail

iso="${1:?usage: iso-password.sh <agent iso>}"
[ -f "$iso" ] || { echo "iso-password: no ISO at $iso" >&2; exit 1; }
dir=$(cd "$(dirname "$iso")" && pwd); name=$(basename "$iso" .iso)
image="${COREOS_INSTALLER_IMAGE:-quay.io/coreos/coreos-installer:release}"

if command -v coreos-installer >/dev/null; then
  ci() { (cd "$dir" && coreos-installer "$@"); }; p=.
elif command -v podman >/dev/null; then
  ci() { podman run --rm --network=none -v "$dir":/data:Z -w /data "$image" "$@"; }; p=.
else
  echo "iso-password: needs coreos-installer or podman" >&2; exit 1
fi

read -rsp 'Console password for user "core": ' pw; echo
[ -n "$pw" ] || { echo "iso-password: empty password" >&2; exit 1; }
hash=$(openssl passwd -6 --stdin <<<"$pw"); unset pw

ign=$(mktemp --tmpdir="$dir" .ignition.XXXXXX); trap 'rm -f "$ign"' EXIT
ci iso ignition show "$p/$name.iso" | jq --arg h "$hash" '.passwd.users |= map(if .name == "core" then .passwordHash = $h else . end)' > "$ign"
jq -e '.passwd.users[] | select(.name == "core") | .passwordHash' "$ign" >/dev/null || { echo "iso-password: no user core in the ISO ignition" >&2; exit 1; }
rm -f "$dir/${name}_with_password.iso"
ci iso customize --force --live-ignition "$p/$(basename "$ign")" --output "$p/${name}_with_password.iso" "$p/$name.iso"
echo "✓ $dir/${name}_with_password.iso (login: core)"
