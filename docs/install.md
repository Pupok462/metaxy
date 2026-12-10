# Complete Mac source installer

Run `bash install.sh` inside the source checkout. Once the repository is public,
the same bootstrap supports a single command without a checkout:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Pupok462/metaxy/main/install.sh)
```

The URL becomes usable only after publication. It downloads the current source
from that repository; inspect the script first if you want to review what runs.
Windows and Intel Macs are not supported by this installer.

## What is installed

| Component | Purpose |
| --- | --- |
| `/Applications/Metaxy.app` | Native Swift application and file pipeline |
| `Between.driver`, displayed as Metaxy | Separate GPLv3 virtual microphone in the system HAL directory |
| Relocatable Python 3.12 | Runs the bundled file pipeline without system Python |
| whisper.cpp + Whisper large-v3-turbo + Silero VAD | Local multilingual speech recognition |
| sherpa-onnx + segmentation + CAMPPlus | Local speaker separation |
| llama.cpp + Qwen3-4B Q4_K_M | Local text translation for file jobs |
| FFmpeg and FFprobe with their library closure | Audio/video decoding, subtitle tracks, burn-in and dubbing |

Exact external inputs and SHA-256 digests are in
[`scripts/runtime-lock.json`](../scripts/runtime-lock.json). Models and runtime
binaries are downloaded during installation, never committed to Git.
Python, models and tools live inside the app. Homebrew, CMake and FFmpeg are
build dependencies; the installed app's file pipeline does not depend on their
paths. Existing Ollama models and personal settings are not imported.

Apple Silicon, at least 8 GB RAM (16 GB recommended) and 35 GB free disk are
required. The app's base target is macOS 15; each complete package derives its
actual minimum from all bundled libraries and records it in the app, installer
and reports. **The currently tested complete package requires macOS 26+** because
of its FFmpeg dependencies. Earlier macOS versions are not verified.
The **source build needs macOS SDK 26+**, available through recent
Xcode/Command Line Tools on a compatible macOS version. If Apple's tools are
absent, the script opens the system installer and waits. Apple may require a
manual update, license acceptance or OS update; the script cannot bypass that.

## Installation steps

The command checks the platform, memory, disk and tools; installs missing
Homebrew build dependencies; resumes model downloads; verifies every download;
assembles the portable runtime; then runs `make verify`, `make build` and
`make test`. It builds a combined package and expands it again to verify both
mandatory components and every runtime file. It saves matching application and
driver source archives, licenses, hashes and a package report beside the package.

Only the final system installation runs with `sudo`. It refuses to replace a
running Metaxy; close the app and install the saved package using the command it
prints. It never stops calls, kills Core Audio or restarts the Mac automatically.
After installation, restart the Mac, open Metaxy and grant the requested
microphone/audio-capture permissions. Choose **Metaxy** as the call app's
microphone when using outgoing translation.

The driver retains its historical filename and IDs to preserve saved routes.
Existing BlackHole and default audio devices are not intentionally changed.
The application package is nonrelocatable and version-checked by macOS Installer.

## Prepare without installing

```bash
bash install.sh --prepare-only
```

Downloads are cached under `~/Library/Caches/Metaxy/installer`. Each run uses a
new build folder, so failed builds and completed packages are retained. Set
`METAXY_INSTALL_CACHE` to change the cache location. `--output` chooses a new
build directory. Developers may use `--runtime` with an already verified complete
runtime; missing files, altered hashes and incomplete model sets are rejected.
No administrator password is needed to prepare a package when the build tools
are already installed. No active app or driver is replaced in this mode.

## Offline and optional features

After installation, file transcription, speaker separation, text translation,
subtitles and Apple-voice dubbing can run locally. Apple's optional voices may
need a separate OS download. The bundled text server starts on loopback for one
job with a private temporary key and stops when the task finishes or is cancelled.
An explicitly selected text backend still takes precedence.

Live call translation currently uses the configured external provider and its
account/key. OpenAI, ElevenLabs, subscription processors, custom voice cloning
and future Eidos models are optional; the installer does not supply paid access
or promise voice cloning. Qwen3-4B is a baseline local model; translation quality
and speed depend on language and hardware.

## Signing and release coverage

Source builds are signed locally (ad-hoc) and do not require paid Apple Developer
membership. This does not turn a copied prebuilt app/package into a notarized
public binary. A smooth downloaded binary release requires separate Developer ID
signing/notarization and dependency/source-distribution review. The installer
does not disable Gatekeeper, SIP or certificate validation.

Offline self-tests and relocated-runtime checks are separate from driver
activation, clean-Mac install/update/uninstall and real-call acceptance. See
[release verification](release.md) and [third-party notices](../THIRD_PARTY_NOTICES.md).
