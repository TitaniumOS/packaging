#!/usr/bin/env bash
# Computes the package manifest of the current inputs and compares it with
# the previously published one, so CI can decide which packages to reuse.
#
#   debian/fingerprint.sh --commits F --out F [--prev F|--no-prev]
#
#   --commits  the file written by debian/commits.sh
#   --out      where the new manifest is written
#   --prev     the published manifest (default: none)
#
# The manifest holds a header and one row per project, in dependency
# order: "<project><TAB>source<TAB>version<TAB>fingerprint". A row whose
# fingerprint matches the previous manifest was built from identical
# inputs; its published packages are reusable as they are.
#
# Prints, per project, "reuse" or "build", and a final "changed yes|no"
# that is "yes" when any project must build, there was no previous
# manifest, or any project of the previous manifest disappeared.
set -Eeuo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

COMMITS=
OUT=
PREV=/dev/null
while [[ $# -gt 0 ]]; do
  case "$1" in
    --commits) COMMITS="${2:?}"; shift 2 ;;
    --out) OUT="${2:?}"; shift 2 ;;
    --prev) PREV="${2:?}"; shift 2 ;;
    --no-prev) PREV=/dev/null; shift ;;
    *) echo "Error: unknown option $1" >&2; exit 1 ;;
  esac
done
[[ -n "$COMMITS" && -n "$OUT" ]] || { echo "Error: --commits and --out are required" >&2; exit 1; }

# shellcheck source=debian/libversion.sh
source "$PACKAGING/debian/libversion.sh"

LV_PACKAGING="$PACKAGING"
LV_COMMITS="$COMMITS"
LV_TOOLCHAIN="$("$PACKAGING/debian/toolchain.sh")"

lv_order
lv_compute_manifest "$OUT"

changed=no
reused=0
built=0
while read -r project source version fingerprint; do
  [[ "$project" == \#* || -z "$project" ]] && continue
  old="$(awk -F'\t' -v p="$project" '$1 == p { print $4; exit }' "$PREV")"
  oldversion="$(awk -F'\t' -v p="$project" '$1 == p { print $3; exit }' "$PREV")"
  if [[ -n "$old" && "$old" == "$fingerprint" && "$oldversion" == "$version" ]]; then
    echo "reuse $project $version"
    reused=$((reused + 1))
  else
    echo "build $project $version"
    built=$((built + 1))
  fi
done < "$OUT"

# A project gone from versions must leave the archive: that is a change too.
while read -r project _; do
  [[ -z "$project" || "$project" == \#* ]] && continue
  if ! awk -F'\t' -v p="$project" '$1 == p { found = 1 } END { exit !found }' "$OUT"; then
    changed=yes
    echo "gone $project"
  fi
done < "$PACKAGING/versions"

[[ ! -s "$PREV" ]] && changed=yes
[[ "$built" -gt 0 ]] && changed=yes
echo "changed $changed"
exit 0
