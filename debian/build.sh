#!/usr/bin/env bash
# Builds Debian source and binary packages from the project checkouts next to
# this repository. Packages are built in dependency order, taken from the
# Build-Depends and Depends in their control files. Each package is built from
# its checkout's committed HEAD; the results go to out/debian/. A native
# package, such as the titanium-desktop metapackage, has no checkout and is
# built from its packaging alone. A package with a debian/<project>/upstream
# file, such as titanium-ghostty-vt, is built from the release tarballs it pins,
# downloaded and checked against their SHA-256 and minisign signatures.
#
# Snapshot versions and build fingerprints are derived by debian/libversion.sh,
# content-addressed over each project's inputs; see that file. Identical
# inputs always produce the identical version, so a package's published files
# are never overwritten with different content under the same version.
#
#   debian/build.sh                            # every package
#   debian/build.sh titanium-core settings     # just these
#   debian/build.sh --install                  # every package, each installed
#                                              # before the ones that need it
#   debian/build.sh --snapshot                 # versioned after the commit,
#                                              # e.g. 1.0~git20261020120000.1a2b3c4-1+t3f9a2b1c
#                                              # (a native package: 1.0+t3f9a2b1c)
#   debian/build.sh --snapshot --resume DIR    # reuse the packages of the
#                                              # projects DIR holds at their
#                                              # current version, installing
#                                              # them instead of rebuilding
#   debian/build.sh --skip titanium-webkit     # every package but this one
#
# --resume works with debian/fingerprint.sh: CI restores the reusable
# projects of the last published repository into DIR, one subdirectory per
# project holding its .deb, .dsc and tarballs, and this script picks each
# of them up at exactly the version the current inputs call for.
set -Eeuo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCES="$(dirname "$PACKAGING")"
OUT="$PACKAGING/out/debian"

INSTALL=false
SNAPSHOT=false
RESUME=
EMIT_MANIFEST=
SKIP=()
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --install) INSTALL=true ;;
    --snapshot) SNAPSHOT=true ;;
    --resume) RESUME="${2:?--resume needs a directory}"; shift ;;
    --emit-manifest) EMIT_MANIFEST="${2:?--emit-manifest needs a file}"; shift ;;
    --skip) SKIP+=("${2:?--skip needs a project}"); shift ;;
    *) echo "Error: unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

# shellcheck source=debian/libversion.sh
source "$PACKAGING/debian/libversion.sh"
LV_PACKAGING="$PACKAGING"
LV_TOOLCHAIN="$("$PACKAGING/debian/toolchain.sh")"

# The commits file: read from the checkouts that are present, so a local
# build needs nothing else. A partial build -- the CI of a single
# component, which asks only for the packages packaging builds from
# release tarballs -- has no other checkouts and needs no other commits;
# a version that a row is missing for says so itself when it is computed.
# The stamps are identical to the ones debian/commits.sh resolves for CI.
LV_COMMITS="$(mktemp)"
trap 'rm -f "$LV_COMMITS"' EXIT
for project in $(lv_versions | awk '{ print $1 }'); do
  [[ "$(lv_kind "$project")" == git ]] || continue
  src="$SOURCES/$project"
  git -C "$src" rev-parse --verify --quiet HEAD >/dev/null 2>&1 || continue
  printf '%s %s %s %s\n' "$project" \
    "$(git -C "$src" rev-parse HEAD)" \
    "$(TZ=UTC0 git -C "$src" log -1 --date=format-local:%Y%m%d%H%M%S --format=%cd HEAD)" \
    "$(git -C "$src" rev-parse --short=7 HEAD)" >> "$LV_COMMITS"
done

ALL=()
declare -A VERSIONS=()
while read -r project version; do
  [[ -z "$project" || "$project" == \#* ]] && continue
  ALL+=("$project")
  VERSIONS[$project]="$version"
done < "$PACKAGING/versions"

for name in "$@" "${SKIP[@]}"; do
  [[ -n "${VERSIONS[$name]:-}" ]] || { echo "Error: $name is not in versions" >&2; exit 1; }
done

# The full build order, dependencies first (the library's), then the
# selection of this run.
lv_order
PROJECTS=()
for project in "${LV_ORDER[@]}"; do
  [[ " ${SKIP[*]} " == *" $project "* ]] && continue
  if (( $# == 0 )) || [[ " $* " == *" $project "* ]]; then
    PROJECTS+=("$project")
  fi
done

echo "Build order: ${PROJECTS[*]}"

# The manifest of the current inputs: the version every project of this
# build's dependency closure would have now. A build of every project
# resolves every project; a selected build resolves only what it builds
# and what that depends on -- the component CIs build their one released
# package against a workspace that holds no other checkouts. Computed
# once, used for the resume decisions and for publication.
CLOSURE=()
declare -A _in_closure=()
_lv_visit_closure() {
  local project="$1" dependency
  [[ -n "${_in_closure[$project]:-}" ]] && return
  _in_closure[$project]=1
  while read -r dependency; do _lv_visit_closure "$dependency"; done < <(lv_dependencies "$project")
  CLOSURE+=("$project")
}
for project in "${PROJECTS[@]}"; do _lv_visit_closure "$project"; done
for project in "${CLOSURE[@]}"; do
  if [[ "$(lv_kind "$project")" == git ]] && [[ -z "$(lv_commit_row "$project")" ]]; then
    echo "Error: $SOURCES/$project is not a Git checkout with a commit" >&2
    exit 1
  fi
done
MANIFEST="$(mktemp)"
lv_compute_manifest "$MANIFEST" "${CLOSURE[@]}"
version_of() {
  awk -F'\t' -v p="$1" '$1 == p { print $3; exit }' "$MANIFEST"
}
if [[ -n "$EMIT_MANIFEST" ]]; then
  mkdir -p "$(dirname "$EMIT_MANIFEST")"
  : > "$EMIT_MANIFEST"
  for project in "${PROJECTS[@]}"; do
    awk -F'\t' -v p="$project" '$1 == p' "$MANIFEST" >> "$EMIT_MANIFEST"
  done
fi

SUDO=(sudo)
if (( EUID == 0 )); then
  SUDO=()
fi

if [[ "$INSTALL" == true ]]; then
  command -v mk-build-deps >/dev/null && dpkg -s equivs >/dev/null 2>&1 \
    || { echo "Error: --install needs devscripts and equivs" >&2; exit 1; }
  "${SUDO[@]}" true
fi

mkdir -p "$OUT"
[[ -n "$RESUME" ]] && mkdir -p "$OUT/restored"

# Downloads the tarballs debian/$1/upstream pins as the .orig tarballs of
# $2 $3, unless they are there already, and checks each one: its SHA-256 and
# its minisign signature with the pinned key. The line named orig is the main
# tarball, each other line a component of its name.
fetch_upstream() {
  local pins="$PACKAGING/debian/$1/upstream" source="$2" upstream="$3"
  local key name url sha256 file
  key="$(awk '$1 == "minisign-key" { print $2 }' "$pins")"
  command -v minisign >/dev/null || { echo "Error: $1 needs minisign to check its tarballs" >&2; exit 1; }
  while read -r name url sha256; do
    [[ -z "$name" || "$name" == \#* || "$name" == minisign-key ]] && continue
    file="$OUT/${source}_$upstream.orig.tar.gz"
    [[ "$name" == orig ]] || file="$OUT/${source}_$upstream.orig-$name.tar.gz"
    if ! echo "$sha256  $file" | sha256sum --check --quiet --status 2>/dev/null; then
      curl -fsSL -o "$file" "$url"
      echo "$sha256  $file" | sha256sum --check --quiet
    fi
    curl -fsSL -o "$file.minisig" "$url.minisig"
    minisign -Vq -P "$key" -m "$file" -x "$file.minisig"
    rm -f "$file.minisig"
  done < "$pins"
}

# Unpacks the tarballs fetch_upstream left, the components into directories
# of their names, as dpkg-source unpacks them.
unpack_upstream() {
  local project="$1" source="$2" upstream="$3" tree="$4" name
  mkdir -p "$tree"
  tar -xzf "$OUT/${source}_$upstream.orig.tar.gz" -C "$tree" --strip-components=1
  while read -r name _; do
    [[ -z "$name" || "$name" == \#* || "$name" == minisign-key || "$name" == orig ]] && continue
    mkdir -p "$tree/$name"
    tar -xzf "$OUT/${source}_$upstream.orig-$name.tar.gz" -C "$tree/$name" --strip-components=1
  done < "$PACKAGING/debian/$project/upstream"
}

# Installs the binary packages just built for $source $version.
install_built() {
  [[ "$INSTALL" == true ]] || return 0
  local debs=() deb
  while read -r deb; do
    [[ "$deb" == *-dbgsym_* ]] || debs+=("$deb")
  done < <(dcmd --deb "$OUT/${source}_${version}_$(dpkg-architecture -qDEB_HOST_ARCH).changes")
  "${SUDO[@]}" apt-get install --yes --reinstall "${debs[@]}"
}

# A reusable package set of the last publication: install its binaries and
# take its files over into out/debian/restored for publication.
resume() {
  local project="$1" source="$2" version="$3" rdir="$RESUME/$1"
  [[ -d "$rdir" ]] || return 1
  # apt accepts a .deb argument only by a path that names a file
  # unambiguously — absolute, or ./ or ../ relative — so whatever
  # --resume was given, the binaries enter the install absolutely.
  rdir="$(cd "$rdir" && pwd)"
  [[ -f "$rdir/${source}_${version}.dsc" ]] || return 1
  local debs=() deb
  shopt -s nullglob
  # Every binary of the source at exactly the version the manifest calls
  # for, whatever the binary packages are named: a source's binaries do
  # not carry the source's name necessarily (titanium-ghostty-vt's only
  # binary is titanium-ghostty-vt-dev, for example).
  for deb in "$rdir"/*_"${version}"_*.deb; do
    [[ "$deb" == *-dbgsym_* ]] || debs+=("$deb")
  done
  shopt -u nullglob
  (( ${#debs[@]} > 0 )) || { echo "Error: $rdir has the source of $source $version but no binaries" >&2; exit 1; }
  if [[ "$INSTALL" == true ]]; then
    # resume runs as an if condition, where set -e is suspended: a failed
    # install must fail the build here, at its cause, not at the first
    # package that needed these binaries.
    if ! "${SUDO[@]}" apt-get install --yes --reinstall "${debs[@]}"; then
      echo "Error: installing the reused binaries of $source $version failed" >&2
      exit 1
    fi
  fi
  mkdir -p "$OUT/restored"
  cp -a "$rdir"/. "$OUT/restored"/
  return 0
}

for project in "${PROJECTS[@]}"; do
  src="$SOURCES/$project"
  packaging="$PACKAGING/debian/$project/debian"
  changelog="$packaging/changelog"

  native=false
  if [[ "$(cat "$packaging/source/format" 2>/dev/null)" == "3.0 (native)" ]]; then
    native=true
  fi
  released=false
  if [[ -f "$PACKAGING/debian/$project/upstream" ]]; then
    released=true
  fi

  source="$(dpkg-parsechangelog -l "$changelog" -S Source)"
  changelog_version="$(dpkg-parsechangelog -l "$changelog" -S Version)"
  upstream="${changelog_version%-*}"
  if [[ "$upstream" != "${VERSIONS[$project]}" ]]; then
    echo "Error: $project's changelog is at $changelog_version, versions says ${VERSIONS[$project]}" >&2
    exit 1
  fi

  version="$(version_of "$project")"

  echo
  echo "==> [$project] $source $version"

  # A previously published package set of exactly this version is reused.
  if [[ -n "$RESUME" ]] && resume "$project" "$source" "$version"; then
    echo "==> [$project] reused"
    continue
  fi

  if [[ "$INSTALL" == true ]]; then
    (cd "$OUT" && "${SUDO[@]}" mk-build-deps -i -r \
      -t "apt-get --yes --no-install-recommends" "$packaging/control")
  fi

  if [[ "$released" == true ]]; then
    tree="$OUT/$source-$upstream"
    rm -rf "$tree"
    fetch_upstream "$project" "$source" "$upstream"
    unpack_upstream "$project" "$source" "$upstream" "$tree"
    cp -a "$packaging" "$tree/debian"
    (cd "$tree" && DEBEMAIL="$(dpkg-parsechangelog -l debian/changelog -S Maintainer)" \
      dch --newversion "$version" --distribution UNRELEASED "Package the inputs of this snapshot.")
    (cd "$tree" && dpkg-buildpackage -us -uc)
    rm -rf "$tree"
    install_built
    echo "==> [$project] OK"
    continue
  fi

  if [[ "$native" == true ]]; then
    tree="$OUT/$source-$version"
    rm -rf "$tree"
    mkdir -p "$tree"
    cp -a "$packaging" "$tree/debian"
    # Payload the debian/ directory references outside itself, such as the
    # keyring package's keys/ or the release package's os-release.d/.
    for sibling in "$PACKAGING/debian/$project"/*; do
      [[ -e "$sibling" ]] || continue
      name="$(basename "$sibling")"
      [[ "$name" == debian ]] && continue
      cp -a "$sibling" "$tree/$name"
    done
    (cd "$tree" && DEBEMAIL="$(dpkg-parsechangelog -l debian/changelog -S Maintainer)" \
      dch --newversion "$version" --distribution UNRELEASED \
          "Snapshot of the packaging inputs $(printf '%s' "$version" | sed "s/.*+t/+t/").")
    (cd "$tree" && dpkg-buildpackage -us -uc)
    rm -rf "$tree"
    install_built
    echo "==> [$project] OK"
    continue
  fi

  # The snapshot's upstream part: the orig tarball, the source tree and the
  # .changes all carry it, so dch finds the tree under the name it expects
  # and dpkg-source the tarball it hashes.
  upstream="${version%%-*}"
  tree="$OUT/$source-$upstream"
  rm -rf "$tree"
  git -C "$src" archive --prefix="$source-$upstream/" -o "$OUT/${source}_$upstream.orig.tar" HEAD
  # Trees the project fetches rather than tracks, such as a pinned library's
  # sources, are taken from the checkout's working tree.
  vendor="$PACKAGING/debian/$project/vendor"
  if [[ -f "$vendor" ]]; then
    paths=()
    excludes=(--exclude=.git)
    while read -r path; do
      [[ -z "$path" || "$path" == \#* ]] && continue
      if [[ "$path" == !* ]]; then
        excludes+=("--exclude=${path#!}")
      elif [[ -d "$src/$path" ]]; then
        paths+=("$path")
      else
        echo "Error: $src/$path is missing; fetch it first" >&2
        exit 1
      fi
    done < "$vendor"
    tar -rf "$OUT/${source}_$upstream.orig.tar" -C "$src" "${excludes[@]}" \
      --owner=0 --group=0 --numeric-owner --transform="s|^|$source-$upstream/|" "${paths[@]}"
  fi
  xz -T0 -f "$OUT/${source}_$upstream.orig.tar"
  tar -xf "$OUT/${source}_$upstream.orig.tar.xz" -C "$OUT"
  # An older commit may still carry its own debian/.
  rm -rf "$tree/debian"
  cp -a "$packaging" "$tree/debian"
  # A snapshot sorts before the release it leads up to, which dch only
  # writes when forced.
  (cd "$tree" && DEBEMAIL="$(dpkg-parsechangelog -l debian/changelog -S Maintainer)" \
    dch --force-bad-version --newversion "$version" --distribution UNRELEASED \
      "Snapshot of commit $(git -C "$src" rev-parse HEAD).")

  (cd "$tree" && dpkg-buildpackage -us -uc)
  rm -rf "$tree"
  install_built

  echo "==> [$project] OK"
done
