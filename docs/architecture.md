# Architecture

The application is built directly with Swift, AppKit and SwiftUI, using system frameworks for audio and capture. No separate server is required. Cloud providers are optional, externally billed services.

| Area | Implementation in `VoiceLabSource/Sources/` |
| --- | --- |
| Application & UI | `App.swift`, `StudioPanel.swift`, `StudioOrb.swift`, `OrbSurface.swift`, `RadialMenu.swift`, `OrbEdge.swift`, `OrbJelly.swift`, `OrbMeniscus.swift`, `StickyOrbGlass.swift`, `NotebookOrb.swift`, `OrbitMark.swift` |
| Session and state | `Session.swift`, `SessionModels.swift`, `CallRoutingDependencies.swift`, `MeetingDetection.swift`, `ShortcutConfiguration.swift` |
| Audio routes | `AudioBackend.swift`, `VirtualMicrophone.swift`, `IncomingCapture.swift`, `CloudAudio.swift`, `LiveMicControl.swift`, `OutgoingMonitor.swift` |
| Transport and providers | `Realtime.swift`, `AudioFlow.swift`, `StreamingProviders.swift`, `StreamingCascade.swift`, provider-specific `*Expansion.swift` |
| Captions & language | `LiveCaptionStack.swift`, `CaptionDocking.swift`, `OpenAICaptions.swift`, `AppLocalization.swift` |
| Recordings & review | `Recording.swift`, `TranscriptHQ.swift`, `MeetingProcessingSettings.swift`, `RecordingReview.swift`, `NotebookReview.swift`; folder processing in `VoiceLabSource/Transcriber/` |
| Diagnostics and tests | `CallMonitor.swift`, `FlowTelemetry.swift`, `SelfTests.swift`, `*Tests.swift`, `NativeUISmoke.swift` |

The incoming and outgoing audio flows are independent. The session owns route selection, provider consent, switching, transport lifecycle and recovery. The outgoing audio is routed to the virtual microphone; incoming playback is routed to headphones/speakers. UI observes session state and must not create its own audio pipeline.

The Metaxy virtual microphone is a separate GPLv3 HAL plug-in built from pinned BlackHole source in `MetaxyDriver/`. The application uses the CoreAudio device boundary and never links that source. `VirtualMicrophone` selects Metaxy for new configurations and preserves an explicitly saved BlackHole route. Driver source, build recipe and license are supplied with the driver. See [driver implementation and distribution limits](virtual-microphone.md) and the [interchangeable/independent driver backlog](backlog.md).

Metaxy owns capture and the meeting folder. With automatic processing enabled, recording completion launches the bundled folder-only Python backend through the shared transcript coordinator; manual mode waits for an explicit action in the orb’s recording settings. The chain is local ASR/optional diarization → immutable `transcript.json` → validated `clean` → `review` → configured processors. The backend never starts a recorder, joins a call or publishes to another application. All processors receive the same session-bound transcript and supplementary live translation context. Cache keys include that context; a session lock covers the full chain. See [meeting processing](meeting-processing.ru.md).

The build script is the single authority for version and build number. It compiles all production Swift source plus in-process test code, verifies the signed app, embeds a build-input manifest and self-test evidence, and replaces the local application atomically. The developer release packager exports the permitted source tree and the freshly verified app. The separate customer installer (`scripts/package_installer.py`) packages the verified app binary and the driver with corresponding driver source; it supplies matching application source, GPL license and notices as sidecars without installing Swift sources into the app payload. The application and driver use GPL-3.0-only. Public binaries still require runtime/model redistribution review, signing/notarization and clean-Mac/live-call validation. Compiler modules are temporary by default.

Keep the existing bundle identifier and Keychain service during local updates to preserve permissions and stored keys. Public distribution identity and migration must be planned separately before changing them.
