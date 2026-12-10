# Contributing to Metaxy

Bug reports, documentation fixes, accessibility improvements and focused patches are welcome in English or Russian. Before a large change, open an issue describing the user problem and proposed behavior.

## Work locally

Follow the shared [development workflow](docs/development.md) for branches,
versioning, build identity, coding style and Claude/Codex instructions.

The native Swift application lives in `VoiceLabSource/Sources`; the Python file pipeline is in `VoiceLabSource/Transcriber`. Preserve existing audio-route, consent and accessibility abstractions. Historical bundle IDs, driver UIDs and storage paths are compatibility contracts, not unfinished branding.

Use Apple Silicon, macOS 15+, Xcode with macOS 26 SDK or newer, command-line tools and Python 3. No provider keys are needed for offline verification:

```bash
make verify
VOICE_LAB_ASR_RUNTIME_OPTIONAL=1 make build
make test
make status
```

For full local ASR, supply the runtime described in [setup](docs/getting-started.md#local-transcription). Keep an active app session intact: set `VOICE_LAB_BUILD_APP` to a separate absolute path for both build and test.

## Send a focused change

- Explain the problem, resulting behavior and relevant validation. Add regression coverage for behavior changes alongside the corresponding Swift/Python tests.
- For UI changes, inspect floating, docked, corner, collapsed/expanded and Reduce Motion states in a graphical macOS session. Synthetic snapshots do not establish live audio or Liquid Glass behavior.
- Keep version/build values centralized in `VoiceLabSource/build.sh`.
- Keep credentials, dependency trees, recordings, transcripts, logs, build outputs and packages out of commits. The explicit allowlist in `scripts/public_source.py` and `.gitignore` must agree.
- Run `make verify`, `make build` (with the optional runtime flag if appropriate) and `make test`. State skipped live/provider checks honestly.

By submitting a contribution, you agree to license it under the project's [GPL-3.0-only terms](LICENSE). Preserve third-party copyright and provenance. For private vulnerability reports, use [SECURITY.md](SECURITY.md). Binary releases follow the [release checklist](docs/release.md).
