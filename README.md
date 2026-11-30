# packaging

Centralized Debian packaging for the Titanium desktop. The component
repositories carry no packaging of their own; it all lives here.

- `versions` lists each project's upstream version.
- `debian/<project>/debian/` is the `debian/` directory of that project's
  Debian source package.
- `debian/build.sh` builds every package, in dependency order.
- `debian/publish.sh` lays the built packages out as a suite of an APT
  repository and writes its indexes.

The live ISO is assembled and released by the
[main distribution repository](https://github.com/TitaniumOS/titanium),
which consumes the archive this repository builds.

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
Source and binary packages land in `out/debian/`. With `--snapshot`, each
package is versioned after its checkout's commit, such as
`1.0~git20261020120000.1a2b3c4-1`. The `~` puts snapshots before the release
in `versions`, so it should name the next release, not the last one.

titanium-ghostty-vt, libghostty-vt as a static library that only
titanium-terminal's build uses, has no checkout: it is built from the release
tarballs that `debian/titanium-ghostty-vt/upstream` pins by SHA-256, their
signatures checked with minisign. Its names and paths are its own, so a
distribution's libghostty-vt can be installed beside it. The build needs
`curl`, `minisign` and Zig 0.17 on `PATH`;
`debian/titanium-ghostty-vt/fetch-zig.sh` downloads the pinned Zig and checks
it.

`debian/publish.sh trixie-nightly repo/` lays those packages out as the
`trixie-nightly` suite of an APT repository under `repo/`; `--sign` signs it
with the default GnuPG key.

## APT repository

CI builds snapshots of every package on every push and nightly, and publishes
them; titanium-webkit, which takes hours to build, is rebuilt only when its
commit or its packaging changes. The archive's suites and its signing key:

- Signing key: `Titanium Archive <archive@titanium.invalid>`, ed25519,
  fingerprint `9961 B5B1 1288 CE9C 0A14 E34A BFF8 5D81 234C A9AC`.
  The public key is distributed by the `titanium-archive-keyring` package
  and committed in `iso`-independent form in this repository's
  `debian/titanium-archive-keyring/keys/`.
- Suite: `trixie-nightly` (Debian 13 trixie base).

Until the archive's public hosting is configured, the repository built by CI
is published as the `titanium-debian-13` artifact of the build workflow; the
release ISO workflow of the main repository can consume it directly.

### Required secrets

The publication pipeline is fully prepared but needs two pieces of
configuration that only the project owner can provide:

1. `APT_SIGNING_KEY` — the ASCII-armored secret key of the archive signing
   key above, as a repository secret. Generate and set it once:

   ```shell
   gpg --batch --passphrase '' --quick-gen-key "Titanium Archive <archive@titanium.invalid>" ed25519 sign 0
   gpg --batch --passphrase '' --armor --export-secret-keys archive@titanium.invalid \
     | gh secret set APT_SIGNING_KEY --repo TitaniumOS/packaging
   ```

   The matching public key must be the one committed in
   `debian/titanium-archive-keyring/keys/`. The install check refuses to run
   against an unsigned repository, so nothing is ever published or consumed
   without signature verification.

2. `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` — a Cloudflare
   R2 bucket (created as `titanium-deb`) for hosting the archive at
   `https://titaniumos.github.io/debian` (or a domain of the owner's choice;
   the URL lives in `debian/titanium-desktop/debian/titanium.sources` and the
   main repository's ISO configuration). When these are not set, publication
   is skipped and the repository stays available as the workflow artifact.

## Releasing a version

Change the project's line in `versions` and add a matching entry to its
`debian/changelog` with `dch`.

## License

Each package's licence is in its `debian/copyright`.
