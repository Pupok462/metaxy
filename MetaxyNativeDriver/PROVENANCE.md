# Provenance

Original implementation written for this task, 2026. No BlackHole/MetaxyDriver
source, tests, icons or build scripts were read or copied into this tree. The
existing GPL component remains separate and its notices remain in legacy packages.
No assertion of formal legal clean-room status or license clearance is made.
Copyright (c) 2026 Vladimir Novikov. Licensed under GPL-3.0-only; see the
standalone LICENSE. The source license does not certify runtime acceptance.

Inputs: docs/own-driver/01–12 requirements/design supplied by owner; installed
Apple SDK headers AudioServerPlugIn.h, AudioHardwareBase.h, CFPlugInCOM.h (ABI,
constants, signatures); Apple documentation:
- https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in
- https://developer.apple.com/documentation/coreaudio/audioserverplugindriverinterface
- https://developer.apple.com/documentation/audiodriverkit/creating-an-audio-device-driver
- https://developer.apple.com/documentation/coreaudio/audiohardwareioprocstreamusage
- https://developer.apple.com/documentation/avfaudio/avaudioinputnode
- https://developer.apple.com/documentation/avfaudio/avaudioengine/inputnode
No sample implementation downloaded. C++ standard library, system CoreAudio,
CoreFoundation, mach clock, clang and macOS packaging tools are build dependencies.
Python standard library is tooling only. NativeConversion uses Apple's system
AVFoundation/AVFAudio and AudioToolbox as a separate client test executable;
the HAL bundle does not link them. No vendored third-party code/assets.

Per-file ledger: SourceManifest.json lists every shipped source with SHA-256.
All include/, src/, tests/, tools/, resources/, build.py and Markdown files in this
tree are original task output except API identifiers/declarations required by
Apple's ABI; the Info.plist includes Apple-defined keys and UUID type identifier.
Tests generate synthetic finite PCM and adversarial bit patterns in isolated
processes, never record a microphone/call. Build reports contain metadata only.

## Maintained native QA and lifecycle sources

`qa/` contains the original native collectors, evaluators, ownership protocol,
coverage/RSS accounting and focused controls previously retained as task evidence.
The final C++ clients are maintained directly; no historical derivation scripts
are needed at build or execution time. `qa/PROVENANCE.md` and
`qa/TestedDerivedSources.json` describe their origin and historical source hashes.
Those hashes are provenance, not a claim that a new build passed native tests.
`qa/coverage-revision-03/TIMING-OWNERSHIP.md` is part of the source inputs.

`N05-CONTRACT.md`, `tools/NativePluginABI.mm`, `tools/NativeFormatRejection.mm`,
`tools/n05_report.py` and its focused controls separate N05 callback errors from
client acknowledgements without changing the driver. `tools/lifecycle/` contains
original N07 sleep/wake clients, controller, preparation tooling,
protocol, timing/ownership proof and offline controls. They use Apple public ABI;
no GPL implementation, tests or build scripts are imported. Runtime source/image
identities and staging policy are explicit external bindings, not historical
binary defaults. N07 requires an explicit reviewed standard-account policy
(username, UID, GID and home), verifies the selected local non-admin identity
without provisioning/login/TCC changes, and preserves the separately bound
owner session. A GUI or microphone grant is not proved by an account tuple;
the same-spawn awake smoke is mandatory before scheduled sleep.

Every file in both trees enters the same complete standalone SourceManifest via
`resources/provenance.json`. Generated configurations, binaries, packages, logs,
reports and private process/account observations remain outside this source tree.
No execution dependency on a task result directory is required. Integrating QA
changes the all-input source identity; regenerate bindings from the resulting
final build and retain prior evidence under its original identities.

2026-12-11: consumed WriteMix clearing and fake-host partial-refill regression
were written from the local Apple SDK's in-place IO contract and our retained
synthetic native failure evidence. Web search returned snippets from BlackHole,
Background Music and other drivers during diagnosis; no third-party source,
tests or build scripts were imported. No formal clean-room claim is made.
