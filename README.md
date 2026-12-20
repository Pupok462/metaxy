<p align="center"><img src="docs/assets/Orbit.png" width="104" alt="Metaxy" /></p>

<h1 align="center">Metaxy</h1>
<p align="center"><strong>Live translation, meeting transcripts and video dubbing in one Mac app</strong></p>
<p align="center">English · <a href="README.ru.md">Русский</a> · <a href="docs/getting-started.md">Get started</a> · <a href="docs/privacy.md">Privacy</a></p>

**Metaxy** translates incoming speech into your headphones or captions and sends your translated voice through a virtual microphone. After the meeting, revisit a specific remark or check what everyone agreed to. Already have a recording? Drop it on **Orbiz** for a transcript, subtitles or a dubbed video.

https://github.com/user-attachments/assets/57d8d23f-d60d-4083-8357-3ab51f84652a

[1080p60 version](https://github.com/Pupok462/metaxy/releases/tag/demo-2026-12-10)

*Staged presentation with original recordings and AI-generated translated voices (OpenAI GPT Live: cedar / marin). This is not a latency benchmark.*

**Early development · Apple Silicon · macOS 15+ · GPLv3**

The source installer builds Metaxy on your Mac and includes the virtual microphone and service Python. It includes a small local Silero VAD for original-audio catch-up; translation and transcription models and inference engines are not downloaded. Connect your own local or remote provider. There is **no signed, notarized public binary download yet**. See the [installation details](docs/install.md) and [release status](docs/release.md).

## Install on Mac

Run one command in Terminal (Bash, zsh or fish):

```bash
bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/Pupok462/metaxy/main/install.sh)'
```

**Apple Silicon · macOS 15+ target · 3 GB free build space.** This is temporary workspace, not the installed app size. Building requires macOS SDK 26+; the script opens Apple's tools installer if missing and explains when an update is needed. It verifies portable Python, builds/tests Metaxy, and creates a package containing the app and driver. Python is a small service dependency, not a model runtime; no Homebrew, Ollama, FFmpeg or model installation is performed. Source installation does not require a paid Apple Developer account. Runtime compatibility before macOS 26 has not yet been tested.

macOS asks for an administrator password and permissions. Restart after installing the audio driver, then open **Metaxy** from Applications (`/Applications/Metaxy.app`). The installer refuses to replace a running Metaxy. Use `bash install.sh --prepare-only` to produce a package without installing it. [Full procedure, offline features and limitations →](docs/install.md)

1. Open **Models / Connections** and configure a provider for the direction you need.
2. Choose your language, the other person's language and the call application. Grant the requested macOS microphone/audio permissions.
3. The installer includes the [virtual microphone](docs/virtual-microphone.md). Select **Metaxy** as the microphone in your call app. Keep headphones or speakers as its output.
4. Start a session from Orbiz and check **Call readiness** before a conversation. Enable recording only with participants' consent.

[Detailed setup and troubleshooting →](docs/getting-started.md) · [Быстрый старт на русском →](docs/quick-start.ru.md)

## A look inside

### Keep the conversation close

Orbiz floats above your work or docks at the screen edge. Choose what you hear and what the other person receives, then start a session with your languages and provider.

<p align="center"><img src="docs/assets/metaxy-orbiz-en.gif" width="640" alt="Guided tour: a pointer visits all five Orbiz controls, with native animations and English action hints" /></p>

Between calls, use dictation to turn a spoken thought into text on your clipboard.

### Read along in both directions

Live captions keep the latest phrases in view, with separate incoming and outgoing speech. Show the original text alongside a translation when available.

<p align="center"><img src="docs/assets/metaxy-captions-en.gif" width="640" alt="Looping scripted conversation: English and Russian captions arrive word by word and previous phrases remain visible above" /></p>

*Native macOS interface with a scripted EN/RU conversation; timing is illustrative.*

### Turn a meeting into a transcript and a recap

With everyone’s consent, enable recording and post-call processing. Metaxy keeps the original recording on your Mac. Set the language and participant count yourself or leave both on automatic.

- **Who said what.** Follow the transcript by timestamp. Connect a speaker separation model to distinguish voices.
- **What you agreed on.** A configured language model can summarize decisions, open questions and next steps with references to the conversation.
- **How you said it.** When your own track is available, review a phrase you used alongside a suggested alternative.

Reopen saved reviews from recording settings. The built-in review prompt produces a Russian recap. Cloud processing sends the relevant data to your chosen provider.

<p align="center"><img src="docs/assets/metaxy-meetings-en.png" width="640" alt="Meeting transcription settings: recording language and participant count" /></p>

### Drop a file, choose the result

Drop audio or video onto Orbiz. The source language is detected automatically, and every result starts with a transcript. Enable speaker separation to label individual voices.

- **Audio:** get a processed transcript, or enable **Text translation** and choose a target language. Translation uses the processed transcript.
- **Video:** choose **Labelled transcript**, **Captions** or **Multi-voice translation** to open that result's settings. Select the subtitle language, or the translation language and voices for dubbing, then press **Process**.
- **Subtitles stay in the video:** keep them as a switchable track, or enable **Burn subtitles into video** to render them into the picture. Dubbed video always includes subtitles in the translation language.

Processing uses the providers and optional tools you configure. Automatic language detection needs a compatible recognizer and can be less reliable on very short clips; video conversion requires FFmpeg separately. Results are saved in the recording's output folder.

<p align="center"><img src="docs/assets/metaxy-files-en.png" width="640" alt="Video result selection: labelled transcript, subtitles or multi-voice translation, each opening its own settings page" /></p>

### Bring your own API

Connect a supported local server or remote service. Set the endpoint and model for each task; keep credentials in macOS Keychain. Provider models are supplied by the user; the small bundled Silero VAD handles only original-audio catch-up. Models are never downloaded in the background.

<p align="center"><img src="docs/assets/metaxy-api-en.png" width="640" alt="Server connection choices: recognition API, text API and Ollama" /></p>

*Captured from native app views with sample data in a separate process. The Orbiz GIF is a guided tour: fixture state triggers the existing animations and hints, and a pointer is added in editing. No live calls, private endpoints or keys are shown.*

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
