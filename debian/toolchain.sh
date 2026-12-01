#!/usr/bin/env bash
# The toolchain fingerprint of the package build environment: the pinned
# build container, the build script and the package set installed into the
# container. A change to any of them is a deliberate toolchain change that
# rebuilds every package and bumps every snapshot version.
#
# The image reference comes from debian/build-env.txt; the digest is
# pinned there so trixie's moving tag cannot silently change the build
# environment between runs.
set -Eeuo pipefail
PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

{
  echo "arch ${LV_ARCH:-amd64}"
  sed -n 's/^image: //p' "$PACKAGING/debian/build-env.txt"
  echo "build-sh $(sha256sum "$PACKAGING/debian/build.sh" | cut -d' ' -f1)"
  echo "libversion $(sha256sum "$PACKAGING/debian/libversion.sh" | cut -d' ' -f1)"
  echo "build-env $(sha256sum "$PACKAGING/debian/build-env.txt" | cut -d' ' -f1)"
} | sha256sum | cut -d' ' -f1
