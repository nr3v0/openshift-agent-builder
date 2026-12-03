#!/usr/bin/env bash
#
# render.sh <template> - envsubst exactly the ${VARS} the template references.
#
# Plain `envsubst` turns an unset variable into an empty string, which produces a
# plausible-looking but wrong config (the classic envsubst trap). This fails instead, naming every
# referenced variable that is unset or empty, and leaves any other `$` text alone.

set -o errexit -o nounset -o pipefail

tpl="${1:?usage: render.sh <template>}"
[ -r "$tpl" ] || { echo "render: no template at $tpl" >&2; exit 1; }

vars=$(grep -o '\${[A-Za-z_][A-Za-z0-9_]*}' "$tpl" | sort -u || true)
missing=()
for v in $vars; do
  n=${v:2:-1}
  [ -n "${!n:-}" ] || missing+=("$n")
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "render: $tpl: not set: ${missing[*]}" >&2
  exit 1
fi

envsubst "$(echo $vars)" < "$tpl"
