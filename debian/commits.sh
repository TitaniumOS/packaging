#!/usr/bin/env bash
# Resolves the source revision of every project that builds from a Git
# checkout and writes the commits file the version library reads:
#
#   debian/commits.sh OUTFILE
#
# Each row: "<project> <sha> <UTC stamp YYYYMMDDHHMMSS> <short>". The
# stamp names snapshot versions, so it is the commit's author date in UTC,
# exactly what debian/build.sh derives from its checkouts.
set -Eeuo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=debian/libversion.sh
source "$PACKAGING/debian/libversion.sh"
LV_PACKAGING="$PACKAGING"

OUT="${1:?usage: commits.sh OUTFILE}"
: > "$OUT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

while read -r project _; do
  [[ -z "$project" || "$project" == \#* ]] && continue
  [[ "$(lv_kind "$project")" == git ]] || continue
  sha="$(git ls-remote "https://github.com/TitaniumOS/$project.git" HEAD | cut -f 1)"
  [[ -n "$sha" ]] || { echo "Error: no HEAD for $project" >&2; exit 1; }
  git init --quiet "$TMP/$project"
  git -C "$TMP/$project" fetch --quiet --depth 1 "https://github.com/TitaniumOS/$project.git" "$sha"
  stamp="$(TZ=UTC0 git -C "$TMP/$project" log -1 --date=format-local:%Y%m%d%H%M%S --format=%cd FETCH_HEAD)"
  short="$(git -C "$TMP/$project" rev-parse --short=7 "$sha")"
  echo "$project $sha $stamp $short" >> "$OUT"
  rm -rf "$TMP/$project"
done < "$PACKAGING/versions"

echo "==> $(wc -l < "$OUT") git revisions resolved" >&2
