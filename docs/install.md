# Mac source installer

Run one command in Terminal (Bash, zsh or fish); no source checkout is needed:

```bash
bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/Pupok462/metaxy/main/install.sh)'
```

It downloads the current source from this repository; inspect the script first
if you want to review what runs. From a source checkout, use `bash install.sh`.
Windows and Intel Macs are not supported by this installer.

## What is installed

| Component | Purpose |
| --- | --- |
| `/Applications/Metaxy.app` | Native Swift application and API/file pipeline |
| `Between.driver`, displayed as Metaxy | GPLv3 virtual microphone in the system HAL directory |
| Portable Python 3.12 inside the app | Service runtime for the API/file pipeline; no separate Python setup |

**No translation/transcription models or inference engines are downloaded.**
A small MIT-licensed Silero VAD is bundled for local original-audio catch-up
through the system CoreML framework; see [the audio architecture](original-audio-vad.md). No Homebrew, Ollama, Whisper,
sherpa-onnx, llama.cpp or FFmpeg is installed. Python is the only downloaded service
dependency (about 21 MiB compressed); its URL and SHA-256 are pinned in
[`scripts/runtime-lock.json`](../scripts/runtime-lock.json). Python and component
licenses are retained inside the app. Existing local models are not copied.
The bundled service Python omits pip, development headers and the IDLE/Tk GUI
tools; the API/file backend and component license notices are retained. Provider
tools and their packages belong in the user's own environment. Explicit
`--runtime` inputs are reused as supplied after validation.

The app targets **Apple Silicon, macOS 15+**. Allow **3 GB free build space** in
addition to Apple's development tools. This is temporary build space, not the
installed application size. The installer derives its minimum macOS
from bundled binaries and checks it against the host. Earlier macOS versions
than the tested macOS 26 are not yet validated.
The **source build needs macOS SDK 26+**. If Apple's Command Line Tools are absent,
the script opens the system installer and waits. A tools update, license
acceptance or OS update can require a manual step.

## Installation steps

The command checks the platform, disk and tools, verifies portable Python, then
runs `make verify`, `make build` and `make test`. It builds a combined package and
expands it to verify both mandatory components, signatures and all runtime hashes.
It saves matching application and driver source archives, licenses and a package
report beside the package.

Only the final system installation runs with `sudo`. It refuses to replace a
running Metaxy; close the app and install the saved package using the command it
prints. It never stops calls, kills Core Audio or restarts the Mac automatically.
After installation, restart the Mac, open Metaxy and grant the requested
microphone/audio-capture permissions. Choose **Metaxy** as the call app's
microphone when using outgoing translation.

Metaxy reads saved call credentials silently at startup. If macOS requires
approval after an update, open the provider in Connections and click **Unlock key**.
Only that key is requested. Cancelling leaves the saved key in Keychain.
Microphone and system audio permissions are separate.

The driver retains its historical filename and IDs to preserve saved routes.
Existing BlackHole and default audio devices are preserved. The application
package is nonrelocatable and version-checked by macOS Installer.

## Connect a provider

Open **Models / Connections** and configure the adapter for your task: endpoint,
model and optional credentials. Supported adapters include compatible local or
remote APIs, Ollama and user commands; each adapter's protocol must match your
server. Live translation uses the selected live provider. Accounts, API charges
and locally installed model servers are managed by you.

A fresh profile uses Apple speech where available and leaves optional speaker
separation disabled. Existing saved connections are preserved. Apple can require
speech/voice assets through its own OS settings. Metaxy does not install them.

## Optional features

- For local transcription, install the chosen ASR tools/models yourself and set
  the corresponding connection or executable/model path. Call originals use
  Whisper; a compatible Whisper/sherpa tool set can live in
  `~/Library/Application Support/LiveCallTranslator/ASRRuntime`, outside the app,
  so a service-only update preserves access to it. See [local transcription](getting-started.md#local-transcription).
- For speaker separation, supply a compatible ONNX runtime/model set or your own
  command, then explicitly select it in the connections settings.
- For text processing, connect a compatible API or your existing local server.
- Video decoding, subtitle muxing/burn-in and dubbing require a separately installed
  FFmpeg/FFprobe on PATH. They are not part of the default installer.
- Voice providers, custom voice cloning and future Eidos models are optional;
  Metaxy does not supply paid access or a bundled voice-cloning model.

## Prepare without installing

```bash
bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/Pupok462/metaxy/main/install.sh) --prepare-only'
```

From a source checkout, use `bash install.sh --prepare-only`.

Downloads are cached under `~/Library/Caches/Metaxy/installer`. Each run uses a
new build folder, retaining failed builds and finished packages. Set
`METAXY_INSTALL_CACHE` to change the cache location. `--output` chooses a new build
directory. `--runtime` reuses a verified model-free Python runtime; extra models,
missing files and altered hashes are rejected. No administrator password is
needed to prepare a package when build tools are already installed.

## Signing and release coverage

Source builds are signed locally (ad-hoc) and need no paid Apple Developer
membership. A copied prebuilt app/package is not a notarized public release.
Downloaded binary releases need separate signing/notarization and component
source/license review. The installer does not disable Gatekeeper or SIP.

Offline tests and expanded-package checks do not establish clean-Mac
install/update/uninstall, driver activation after restart or real-call acceptance.
See [release verification](release.md) and [third-party notices](../THIRD_PARTY_NOTICES.md).
