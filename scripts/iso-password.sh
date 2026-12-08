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

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
iso="${1:?usage: iso-password.sh <agent iso>}"
[ -f "$iso" ] || die "iso-password: no ISO at $iso"
dir=$(cd "$(dirname "$iso")" && pwd); name=$(basename "$iso" .iso)
# shellcheck disable=SC2034  # read by coreos_installer
CI_DIRS=("$dir")

read -rsp 'Console password for user "core": ' pw; echo
[ -n "$pw" ] || die "iso-password: empty password"
hash=$(openssl passwd -6 --stdin <<<"$pw"); unset pw

ign=$(mktemp --tmpdir="$dir" .ignition.XXXXXX); trap 'rm -f "$ign"' EXIT
coreos_installer iso ignition show "$dir/$name.iso" | H="$hash" jq '.passwd.users |= map(if .name == "core" then .passwordHash = env.H else . end)' > "$ign"
jq -e '.passwd.users[] | select(.name == "core") | .passwordHash' "$ign" >/dev/null || die "iso-password: no user core in the ISO ignition"
rm -f "$dir/${name}_with_password.iso"
coreos_installer iso customize --force --live-ignition "$ign" --output "$dir/${name}_with_password.iso" "$dir/$name.iso"
echo "✓ $dir/${name}_with_password.iso (login: core)"
