<p align="center"><img src="docs/assets/Orbit.png" width="104" alt="Metaxy" /></p>

<h1 align="center">Metaxy</h1>
<p align="center"><strong>Understand each other.</strong><br />Live voice translation and captions for conversations on your Mac.</p>
<p align="center">English · <a href="README.ru.md">Русский</a> · <a href="docs/getting-started.md">Get started</a> · <a href="docs/privacy.md">Privacy</a></p>

Metaxy translates the other person's speech into your headphones or captions, and can send your translated voice into a call. A small floating control, **Orbiz**, keeps the conversation within reach. You can also drop an audio or video file onto it to transcribe, translate, subtitle or dub it.

https://github.com/user-attachments/assets/57d8d23f-d60d-4083-8357-3ab51f84652a

[1080p60 version](https://github.com/Pupok462/metaxy/releases/tag/demo-2026-12-10)

*Staged presentation with original recordings and AI-generated translated voices (OpenAI GPT Live: cedar / marin). This is not a latency benchmark.*

**Early development · Apple Silicon · macOS 15+ · GPLv3**

The source installer builds Metaxy on your Mac and includes the virtual microphone and service Python. It does not download models or inference engines. Connect your own local or remote provider. There is **no signed, notarized public binary download yet**. See the [installation details](docs/install.md) and [release status](docs/release.md).

## Install on Mac

Run one command in Terminal (Bash, zsh or fish):

```bash
bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/Pupok462/metaxy/main/install.sh)'
```

**Apple Silicon · macOS 15+ target · 3 GB free build space.** Building requires macOS SDK 26+; the script opens Apple's tools installer if missing and explains when an update is needed. It verifies portable Python, builds/tests Metaxy, and creates a package containing the app and driver. Python is a small service dependency, not a model runtime; no Homebrew, Ollama, FFmpeg or model installation is performed. Source installation does not require a paid Apple Developer account. Runtime compatibility before macOS 26 has not yet been tested.

macOS asks for an administrator password and permissions. Restart after installing the audio driver, then open **Metaxy** from Applications (`/Applications/Metaxy.app`). The installer refuses to replace a running Metaxy. Use `bash install.sh --prepare-only` to produce a package without installing it. [Full procedure, offline features and limitations →](docs/install.md)

1. Open **Models / Connections** and configure a provider for the direction you need.
2. Choose your language, the other person's language and the call application. Grant the requested macOS microphone/audio permissions.
3. The installer includes the [virtual microphone](docs/virtual-microphone.md). Select **Metaxy** as the microphone in your call app. Keep headphones or speakers as its output.
4. Start a session from Orbiz and check **Call readiness** before a conversation. Enable recording only with participants' consent.

[Detailed setup and troubleshooting →](docs/getting-started.md) · [Быстрый старт на русском →](docs/quick-start.ru.md)

## A look inside

### Keep the conversation close

Orbiz floats above your work or docks at the screen edge. Choose what you hear and what the other person receives, then start a session with your languages and provider.

<p align="center"><img src="docs/assets/metaxy-orbiz-en.gif" width="640" alt="Guided tour on white: five Orbiz controls at the left edge, then collapse, drag to the center and reopen" /></p>

### Read along in both directions

Live captions keep the latest phrases in view, with separate incoming and outgoing speech. Show the original text alongside a translation when available.

<p align="center"><img src="docs/assets/metaxy-captions-en.png" width="640" alt="Floating native captions with English sample text" /></p>

The shared glass surface keeps captions and Orbiz readable over light and dark desktops.

<p align="center"><img src="docs/assets/metaxy-captions-dark-en.png" width="640" alt="The same native captions and Orbiz over a dark desktop" /></p>

### Drop a file, choose the result

Drop audio or video onto Orbiz. Choose a labelled transcript, text translation, spoken translation, subtitles or multi-voice dub. Processing uses the providers and optional tools you configure; video conversion requires FFmpeg separately.

<p align="center"><img src="docs/assets/metaxy-files-en.png" width="640" alt="Video processing page with transcript, captions and multi-voice translation modes" /></p>

### Bring your own API

Connect a supported local server or remote service. Set the endpoint and model for each task; keep credentials in macOS Keychain. Metaxy does not bundle models or download them in the background.

<p align="center"><img src="docs/assets/metaxy-api-en.png" width="640" alt="Recognition API settings with a synthetic endpoint and model name" /></p>

*Captured from native app views with sample data in a separate process. The GIF is a guided tour: Orbiz starts at the left edge, shows its five controls, collapses, moves to the center and opens again. Fixture state triggers the native animations and hints; the pointer is added in editing. No live calls, private endpoints or keys are shown.*

Bring your own provider accounts. Metaxy is free software; external APIs may charge separately. Audio or text goes to the provider you select. [How data is handled →](docs/privacy.md)

## Choose your models

Metaxy connects to supported local and remote APIs. Add your endpoint, model and optional credentials in **Models / Connections**. You install and run local model servers yourself; nothing is downloaded in the background. Optional local ASR, speaker separation and video conversion need separately configured tools. See [optional features](docs/install.md#optional-features).

## Questions people ask

**Is everything offline?** No. Live translation uses the configured provider. Local transcription and supported file processing can use local tools/models; cloud features send their input to the selected service.

**Does it preserve my own voice?** Some configured voice providers support their own voice features. Metaxy's proposed expressive translation models, **Eidos**, are future work, not a shipped capability.

**Will it work with my call app?** Metaxy captures the selected application's audio and routes outgoing translation through a virtual microphone. Compatibility depends on macOS permissions, the app and its audio setup; live acceptance coverage is still incomplete.

**Can I use or offer paid services around it?** Yes, subject to the GPLv3 terms. See [license and third-party notices](THIRD_PARTY_NOTICES.md). Paid APIs are separate from Metaxy.

## Help shape Metaxy

Report a reproducible problem through the [bug form](https://github.com/Pupok462/metaxy/issues/new?template=bug_report.yml), suggest an [improvement](https://github.com/Pupok462/metaxy/issues/new?template=feature_request.yml), or [contribute a change](CONTRIBUTING.md). English and Russian are welcome. Please keep recordings, transcripts and credentials out of public reports. [Security reporting →](SECURITY.md)

For development: [workflow](docs/development.md), [architecture](docs/architecture.md), [design](DESIGN.md), [changelog](CHANGELOG.md), [roadmap](docs/backlog.md). Run `make verify`, `make build` and `make test`; see [contributing](CONTRIBUTING.md) for the runtime-free build. `VoiceLabSource/` is the native Swift app and Python file pipeline. `MetaxyDriver/` contains the BlackHole-derived GPL driver; `MetaxyNativeDriver/` is an experimental independent driver.

Copyright © 2026 Vladimir Novikov. Licensed under [GNU GPL v3.0 only](LICENSE), with existing third-party notices preserved. Metaxy was previously called Between / VoiceLab; historical technical identifiers remain stable for compatibility.
