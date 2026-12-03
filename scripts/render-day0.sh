#!/usr/bin/env bash
#
# render-day0.sh <output dir>
#
# Render the install-time manifests named in DAY0_MANIFESTS (space-separated names of files in
# templates/day0/, without extension) into <output dir>, normally ocp/openshift/.
#
#   <name>.bu.tpl    Butane. Rendered once per machine role present in the BMnn blocks, with
#                    MC_ROLE set, then transpiled with `butane --strict`. A first line
#                    `# roles: master worker` restricts the roles.
#   <name>.yaml.tpl  A plain manifest, rendered once.
#
# Opt-in by name rather than "everything in the directory": a partition layout is not something to
# apply because a file happened to be present. A name with no template, or a Butane error, stops
# the run - one bad file must not silently produce an ISO without it.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
TEMPLATE_DIR="${TEMPLATE_DIR:-$here/../templates}"
out="${1:?usage: render-day0.sh <output dir>}"
mkdir -p "$out"

chrony_conf() {
  local s
  [ -n "${NTP_SERVERS:-}" ] || die "render-day0: chrony needs NTP_SERVERS"
  echo "# Managed by a MachineConfig (99-<role>-chrony). Do not edit on the node."
  for s in $NTP_SERVERS; do echo "server $s iburst"; done
  printf '%s\n' "driftfile /var/lib/chrony/drift" "makestep 10 3" "rtcsync" "logdir /var/log/chrony"
}

for name in ${DAY0_MANIFESTS:-}; do
  bu="$TEMPLATE_DIR/day0/$name.bu.tpl"; plain="$TEMPLATE_DIR/day0/$name.yaml.tpl"
  if [ -r "$bu" ]; then
    roles=$(sed -n '1s/^# roles: *//p' "$bu"); present=$(roles_present | xargs)
    for role in ${roles:-$present}; do
      [[ " $present " == *" $role "* ]] || continue
      rendered=$(MC_ROLE="$role" "$here/render.sh" "$bu")
      if [ "$name" = chrony ]; then
        rendered=$(C="$(chrony_conf)" yq '.storage.files[0].contents.inline = strenv(C)' <<<"$rendered")
      fi
      mc=$(yq '.metadata.name' <<<"$rendered")
      butane --strict <<<"$rendered" > "$out/$mc.yaml" || die "render-day0: butane rejected $name for role $role"
      echo "✓ openshift/$mc.yaml"
    done
  elif [ -r "$plain" ]; then
    "$here/render.sh" "$plain" > "$out/$name.yaml"
    echo "✓ openshift/$name.yaml"
  else
    die "render-day0: DAY0_MANIFESTS names '$name' but there is no templates/day0/$name.bu.tpl or .yaml.tpl"
  fi
done
