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
    *.deb)
      # dpkg-deb -f answers a missing Source field with nothing, and
      # successfully: a binary whose source carries the same name ships
      # no Source field at all, so the fallback by the || chain never
      # ran and the empty name ended this script. The package's own
      # name answers then.
      source="$(dpkg-deb -f "$file" Source)"
      [[ -n "$source" ]] || source="$(dpkg-deb -f "$file" Package)"
      ;;
    *.dsc) source="$(sed -n 's/^Source: //p' "$file")" ;;
    *) return 1 ;;
  esac
  [[ -n "$source" ]] || { echo "Error: no source name answers for $file" >&2; return 1; }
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

# Every source the pool claims must be whole: apt-ftparchive skips a
# source whose files are missing and still answers success, so the pool
# is verified against each .dsc's own records here, never trusted.
while read -r dsc; do
  dir="$(dirname "$dsc")"
  while read -r file; do
    [[ -f "$dir/$file" ]] || {
      echo "Error: $(basename "$dsc") references $file, which the pool does not carry" >&2
      exit 1
    }
  done < <(awk '/^(Checksums-Sha512|Checksums-Sha256|Checksums-Sha1|Files):/{on=1;next}
               /^[^[:space:]]/{on=0}
               on && NF >= 3 {print $NF}' "$dsc")
done < <(find "$pool" -name '*.dsc' | sort)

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

# The suite's AppStream catalog (DEP-11): the first-party components the
# pool's packages describe with their metainfo files, composed by
# appstreamcli with their icons rasterized from the Titanium theme, every
# component carrying its package name. It is served where apt's appstream
# integration fetches it, <component>/dep11/, so `apt update` brings the
# store its own catalog.
dep11_staging="$(mktemp -d)"
trap 'rm -rf "${dep11_staging:?}"' EXIT
dep11_root="$dep11_staging/root"
mkdir -p "$dep11_root"
while read -r deb; do
  [[ "$deb" == *-dbgsym_* ]] && continue
  # The data the catalog is composed from: the metainfo files, the desktop
  # entries their components are found by, and the icons. Most packages
  # carry none of these; tar's complaint about the empty patterns is
  # expected and silenced, and a package too broken to read fails the
  # index generation above.
  (dpkg-deb --fsys-tarfile "$deb" \
    | tar -x -C "$dep11_root" --wildcards \
        './usr/share/metainfo/*' './usr/share/applications/*' './usr/share/icons/*') 2>/dev/null || true
done < <(find "$pool" -name '*.deb' | sort)

# The composition looks stock icons up in hicolor, so the Titanium theme's
# application icons are staged there: resolved from the theme's own links,
# scalable, so every requested size scales from them.
if [[ -d "$dep11_root/usr/share/icons/Titanium" ]]; then
  mkdir -p "$dep11_root/usr/share/icons/hicolor/scalable/apps"
  cp -rL "$dep11_root"/usr/share/icons/Titanium/apps/scalable/. \
         "$dep11_root/usr/share/icons/hicolor/scalable/apps/"
fi

python3 "$PACKAGING/debian/dep11.py" map "$pool" "$dep11_staging/pkgmap"
appstreamcli compose --no-color --prefix=/usr \
  --data-dir="$dep11_staging/catalog" \
  --icons-dir="$dep11_staging/icons" \
  --origin=titanium \
  "$dep11_root"
python3 "$PACKAGING/debian/dep11.py" inject \
  "$dep11_staging/catalog/titanium.xml.gz" \
  "$dep11_staging/catalog.xml" \
  "$dep11_staging/pkgmap"

for architecture in "${ARCHITECTURES[@]}"; do
  dep11_dir="$dists/main/dep11"
  mkdir -p "$dep11_dir"
  appstreamcli convert "$dep11_staging/catalog.xml" "$dep11_dir/Components-$architecture.yml"
  gzip -f -n "$dep11_dir/Components-$architecture.yml"
done
for size_dir in "$dep11_staging/icons"/*; do
  [[ -d "$size_dir" ]] || continue
  mkdir -p "$dists/main/dep11"
  size="$(basename "$size_dir")"
  tar -C "$dep11_staging/icons" -cf "$dists/main/dep11/icons-$size.tar" "$size"
  gzip -f -n "$dists/main/dep11/icons-$size.tar"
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
