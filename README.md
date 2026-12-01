# packaging

Centralized Debian packaging for the Titanium desktop. The component
repositories carry no packaging of their own; it all lives here.

- `versions` lists each project's upstream version.
- `debian/<project>/debian/` is the `debian/` directory of that project's
  Debian source package.
- `debian/build.sh` builds every package, in dependency order.
- `debian/publish.sh` lays the built packages out as a suite of an APT
  repository and writes its indexes.
- `debian/libversion.sh` derives each package's snapshot version and build
  fingerprint; `debian/fingerprint.sh` and `debian/commits.sh` are its CI
  entry points, and `debian/build-env.txt` pins the build container.

The live ISO is assembled and released by the
[main distribution repository](https://github.com/TitaniumOS/titanium),
which consumes the archive this repository builds.

Distribution runs entirely on GitHub infrastructure: Actions build the
packages, Pages hosts the public APT repository, Releases keep the
versioned package snapshots, and the built-in workflow token signs them
into place. Nothing external is involved.

## Debian

Check out the projects next to this repository, under their repository names:

```
titanium-toolkit/
titanium-framework/
...
packaging/
```

Install the build tools, then build:

```shell
sudo apt install devscripts equivs --no-install-recommends
debian/build.sh --install               # every package, in dependency order
debian/build.sh titanium-core settings  # just these
```

Packages are built in the order of the Build-Depends and Depends in their
control files. With `--install`, each package's build dependencies are
installed first and the package itself afterwards, so the next one can build
against it; without it, those must already be installed.

Each package is built from its checkout's committed HEAD, as a
`3.0 (quilt)` source package with a `.orig.tar.xz` exported by `git archive`.
A `debian/<project>/vendor` file names untracked trees of the checkout that go
into that tarball as well, such as the Skia sources titanium-toolkit's
`scripts/fetch-skia.sh` fetches; a line starting with `!` leaves a path out.
Source and binary packages land in `out/debian/`.

titanium-ghostty-vt, libghostty-vt as a static library that only
titanium-terminal's build uses, has no checkout: it is built from the release
tarballs that `debian/titanium-ghostty-vt/upstream` pins by SHA-256, their
signatures checked with minisign. Its names and paths are its own, so a
distribution's libghostty-vt can be installed beside it. The build needs
`curl`, `minisign` and Zig 0.17 on `PATH`;
`debian/titanium-ghostty-vt/fetch-zig.sh` downloads the pinned Zig and checks
it.

`debian/publish.sh trixie-nightly repo/` lays those packages out as the
`trixie-nightly` suite of an APT repository under `repo/`; `--key FPR` signs
it with that key (signing is the only way the script produces `InRelease`
and `Release.gpg`), `--manifest F` places the build manifest inside the
suite.

## Snapshot versions, fingerprints and reuse

A snapshot version names the exact inputs that produced the package:
`1.0~git<stamp>.<commit>-1+t<pkg8>` for a project built from its checkout,
`1.0.1-1+t<pkg8>` for one built from pinned release tarballs, and
`1.0+t<pkg8>` for a native package. The `<pkg8>` suffix covers the
project's packaging tree, its pins, the toolchain (the pinned container of
`debian/build-env.txt`, the build script, the environment) and the exact
versions of the Titanium packages it builds against — so an ABI-relevant
dependency change produces a new version, and a package is never overwritten
with different content under the same version.

Each project also has a build fingerprint over the same inputs plus its
source revision and its dependencies' fingerprints. CI computes the manifest
of the current inputs (`debian/fingerprint.sh`), compares it with the
published one, and restores every package whose fingerprint matches from the
last published snapshot, installing it instead of compiling it again
(`debian/build.sh --resume`). A change to Calculator rebuilds Calculator and
the metapackage that names it; a change to the toolkit rebuilds the toolkit
and everything that links it. When no input changed, nothing builds at all.

## The APT repository

The workflow in `.github/workflows/build.yml` builds and publishes, in this
order: it resolves the component revisions and the reuse plan, builds or
restores every package for amd64, assembles the repository, signs it,
verifies the signature against the committed public keyring and the expected
fingerprint, verifies the package set resolves, installs the desktop in a
clean system, publishes the signed repository to GitHub Pages, publishes the
versioned package snapshot to GitHub Releases, and verifies the deployed
archive through normal APT. An unsigned repository fails the run; it is
never published or consumed.

- Address: `https://titaniumos.github.io/packaging` (GitHub Pages of this
  repository). Consumers reference it through the
  `titanium-desktop` metapackage's `debian/titanium.sources`, which
  `Signed-By` pins to the keyring package.
- Suite: `trixie-nightly` (Debian 13 trixie base), `main` component,
  `amd64` binaries plus the sources.
- Retention: the Pages archive holds the currently supported package set —
  one version per package, no debug symbols, no build logs. Each publish
  also creates a `packages-<build>` release with the full pool and metadata
  of that build, which later builds restore reusable packages from.

### The signing key

The archive is signed by `Titanium Archive <archive@titanium.invalid>`,
ed25519, fingerprint `7A1C 9F9D 27AD 71B1 7CD0 C935 B1C6 B421 18EF 4D7F`.
The public key is committed in
`debian/titanium-archive-keyring/keys/` and distributed by the
`titanium-archive-keyring` package; every reference to the archive uses
`Signed-By` with it. The private key exists only as the `APT_SIGNING_KEY`
secret of this repository — GitHub Actions holds the only copy, and the CI
refuses to sign, and therefore to publish, without it. It imports the key
into an ephemeral home, asserts its fingerprint is exactly the committed
public key's, signs with that key, and verifies the result against the
committed keyring.

Rotation policy: before this repository's first publication the key was
rotated once, because the previous key's private half had been generated
inside a development workspace. Should the key ever need rotating again —
compromise, or the owner deciding to — the procedure is: generate a fresh
ed25519 key in an isolated temporary GnuPG home, pipe the armored private
key directly into `gh secret set APT_SIGNING_KEY --repo TitaniumOS/packaging`
without storing it anywhere else, replace the committed public key and every
fingerprint reference (the keyring package, the website, the documentation),
bump `titanium-archive-keyring`, and republish. **No offline backup of the
private key exists**; if the secret is lost, rotation with a full archive
republication is the recovery path. There is no revocation certificate on
file — generating one alongside the next rotation is recommended.

## Required secrets

`APT_SIGNING_KEY` — the ASCII-armored secret key of the archive signing
key above, as a repository secret. It is configured; without it the
publication pipeline fails by design. It is the only secret the
repository needs.

## Releasing a version

Change the project's line in `versions` and add a matching entry to its
`debian/changelog` with `dch`.

A distribution release — the number the ISO and its release carry — has
one source: the `VERSION`, `VERSION_ID` and `PRETTY_NAME` of
`debian/titanium-release/os-release.d/usr/lib/os-release`, which the
`titanium-release` package installs as the system's os-release (and whose
`VERSION_CODENAME=trixie` keeps the Debian package suites and the
installer's medium selection working). To cut a release, set that file to
the release's number, publish the archive, and dispatch the ISO release
of the same number: the ISO workflow verifies the archive's
`titanium-release` agrees with the release it is asked to cut, and
refuses otherwise. Debian's own identity stays where the diversion put
it, `/usr/lib/os-release.debian`, and is what the Settings page shows as
the base system.

The shared Titanium wordmark — `/usr/share/titanium/wordmark.png`,
installed by `titanium-release` — is the exact transparent crop of the
supplied metallic wordmark master, without resampling; the boot theme
carries its own pre-filtered copy of the same artwork (Plymouth scales
bilinearly, so its asset is pre-averaged; see its repository). Both
derive from the one supplied master, and no repository redraws the mark.

## License

Each package's licence is in its `debian/copyright`.
