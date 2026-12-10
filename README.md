<p align="center"><img src="docs/assets/Orbit.png" width="104" alt="Metaxy" /></p>

<h1 align="center">Metaxy</h1>
<p align="center"><strong>Understand each other.</strong><br />Live voice translation and captions for conversations on your Mac.</p>
<p align="center">English · <a href="README.ru.md">Русский</a> · <a href="docs/getting-started.md">Get started</a> · <a href="docs/privacy.md">Privacy</a></p>

Metaxy translates the other person's speech into your headphones or captions, and can send your translated voice into a call. A small floating control, **Orbiz**, keeps the conversation within reach. You can also drop an audio or video file onto it to transcribe, translate, subtitle or dub it.

![Metaxy floating controls and settings](docs/assets/metaxy-interface.png)
*Native interface in a synthetic demonstration. No real call or personal data; the preview uses Reduce Transparency material.*

**Early development · Apple Silicon · macOS 15+ · GPLv3**

The source installer builds Metaxy on your Mac and includes the virtual microphone and service Python. It does not download models or inference engines. Connect your own local or remote provider. There is **no signed, notarized public binary download yet**. See the [installation details](docs/install.md) and [release status](docs/release.md).

## What you can do

| In a conversation | After a conversation |
| --- | --- |
| Hear translated speech and read live captions | Keep original recordings and transcripts in meeting folders |
| Translate your microphone into the call | Run local transcription and optional text cleanup/review |
| Choose languages and providers for each direction | Turn dropped audio/video into text, translated speech, subtitles or a dub |
| Keep Orbiz floating or dock it to a screen edge | Choose a local or external processor for supported file tasks |

Bring your own provider accounts. Metaxy is free software; external APIs may charge separately. Audio or text goes to the provider you select. Keys are stored in macOS Keychain. [How data is handled →](docs/privacy.md)

## Install on Mac

Run one command in Terminal:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Pupok462/metaxy/main/install.sh)
```

**Apple Silicon · macOS 15+ target · 3 GB free build space.** Building requires macOS SDK 26+; the script opens Apple's tools installer if missing and explains when an update is needed. It verifies portable Python, builds/tests Metaxy, and creates a package containing the app and driver. Python is a small service dependency, not a model runtime; no Homebrew, Ollama, FFmpeg or model installation is performed. Source installation does not require a paid Apple Developer account. Runtime compatibility before macOS 26 has not yet been tested.

macOS asks for an administrator password and permissions. Restart after installing the audio driver. The installer refuses to replace a running Metaxy. Use `bash install.sh --prepare-only` to produce a package without installing it. [Full procedure, offline features and limitations →](docs/install.md)

1. Open **Models / Connections** and configure a provider for the direction you need.
2. Choose your language, the other person's language and the call application. Grant the requested macOS microphone/audio permissions.
3. The installer includes the [virtual microphone](docs/virtual-microphone.md). Select **Metaxy** as the microphone in your call app. Keep headphones or speakers as its output.
4. Start a session from Orbiz and check **Call readiness** before a conversation. Enable recording only with participants' consent.

[Detailed setup and troubleshooting →](docs/getting-started.md) · [Быстрый старт на русском →](docs/quick-start.ru.md)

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
