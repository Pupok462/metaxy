# Build and first conversation

Metaxy currently ships as source. No signed, notarized public installer is available. Requirements: Apple Silicon, macOS 15+, Xcode with macOS 26 SDK or newer, accepted Xcode license, command-line tools, Python 3 and Git.

## Build

From the repository root:

```bash
make verify
VOICE_LAB_ASR_RUNTIME_OPTIONAL=1 make build
make test
open Metaxy.app
```

`build.sh` signs locally and runs offline self-tests before replacing the output app. It does not install a driver. No provider keys are needed for these tests. To avoid replacing an existing development app, set `VOICE_LAB_BUILD_APP` to a separate absolute `.app` path for both build and test.

## Local transcription

The app bundles the Python file pipeline. It also needs a compatible local runtime and a Whisper GGML model for local ASR. The runtime preparation script **does not download** tools or models. It accepts `VOICE_LAB_ASR_RUNTIME`, or discovers the local `VoiceLabSource/TranscriberRuntime` directory / an installed OpenWhispr runtime. Review the tools' licenses before redistributing them. See [runtime preparation](../scripts/prepare_transcriber_runtime.py) and [pipeline documentation](../VoiceLabSource/Transcriber/README.md).

```bash
VOICE_LAB_ASR_RUNTIME=/absolute/path/to/compatible/runtime make build
make test
```

The optional build flag skips the runtime only when none was supplied or discovered; it does not ignore a broken runtime. Select the model and processing connections in **Recording and processing**. API and subscription/CLI text processors are optional; none is a paid default.

## Set up a conversation

1. Open Orbiz and connect your provider in **Models / Connections**. Check its account balance and regional availability with that provider.
2. Select your language, the other person's language and the call application. Approve the macOS permissions requested for your chosen route.
3. For outgoing translation, follow the [virtual microphone instructions](virtual-microphone.md). The combined installer is a local packaging workflow. It is not a hosted download.
4. In the call app select **Metaxy** (or an existing supported BlackHole 2ch route) as microphone. Keep physical headphones/speakers as output. Metaxy normally follows the call's physical devices; manual selection is in **Devices → Advanced**.
5. Start a session and resolve items under **Call readiness**. Turn on the directions/captions you want. Use headphones for the first test.
6. Agree with participants before recording or processing their speech. End the session when finished.

## Audio and video files

Drop a file onto Orbiz, or open **Recording and processing → Voice message or video**. Select transcript, text translation, spoken translation, subtitles or multi-voice dub. Availability depends on your local runtime and selected text/voice processors. Original files remain separate from generated output. Long-segment subtitle timing is estimated from voiced spans; it is not guaranteed word alignment. A dubbed video carries its translated subtitle track (or burns it in) in the same output video.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| No incoming audio/captions | Selected call app, enabled direction, macOS audio-capture permission, provider readiness |
| Others cannot hear the translation | Call app microphone is Metaxy; virtual driver installed; correct physical microphone in Devices |
| Silence after switching models | Provider validation and Call readiness; use **Reconnect translation** in the menu |
| Local transcription unavailable | Runtime and model installed; optional source build alone does not bundle them |
| Provider rejected the key | Key belongs to the selected provider and has access/credit; never paste it into an issue |
| Build fails before compilation | Xcode selection/license, SDK version and Python 3; report the first redacted error |

Reconnect translation defaults to **Control–Option–Shift–R** and preserves the session; an unfinished phrase can be interrupted. For a reproducible problem, use the [bug form](https://github.com/Pupok462/metaxy/issues/new?template=bug_report.yml). Include app build, macOS, provider name and steps, with sensitive data removed.
