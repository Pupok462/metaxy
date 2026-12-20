# Release status and checklist

## Current status

Metaxy is an early source release under **GPL-3.0-only**. There is no signed,
notarized public installer. Local builds/packages use ad-hoc signing. Offline
tests and synthetic UI fixtures do not certify a real call, every provider,
installation on a clean Mac or experimental native-driver acceptance.

## Consolidated candidate — 2026-12-20

Metaxy 0.15.1 (141) combines immutable call transcripts and optional language
practice, compact same-speaker paragraphs, local Silero VAD for delayed original
audio, the smaller service Python bundle, credential/backend lifecycle fixes,
held ElevenLabs own-voice completion and the completed file-processing fixes.
User-managed ASR tools can remain outside the compact application bundle.
The independent experimental-driver work is excluded from this candidate.

This exact candidate passed `make verify`, `make build` and `make test`: 12,249
native checks, 250 Python tests (one skipped), and 32 infrastructure checks.
Isolated native UI fixtures passed 26 call/transcript checks, 31 file-page
checks and credential expiry set/clear/status checks. The compact bundle
resolved an existing external Whisper/sherpa runtime and local ASR model.
The source and signed app build-input manifests matched.
Real provider, live-call, remote-party audio, device and clean-Mac checks have not
been repeated for this version. Earlier checks below remain historical evidence.

## Earlier verification snapshot — 2026-12-11

Build 128 combines the file-processing fixes from 127, the current Orbiz/caption
material and white English captures, the faster 16-second guided tour, and the
experimental native driver's consumed WriteMix buffer correction. The standard
installer continues to use the BlackHole-derived driver. The native correction
has offline regression coverage; its long hardware acceptance remains pending.

The [release workflow](../.github/workflows/ci.yml) runs `make verify`, `make build`
and `make test` on macOS, prepares the pinned model-free Python runtime, verifies
the app/driver package and corresponding sources, and runs the experimental
driver's release, address/undefined and thread-sanitizer suites. Successful runs
retain the exact development app, package, matching sources and native test
reports as GitHub Actions artifacts for 14 days. These are ad-hoc development
artifacts, not a signed/notarized public binary release.

Build 127 passed 11,960 native self-checks and 200 Python tests (one skipped)
locally. Its native file checks covered rerunning a completed job with changed
options, soft and burned subtitles, and an Apple-voice dub of a short synthetic
video. Translation now checks source-fragment coverage and no longer asks the
model to shorten text for subtitle timing. This does not establish translation
quality for every model or long-file/provider acceptance.

### Earlier call and installation checks

Build 125 passed the local source checks, 11,956 native self-checks and 196 Python
tests (one skipped), including capture-gap and eight-minute clock-drift regressions. Its
model-free app/runtime/driver package was verified locally. Build 125 also
passed both source and macOS checks in [GitHub CI](https://github.com/Pupok462/metaxy/actions/runs/48609753215),
including package/source verification; the CI development environment
skipped nine Python tests. The local model-free package was separately verified
with portable service Python and the default virtual microphone.

The public install command previously built and tested build 119 and prepared its
package. Installation stopped at administrator authentication; the same package
was then installed through macOS Installer. A complete one-command installation
of the next verified candidate is still pending.

A solo Zoom check on build 121 detected the call and its end, and captured
nonzero audio for more than four minutes. A Bluetooth microphone disconnected
near the end and recording stopped with a capture failure. Build 122 adds durable
failure details and offline regression coverage. After Keychain approval, a
342-second solo Zoom check on build 122 received microphone input and provider
audio and ended automatically when the meeting closed. Its original recording
failed near 138 seconds with overlapping microphone timestamps. Build 123 corrects accumulated
clock rounding and passes offline regression coverage. Its live repeat failed at
143 seconds: a capture gap merged two partial incoming audio spans and lost their
timestamps. Build 124 keeps these spans separate. A 276.5-second solo Zoom repeat
completed its original recording without capture errors, with monotonic clocks on
both tracks, and stopped automatically when the meeting ended. The microphone
track contains audio; the incoming track is silent in this solo call. Provider
audio returned during the initial translation phase; most of the repeat used the
original outgoing route. Remote-party audibility, intelligible translated speech
and a complete live first-use pass remain unverified.

Native UI checks also confirmed microphone dictation to the clipboard, manual
paste into a text editor, and access to saved call reviews from recording
settings. A previous call can be selected and navigation returns correctly.
Automatic dictation insertion and its global shortcut remain separate checks.

## Verify a source release

1. Keep version/build values centralized in `VoiceLabSource/build.sh`.
2. Run `make verify`, `make build`, and `make test`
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

For the model-free Apple Silicon source installer, run `bash install.sh --prepare-only`
or `make app-installer`. It downloads SHA-256-pinned portable Python only, runs `make verify`, `make build`, and
`make test`, and creates a package with the mandatory default driver. The runtime
manifest is checked both before packaging and in the expanded package. The command
prints the output directory and leaves installed apps/audio services intact.
Without `--prepare-only`, installation requests administrator approval and refuses
to replace an active Metaxy process. See [installation](install.md).

The following workflow is retained for developer/custom-runtime packages.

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
- Review portable Python and its component licenses/source obligations. Optional
  custom packages with supplied ASR tools/models require their own review; the
  default installer and source export exclude those binaries/models.
- Provide corresponding source and build inputs for the exact app and driver
  binaries, including changes to any redistributable runtime components.
- Validate install, update, uninstall/rollback on a clean Mac and an authorized
  real call with the supported applications and devices. Run graphical UI checks
  for floating/docked/corner controls, Reduce Motion and material behavior.
- Record what passed, what was skipped, exact hashes and hardware/macOS coverage.
  Publish no unsupported compatibility, latency or voice-cloning promises.

See [virtual microphone](virtual-microphone.md), [privacy](privacy.md), and
[contributing](../CONTRIBUTING.md).
