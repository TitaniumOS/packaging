#!/usr/bin/env bash
# Lays out the packages in out/debian/ as one suite of an APT repository and
# writes its indexes. Each suite keeps its own pool, so a suite can be
# replaced on the server without touching the others. Further output
# directories, from builds on other architectures, add only their
# architecture's binary packages; the sources and the Architecture: all
# packages come from the first. A directory without .changes files, such as
# out/debian/restored holding packages reused from the last publication, is
# taken as it is: every .deb, .dsc and tarball in it goes to the pool of
# its source.
#
#   debian/publish.sh trixie-nightly repo/          # repo/dists/trixie-nightly
#                                                   # repo/pool/trixie-nightly
#   debian/publish.sh --key FPR trixie-nightly repo/
#                                                   # signed with that key
#   debian/publish.sh --key FPR --manifest F trixie-nightly repo/
#
# --key names the signing key by fingerprint; signing with it is the only
# way this script produces InRelease and Release.gpg, and the fingerprint
# must be given explicitly so the archive is always signed by exactly the
# key that was verified, never by whatever key happens to be around.
# --manifest places the build's manifest (debian/fingerprint.sh output)
# inside the suite, where the Release file covers its checksum.
set -Eeuo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$PACKAGING/out/debian"

KEY=
MANIFEST=
if [[ "${1:-}" == --key ]]; then
  KEY="${2:?--key needs a fingerprint}"
  shift 2
fi
if [[ "${1:-}" == --manifest ]]; then
  MANIFEST="${2:?--manifest needs a file}"
  shift 2
fi

if (( $# < 2 )); then
  echo "Usage: debian/publish.sh [--key FPR] [--manifest F] SUITE DIRECTORY [OUT...]" >&2
  exit 1
fi
SUITE="$1"
mkdir -p "$2"
ROOT="$(cd "$2" && pwd)"
shift 2
OUTS=("${@:-$OUT}")

pool="pool/$SUITE/main"
dists="dists/$SUITE"
rm -rf "${ROOT:?}/pool/$SUITE" "${ROOT:?}/$dists"
mkdir -p "$ROOT/$pool" "$ROOT/$dists/main/source"

# A file copied into the pool under its source's directory.
pool_of() {
  local file="$1" source
  case "$file" in
    *.deb) source="$(dpkg-deb -f "$file" Source || dpkg-deb -f "$file" Package)" ;;
    *.dsc) source="$(sed -n 's/^Source: //p' "$file")" ;;
    *) return 1 ;;
  esac
  [[ -n "$source" ]] || return 1
  mkdir -p "$ROOT/$pool/$source"
  cp "$file" "$ROOT/$pool/$source/"
}

shopt -s nullglob
first=true
for out in "${OUTS[@]}"; do
  changes=("$out"/*.changes)
  if (( ${#changes[@]} > 0 )); then
    for file in "${changes[@]}"; do
      source="$(sed -n 's/^Source: //p' "$file")"
      mkdir -p "$ROOT/$pool/$source"
      while read -r path; do
        # Debug symbols stay out of the repository.
        [[ "$path" == *-dbgsym_* ]] && continue
        if [[ "$first" == false ]] && [[ "$path" != *.deb || "$path" == *_all.deb ]]; then
          continue
        fi
        cp "$path" "$ROOT/$pool/$source/"
      done < <(dcmd --no-changes --no-buildinfo "$file")
    done
    first=false
  else
    [[ -d "$out" ]] || { echo "Error: no packages in $out; run debian/build.sh first" >&2; exit 1; }
  fi

  # The packages a build restored instead of compiling (build.sh --resume)
  # sit in its restored/ subdirectory, without .changes files.
  if [[ -d "$out/restored" ]]; then
    for file in "$out"/restored/*.deb "$out"/restored/*.dsc; do
      [[ -e "$file" ]] || continue
      [[ "$file" == *-dbgsym_* ]] && continue
      pool_of "$file"
    done
    for file in "$out"/restored/*.tar.xz "$out"/restored/*.tar.gz; do
      [[ -e "$file" ]] || continue
      base="$(basename "$file")"
      source="${base%%_*}"
      if [[ "$source" == *.orig* ]] || compgen -G "$out/restored/${source}_*.dsc" >/dev/null; then
        mkdir -p "$ROOT/$pool/$source"
        cp "$file" "$ROOT/$pool/$source/"
      fi
    done
  fi
done

if [[ -n "$MANIFEST" ]]; then
  cp "$MANIFEST" "$ROOT/$dists/manifest.tsv"
fi

cd "$ROOT"
ARCHITECTURES=()
while read -r architecture; do
  ARCHITECTURES+=("$architecture")
done < <(find "$pool" -name '*.deb' | sed 's/.*_//; s/\.deb$//' | grep -vx all | sort -u)

indexes=("$dists/main/source/Sources")
for architecture in "${ARCHITECTURES[@]}"; do
  mkdir -p "$dists/main/binary-$architecture"
  apt-ftparchive --arch "$architecture" packages "$pool" > "$dists/main/binary-$architecture/Packages"
  indexes+=("$dists/main/binary-$architecture/Packages")
done
apt-ftparchive sources "$pool" > "$dists/main/source/Sources"
for index in "${indexes[@]}"; do
  xz -k -f "$index"
  gzip -k -f -n "$index"
done

apt-ftparchive \
  -o APT::FTPArchive::Release::Origin=Titanium \
  -o APT::FTPArchive::Release::Label=Titanium \
  -o APT::FTPArchive::Release::Suite="$SUITE" \
  -o APT::FTPArchive::Release::Codename="$SUITE" \
  -o APT::FTPArchive::Release::Architectures="${ARCHITECTURES[*]}" \
  -o APT::FTPArchive::Release::Components=main \
  -o APT::FTPArchive::Release::Acquire-By-Hash=no \
  release "$dists" > "$ROOT/Release.tmp"
mv "$ROOT/Release.tmp" "$dists/Release"

if [[ -n "$KEY" ]]; then
  gpg --batch --yes --local-user "$KEY" --clearsign -o "$dists/InRelease" "$dists/Release"
  gpg --batch --yes --armor --local-user "$KEY" --detach-sign -o "$dists/Release.gpg" "$dists/Release"
  gpg --batch --yes --armor --export "$KEY" > "$ROOT/titanium.asc"
fi

echo "==> $SUITE (${ARCHITECTURES[*]}): $(find "$pool" -name '*.deb' | wc -l) packages in $ROOT"
