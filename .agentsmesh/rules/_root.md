---
root: true
description: "Metaxy project rules"
---

# Metaxy

Native macOS app Metaxy (formerly Between / Между / VoiceLab); source files are in VoiceLabSource/Sources. Future speech-translation models are named Eidos; Koine is the project direction, not a product name.
Keep stable technical identifiers when renaming: bundle ID, `Between_UID`, `audio.between.*`, factory symbols, installed `.driver` names and storage paths.
Use make verify, make build and make test before delivery. Preserve active user sessions; synthetic UI fixtures are separate processes.
Edit canonical project rules under the .agentsmesh directory, then regenerate with AgentsMesh. Do not edit generated instructions directly.

## Development standard

- Follow `docs/development.md` and `.editorconfig`. Inspect status, recent commits and `make status` before changing code. Coordinate file ownership or use separate worktrees when sessions overlap.
- Version and build number belong only in `VoiceLabSource/build.sh`. Do not reuse a build number for changed inputs in a distributed or installed app. `make test` requires an app whose build manifest matches the checkout.
- Keep active sessions intact: build and test with the same separate `VOICE_LAB_BUILD_APP` path. Never restart the user's app or audio services as a side effect of verification.
- Run `make verify`, `make build` and `make test` before delivery; record skipped graphical, provider, device and live-call checks. Use focused commits, explicit staging and the source-publication allowlist.
- Ask the owner to confirm the concrete reviewed candidate before public publication. Generated Claude/Codex adapters and machine-specific overrides stay outside the public snapshot.
- Keep local research, model experiments, one-off tests, benchmarks and their results in ignored `local-research/<topic>/`. Existing `.runs/`, `.local-qa/`, `output/` and `local-archive/` remain local. Never stage or export these materials. Keep the application's maintained regression tests and CI checks in Git; promote research into application source only as a separately reviewed change.

## Recent Changes

- 10.12.2026: file pages open nested pages like other settings — `PreferencesPage.fileTarget`, `.fileVoice`, `.fileSubtitles`, `.fileAdvanced` (burn-in lives only there); no inline lists. A video dub carries the translated subtitles as a mov_text track (or burned) inside the same `· озвучка` mp4 — no separate subtitles video when "dub" is in the job.
- 09.12.2026: each file type has its own glass page — `PreferencesPage.voiceFile` (`VoiceFileControls`) and `.videoFile` (`VideoFileControls`) on the shared `FileJobScreen`, presets remembered per kind; the drop caption avoids the dragged-file band and an open panel; drag-over caption and jelly on the orb, also via the docked edge strips (`CompactEdgeInput` forwards drags to `OrbGroupDragHost`). File jobs complete on the `file-complete` stage even without a configured review model.
- 08.12.2026: dropped voice messages and videos (on Orbiz or «Запись и обработка → Голосовое или видео…») open a mode choice: labelled transcript, text translation, spoken translation, subtitles (soft or burned in), multi-voice dub. Backend `Transcriber/file_modes.py` runs after the transcript chain from `file-job.json`; translation via local Ollama or the configured text model, voices via Apple, a local command (cloning TTS) or OpenAI/ElevenLabs keys. Outputs go to `Материалы/`. Cue timing for long segments is estimated from voiced spans, not word alignment.
- 04.12.2026: renamed the product to Metaxy across app, installers, driver folders (MetaxyDriver, MetaxyNativeDriver) and docs; technical identifiers kept for compatibility.
- Integrated VoiceLab v2 activity state, session ownership and deduplicated events.
- Added shared native HUD, consent and recording lifecycle, plus volume feedback.
- Preserved the previous Orbiz attached settings and five-sector wheel.
- Integrated hidden-orb presentation and separate settings, history and captions.
- Added Transcript HQ progress, exact-session navigation and accessible retry.
- Kept original audio immutable and translation timing explicitly unknown where unproven.
- Frozen current UI at the user's request; exact visual matching and one native corner-click failure remain documented.
- Changes are local; live transcript migration and real-call validation are not included.
