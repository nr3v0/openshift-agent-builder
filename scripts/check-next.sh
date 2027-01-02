#!/usr/bin/env bash
#
# check-next.sh [Makefile]
#
# Every target that `make help` lists (a "## " line right above "target:") must end its recipe
# with $(next) and have a NEXT_<target> line, so each step says what usually comes after it.

set -o nounset -o pipefail

mk="${1:-Makefile}"; rc=0; n=0
while read -r t ends; do
  n=$((n + 1))
  grep -qE "^NEXT_${t//./\\.} *=" "$mk" || { echo "❗$t: no NEXT_$t line in $mk"; rc=1; }
  [ "$ends" = yes ] || { echo "❗$t: its recipe does not end with \$(next)"; rc=1; }
done < <(awk '
  function flush() { if (t != "") print t, (ok ? "yes" : "no") }
  /^[a-zA-Z0-9_.-]+:/ && last ~ /^## / { flush(); t = $1; sub(/:.*/, "", t); ok = 0; inrec = 1; last = $0; next }
  inrec && /^\t/ { ok = ($0 == "\t$(next)"); last = $0; next }
  { inrec = 0; last = $0 }
  END { flush() }' "$mk")
[ "$rc" -ne 0 ] || echo "✓ $n documented targets, each with a next-step message"
exit "$rc"
