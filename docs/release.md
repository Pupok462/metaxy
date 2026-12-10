# Release status and checklist

## Current status

Metaxy is an early source release under **GPL-3.0-only**. There is no signed,
notarized public installer. Local builds/packages use ad-hoc signing. Offline
tests and synthetic UI fixtures do not certify a real call, every provider,
installation on a clean Mac or experimental native-driver acceptance.

## Verify a source release

1. Keep version/build values centralized in `VoiceLabSource/build.sh`.
2. Run `make verify`, `VOICE_LAB_ASR_RUNTIME_OPTIONAL=1 make build`, and `make test`
   from a clean source export. Supply a separately reviewed runtime to test local
   ASR. Keep active user sessions intact using a separate `VOICE_LAB_BUILD_APP`.
3. Inspect explicit staging: `git status`, `git diff --cached`, `git ls-files`.
   Run an additional credential scan; the built-in pattern check is a guardrail.
4. Preserve [licenses and notices](../THIRD_PARTY_NOTICES.md), including BlackHole
   source hashes and [test-audio provenance](audio-fixtures.md).
5. Before a public push, the owner reviews the exact content, account, repository,
   visibility and license. Do not export private archives, logs or old recordings.
6. After publishing, verify the actual GitHub Actions run and private vulnerability
   reporting. A workflow file on disk is not evidence of a completed remote run.

## Prepare a local installer

For the complete Apple Silicon source installer, run `bash install.sh --prepare-only`
or `make complete-installer`. It downloads SHA-256-pinned runtime/model inputs,
bundles Python and media dependencies, runs `make verify`, `make build`, and
`make test`, and creates a package with the mandatory default driver. The runtime
manifest is checked both before packaging and in the expanded package. The command
prints the output directory and leaves installed apps/audio services intact.
Without `--prepare-only`, installation requests administrator approval and refuses
to replace an active Metaxy process. See [installation](install.md).

The following smaller workflow is retained for developer/custom-runtime packages.

`make installer` / `make release` builds the app and the default BlackHole-derived
GPL driver as two components. It does not install them or restart audio services
on the build Mac. Matching driver source is included inside the package and as a
sidecar. The **matching application source archive, LICENSE and third-party
notices are now supplied beside the package**. The app bundle also contains its
license/notices. The packager checks that source build inputs match the signed
app before creating the source archive. Distribute the whole matching set.
Swift sources are not installed into `/Applications`; this is a payload layout,
not a proprietary license. `make developer-release` creates a source-inclusive
app development ZIP. The experimental native driver is explicit opt-in and is
not the public binary release default.

## Before offering a binary download

- Complete Developer ID signing, hardened runtime/notarization and package signing.
- Review every supplied ASR binary/model and its redistribution obligations;
  local runtime discovery is not license clearance. The source-only snapshot
  deliberately excludes these external binaries/models.
- Provide corresponding source and build inputs for the exact app and driver
  binaries, including changes to any redistributable runtime components.
- Validate install, update, uninstall/rollback on a clean Mac and an authorized
  real call with the supported applications and devices. Run graphical UI checks
  for floating/docked/corner controls, Reduce Motion and material behavior.
- Record what passed, what was skipped, exact hashes and hardware/macOS coverage.
  Publish no unsupported compatibility, latency or voice-cloning promises.

See [virtual microphone](virtual-microphone.md), [privacy](privacy.md), and
[contributing](../CONTRIBUTING.md).
