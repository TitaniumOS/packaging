#!/usr/bin/env bash
# Shared version and fingerprint library of the Titanium packaging.
#
# Sourced by debian/build.sh and debian/fingerprint.sh; both must derive
# exactly the same numbers from exactly the same inputs, so package reuse
# across CI runs is decided by one implementation.
#
# A package's snapshot version and its build fingerprint are both
# content-addressed over the inputs that produced it:
#
#   version       = base version + "+t<pkg8>", where pkg8 covers the
#                   project's packaging tree, its pins, the toolchain and
#                   the exact versions of the Titanium packages it builds
#                   against (so an ABI-relevant dependency change produces
#                   a new version, never an overwrite of an old one);
#   fingerprint   = sha256 over the source revision (or pins), the
#                   packaging tree, the toolchain and the fingerprints of
#                   its Titanium dependencies.
#
# A project whose fingerprint matches a previously published row was built
# from identical inputs and its published packages are reused; anything
# else is rebuilt. A change to one application therefore rebuilds only
# that application and what depends on it.
#
# Environment:
#   LV_PACKAGING   the packaging repository (required)
#   LV_COMMITS     file of "<project> <sha> <stamp> <short>" rows for the
#                  projects built from Git checkouts (required for those)
#   LV_TOOLCHAIN   the toolchain fingerprint (image digest, build script,
#                  build environment; required)

# ---------------------------------------------------------------- graph

lv_versions() {
  # PROJECT VERSION rows of the versions file.
  [[ -n "${LV_PACKAGING:-}" ]] || { echo "LV_PACKAGING is not set" >&2; exit 1; }
  while read -r project version; do
    [[ -z "$project" || "$project" == \#* ]] && continue
    echo "$project $version"
  done < "$LV_PACKAGING/versions"
}

lv_packages() {
  # The binary package names of a project, from its control file.
  awk '/^Package:/ { print $2 }' "$LV_PACKAGING/debian/$1/debian/control"
}

lv_dependencies() {
  # The other Titanium projects a project names in its Build-Depends or
  # Depends, each once, in versions-file order.
  local project="$1" word
  declare -A owner=()
  local p
  while read -r p _; do
    [[ -z "$p" || "$p" == \#* ]] && continue
    local pkg
    while read -r pkg; do owner["$pkg"]="$p"; done < <(lv_packages "$p")
  done < "$LV_PACKAGING/versions"
  awk '/^[A-Za-z-]+:/ { field = ($1 == "Build-Depends:" || $1 == "Build-Depends-Indep:" || $1 == "Depends:") }
       field { sub(/^[A-Za-z-]+:/, ""); gsub(/\([^)]*\)|\[[^]]*\]|<[^>]*>|[,|]/, " "); print }' \
    "$LV_PACKAGING/debian/$project/debian/control" \
    | tr -s ' \t' '\n' | while read -r word; do
        [[ -n "$word" ]] || continue
        [[ -n "${owner[$word]:-}" && "${owner[$word]}" != "$project" ]] && echo "${owner[$word]}"
      done | awk '!seen[$0]++'
}

lv_order() {
  # Every project in dependency order (dependencies first), keeping the
  # versions-file order among ties. Sets LV_ORDER as an array.
  local all=() project dependency
  while read -r project _; do all+=("$project"); done < <(lv_versions)
  LV_ORDER=()
  local -A state=()
  _lv_visit() {
    local project="$1" dependency
    [[ "${state[$project]:-}" == done ]] && return
    if [[ "${state[$project]:-}" == visiting ]]; then
      echo "Error: dependency cycle through $project" >&2
      exit 1
    fi
    state[$project]=visiting
    while read -r dependency; do _lv_visit "$dependency"; done < <(lv_dependencies "$project")
    state[$project]=done
    LV_ORDER+=("$project")
  }
  for project in "${all[@]}"; do _lv_visit "$project"; done
}

# ---------------------------------------------------------------- hashing

lv_file_hash() {
  # The content hash of a single file.
  sha256sum "$1" | cut -d' ' -f1
}

lv_tree_hash() {
  # A stable content hash of a directory: sorted relative paths and the
  # sha256 of each file's contents.
  (cd "$1" && find . -type f -printf '%P\n' | LC_ALL=C sort | while read -r file; do
    printf '%s\n%s\n' "$file" "$(sha256sum "$file" | cut -d' ' -f1)"
  done) | sha256sum | cut -d' ' -f1
}

# ---------------------------------------------------------------- kinds

lv_kind() {
  # git | native | released
  if [[ -f "$LV_PACKAGING/debian/$1/upstream" ]]; then echo released
  elif [[ "$(cat "$LV_PACKAGING/debian/$1/debian/source/format" 2>/dev/null)" == "3.0 (native)" ]]; then echo native
  else echo git
  fi
}

lv_changelog_field() {
  dpkg-parsechangelog -l "$LV_PACKAGING/debian/$1/debian/changelog" -S "$2"
}

lv_commit_row() {
  # "<sha> <stamp> <short>" of a git project's row in LV_COMMITS.
  awk -v p="$1" '$1 == p { print $2, $3, $4; exit }' "${LV_COMMITS:-/dev/null}"
}

# ---------------------------------------------------------------- versions

lv_pkg8() {
  # The 8-hex packaging fingerprint embedded in the version: packaging
  # tree, pins, vendor file, toolchain and the exact versions of the
  # Titanium dependencies, which are in $2 as "project<TAB>version" rows.
  local project="$1" rows="$2"
  {
    echo "project $project"
    echo "pkg $(lv_tree_hash "$LV_PACKAGING/debian/$project")"
    echo "pins $([[ -f "$LV_PACKAGING/debian/$project/upstream" ]] && lv_file_hash "$LV_PACKAGING/debian/$project/upstream" || echo -)"
    echo "vendor $([[ -f "$LV_PACKAGING/debian/$project/vendor" ]] && lv_file_hash "$LV_PACKAGING/debian/$project/vendor" || echo -)"
    echo "toolchain ${LV_TOOLCHAIN:?LV_TOOLCHAIN is not set}"
    [[ -n "$rows" ]] && sort "$rows" || true
  } | sha256sum | cut -c1-8
}

lv_version() {
  # The snapshot version of a project. $2 and $3 are the dependency
  # "project<TAB>version" and "project<TAB>fingerprint" row files of the
  # current pass; prints "<version> <pkg8>".
  local project="$1" dep_versions="$2" dep_fingerprints="$3"
  local kind version upstream rev pkg8
  kind="$(lv_kind "$project")"
  version="$(lv_changelog_field "$project" Version)"
  upstream="${version%-*}"
  rev="${version##*-}"
  pkg8="$(lv_pkg8 "$project" "$dep_versions")"
  case "$kind" in
    native)
      version="$upstream+t$pkg8" ;;
    released)
      version="$upstream-$rev+t$pkg8" ;;
    git)
      local row
      row="$(lv_commit_row "$project")"
      [[ -n "$row" ]] || { echo "Error: no commit row for $project in LV_COMMITS" >&2; exit 1; }
      read -r _ stamp short <<< "$row"
      version="$upstream~git$stamp.$short-$rev+t$pkg8" ;;
  esac
  echo "$version $pkg8"
}

lv_fingerprint() {
  # The build fingerprint of a project over its inputs, including the
  # fingerprints of its Titanium dependencies ($3, "project<TAB>fpr").
  local project="$1" kind="$2" dep_fingerprints="$3"
  {
    echo "project $project"
    case "$kind" in
      git)
        echo "commit $(lv_commit_row "$project" | cut -d' ' -f1)" ;;
      released)
        echo "pins $(lv_file_hash "$LV_PACKAGING/debian/$project/upstream")" ;;
      native)
        echo "native" ;;
    esac
    echo "pkg $(lv_tree_hash "$LV_PACKAGING/debian/$project")"
    echo "toolchain ${LV_TOOLCHAIN:?LV_TOOLCHAIN is not set}"
    [[ -n "$dep_fingerprints" ]] && sort "$dep_fingerprints" || true
  } | sha256sum | cut -d' ' -f1
}

# ---------------------------------------------------------------- manifest

lv_compute_manifest() {
  # Computes the manifest of the current inputs and writes it to $1:
  # a "# build" header and "<project><TAB>source<TAB>version<TAB>fingerprint"
  # rows in dependency order. Requires LV_ORDER to be set (lv_order).
  # Any project names after $1 limit the manifest to their rows -- the
  # dependency closure of a selected build; none means every project.
  local out="$1"; shift
  local project kind source version pkg8 fingerprint
  local -A wanted=()
  for project in "$@"; do wanted[$project]=1; done
  if (( ${#wanted[@]} == 0 )); then
    for project in "${LV_ORDER[@]}"; do wanted[$project]=1; done
  fi
  : > "$out"
  local work
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' RETURN
  for project in "${LV_ORDER[@]}"; do
    [[ -n "${wanted[$project]:-}" ]] || continue
    kind="$(lv_kind "$project")"
    source="$(lv_changelog_field "$project" Source)"
    # Only the project's own Titanium dependencies, in the order they were
    # resolved by this pass (their rows are complete already).
    : > "$work/deps.v" ; : > "$work/deps.f"
    while read -r dependency; do
      printf '%s\t%s\n' "$dependency" "$(cut -f3 "$work/$dependency.row" 2>/dev/null)" >> "$work/deps.v"
      printf '%s\t%s\n' "$dependency" "$(cut -f4 "$work/$dependency.row" 2>/dev/null)" >> "$work/deps.f"
    done < <(lv_dependencies "$project")
    read -r version pkg8 <<< "$(lv_version "$project" "$work/deps.v" "$work/deps.f")"
    fingerprint="$(lv_fingerprint "$project" "$kind" "$work/deps.f")"
    printf '%s\t%s\t%s\t%s\n' "$project" "$source" "$version" "$fingerprint" > "$work/$project.row"
    cat "$work/$project.row" >> "$out"
  done
}
