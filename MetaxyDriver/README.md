# Metaxy virtual microphone

An independently branded, two-channel macOS HAL plug-in built from BlackHole
v0.7.1. This directory, including local scripts and artwork sources, is licensed
under **GPL-3.0-only**; see [LICENSE](LICENSE) and [UPSTREAM.md](UPSTREAM.md).
This license applies to the driver component, not to other repository directories.

Requires macOS, Python 3 and Xcode command-line tools. No third-party packages,
network downloads, app sources, Apple signing credentials or installed driver
are needed to build and test:

```sh
python3 build.py build --output ./dist/build
python3 build.py package --output ./dist/package
```

Use a fresh output directory for each command, or omit `--output` to create a
timestamped directory under `dist/`. Existing artifacts are never overwritten.

The first command builds `Between.driver` (arm64 + x86_64), creates a matching
`MetaxyDriver-0.1.0-source.tar.gz`, verifies the signature and runs a test host
against the actual plug-in: factory, identifiers, stereo format, ring wrap,
silence after producer stops and repeated start/stop. It never registers the
driver with Core Audio. The second command also creates a standalone `.pkg`.
`METAXY_DRIVER_SIGN_IDENTITY` may specify a Developer ID Application certificate;
default signing is ad hoc for local development. Public installers additionally
need Developer ID Installer signing and notarization in the containing product.

## Installation and removal

The package installs `Between.driver` in `/Library/Audio/Plug-Ins/HAL` and the
matching source archive, GPL and provenance in
`/Library/Application Support/Metaxy/Driver`. Open the package in macOS Installer
and authorize it as an administrator. Close audio apps and restart the Mac
after installation or update. The package never kills `coreaudiod`, removes
BlackHole or changes the default audio devices. Select **Metaxy** as the
microphone in the calling app; select a physical mic inside Metaxy.

For removal, first stop calls, select a physical microphone in calling apps,
remove only `/Library/Audio/Plug-Ins/HAL/Between.driver` and restart the Mac.
The accompanying source can be kept or removed separately. Existing BlackHole
installations remain independent.

## Source correspondence

`build.py` uses an explicit source list and records SHA-256 hashes in
`SourceInputs.sha256` inside the binary. The same files are in the source archive.
The installer recipe here can reproduce the driver-only package without the
Metaxy app. Source is supplied alongside the binary rather than via a future
download promise. Local builds are not notarized releases; read the distribution
review in UPSTREAM.md before redistributing with a closed application.
