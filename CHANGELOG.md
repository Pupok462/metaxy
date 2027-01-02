# Changelog

## Unreleased

- Keep closing brackets with preceding Japanese and Chinese punctuation when splitting file translation cues.
- Keep split Japanese and Chinese sentence-ending punctuation with the preceding text in file exports and transcript turns.
- Keep Japanese corner quotes with the sentence they open in file translation.
- Keep subtitle line breaks stable around Han glyph variation selectors.
- Avoid adding spaces inside names with Han variation selectors in Japanese and Chinese file translations.
- Avoid inserting spaces after Han variation sequences when joining transcript and source subtitle fragments.
- Keep Han variation selectors attached to their characters in timed subtitle exports.
- Split long Japanese and Chinese file cues at commas before supplementary Han characters.
- Respect sentence breaks before supplementary Han characters when timing file translations.
- Omit cues that round to zero duration in SRT and WebVTT subtitle exports.
- Respect sentence breaks before supplementary Han characters in timed subtitle exports.
- Keep opening Japanese quotes with the following text in timed subtitle exports.
- Preserve names with supplementary Han characters when joining transcript and subtitle fragments.
- Keep exporting call transcripts when a previous summary's archive link is broken.
- Split long Japanese and Chinese file translation cues at clause commas while preserving the original spacing.
- Avoid adding a space after a closing corner quote before Han or kana in transcript and subtitle text.
- Avoid adding spaces after Japanese and Chinese sentence stops when grouping transcript turns.
- Preserve short clips when changing the pitch of a reused dubbing voice removes all audio.
- Preserve quiet synthesized speech when dubbing files.
- Keep speaker attribution ambiguous when two voices have equal coverage at a transcript boundary.
- Preserve literal directory names in paths passed to local voice commands.
- Report a dubbing error when synthesized audio is empty or entirely silent.
- Respect speech pauses after quoted Japanese and Chinese sentence endings in subtitle exports.
- Split measured Japanese and Chinese captions at sentence-ending punctuation.
- Keep measured subtitle timing when speech starts with a quotation mark or dialogue dash.
- Preserve subtitle timing when recognition returns overlapping fragments of the same speaker.
- Remove inserted spaces between Japanese and Chinese translation fragments when both sides meet at local script or punctuation.
- Keep Japanese voicing marks attached to their characters in subtitle exports.
- Tag Hindi subtitles with their language in MP4 exports.
- Preserve literal text that resembles markup in MP4 subtitle tracks.
- Use separately installed FFmpeg when importing WebM and other media.
- Keep subtitles and dubbing synchronized with delayed audio tracks in imported videos.
- Split adjacent Japanese and Chinese sentences without spaces when translating files.
- Export file subtitles from the original transcript when the cleanup status has an invalid structure.
- Keep exporting call transcripts when the previous materials index has an invalid structure.
- Use the selected original language in subtitle filenames and MP4 track metadata for imported files.
- Avoid inserting spaces between Han or kana characters when grouping adjacent transcript segments into a turn.
- Start the next translated phrase where speech resumes when a cue falls on a pause boundary.
- Preserve source spacing when splitting the transcript into timed utterances.
- Keep measured subtitle timing when accented letters use canonically equivalent Unicode spellings.
- Respect the halfwidth Japanese full stop `｡` at the end of transcript segments when timing translated subtitles.
- Keep sentences ending in `。`, `？`, or `！` separate when translating file subtitles.
- Tag Thai, Vietnamese, and Indonesian subtitles with their language in MP4 exports.
- Preserve literal transcript text in WebVTT subtitle exports.
- Show failed offline assertions when a self-test blocks installer packaging.
- Avoid inserting spaces between Han or kana characters when rejoining transcript fragments for file exports.
- Keep original and translated subtitles when a file export writes both in the same language.
- Remove the extra second of silence added to dubbed audio and video exports.
- Export audio subtitles even when the file title contains `Video:`.
- Preserve existing file exports when a render is rejected because its inputs changed.
- Preserve the video stream when exporting subtitles or dubbing for files with embedded cover art.
- Use the first video and first audio tracks when burning subtitles into a multi-track file.
- Preserve spacing in Chinese, Japanese, Korean, and mixed-language subtitle exports.
- Keep subtitle phrases in time order when speech segments from different speakers interleave.

## 0.15.2 (147) — local candidate, 2026-12-22

- Keep startup and background meeting detection quiet. Offer explicit Keychain unlock and stop credential fallback after denied access.
- Separate permission to process an imported file from call recording. Check cloud recognition, text and voice before reading keys when a job starts.
- Align meeting controls and show progress and a stage estimate on file pages. Verify output files before reporting success.
- Recover from corrupt translation caches, reject stale input revisions and avoid probing video for text-only translation.
- Restrict bundled processors to reviewed resources. Exclude local credentials and personalization from source archives and exercise FFmpeg exports in CI.

## 0.15.1 (145) — 2026-12-20

- Keep live-caption text in stable glass slots when new phrases arrive; remove overlapping speaker labels, font resizing and text flying between cards.
- Fade newly visible history rows together with their native glass and update streamed words in place. Replace the waiting message immediately when speech starts.
- Re-record the README captions demo from the corrected native interface.

## 0.15.1 (143) — 2026-12-20

- Remove the forced opaque snapshot material so captures retain the normal glass appearance.
- Keep detached live-caption rows on the same stable native glass canvas as Orbiz, preserving their contrast outside the animated ink layer.
- Replace the README captions animation with a live native glass capture of a scripted EN/RU conversation.

## 0.15.1 (142) — 2026-12-20

- Keep the synthetic credential-expiry UI panel visible when another app takes focus, and report AX helper failures precisely.

- Allow cold interpreter startup in ordinary child-process regression fixtures while retaining the explicit one-second hanging-process timeout.

- Discover user-managed local ASR tools outside the app, preserving Whisper call processing when updating to the compact service-only bundle.

- Process calls as immutable Whisper transcripts plus optional language practice from saved translator text; skip LLM when translations are absent, keep model failures independent, retain configurable diarization, and omit call cleanup/reconciliation/general summaries.

- Omit unrequested LLM-stage notices and unused uncertainty legends from transcript exports; retain notices for completed processing and actual failures.

- Analyze delayed original audio with bundled local Silero VAD 6.2.1/CoreML; shorten only confirmed pause interiors, retain both word edges and preserve PCM when analysis is late, uncertain or unavailable. Keep ordinary microphone audio independent of inference.

- Group adjacent same-speaker fragments into compact transcript paragraphs without VAD; preserve interruptions, overlaps, all words and detailed timing, and omit internal IDs from readable exports.

- Reduce the model-free application size by stripping local executable symbols and omitting pip, build tools and IDLE/Tcl/Tk from newly assembled service Python runtimes; retain backend modules and component license notices.

- Show explicit credential expiry dates with their source and last-check time; allow setting and clearing dates for voice and saved API connections.
- Stop retrying structured authentication and budget denials, respect HTTP retry delays, roll back uncommitted credentials and prevent credential-bearing TTS redirects.
- Bound file-job process cleanup, including cancellation and children that retain the output pipe.

- Finish held ElevenLabs own-voice phrases after key release, including final recognition, translation and speech synthesis, while keeping the microphone capture ready.

- Expose ElevenLabs own-voice translation with a locally saved outgoing Voice ID and the demo’s HTTP speech preset; keep incoming speech on the standard voice. Validate HTTP TTS separately from Dialogue WS.

- Queue imported media, restore the wheel when processing starts and show progress with a per-stage time estimate in the HUD.
- Process subtitle jobs directly from the transcript. Resume interrupted translation from completed batches and report FFmpeg burn-in progress.

## 0.15.0 (134) — 2026-12-13

- Accept drops on the animated extension of Orbiz, including docked and expanded states.
- Keep the top edge and Back button of settings stationary while pages resize from the bottom.
- Keep one speech-translation model for both directions and give incoming speech the same tap/hold shortcut behavior. Share compatible saved connections across tasks.
- Simplify connection setup with a header plus, direct service/key pages, an empty model invitation and hints anchored near their icons.
- Save model choices directly from the task picker and give compatible API connections a compact form with model search, advanced settings and a clear save action.
- Open separate processing pages from the three video choices; hide source-file details, detect the source language automatically, and expose subtitle language/burn controls directly with a full-width action. Audio always produces a processed transcript, with an optional text translation.
- Require translated subtitles in dubbed video exports instead of silently publishing a video without them.
- Save repeated video/audio exports at a new revision path and select the latest media in Materials, so an open player cannot show the previous render under the same filename.
- Burn short, frame-sized captions with the spoken word highlighted instead of full paragraphs. Preserve ASR word timestamps and align dubbed captions to the placed voice track; report estimated timing when word evidence is unavailable.
- Keep Orbiz, the wheel, settings and captions on the same glass appearance when keyboard focus changes; remove retained sector selection and whole-surface hover lighting.
- Remove the recording-status caption below automatic call recording in recording settings.

## 0.14.7 (128) — 2026-12-11

- Combine the file-processing fixes from 127 with the current Orbiz/captions design, white README captures and the faster 16-second guided tour.
- Include the experimental native driver's consumed WriteMix buffer fix and regression coverage. Its long native acceptance remains pending; the default installer still uses the BlackHole-derived driver.
- Remove eight unused, superseded presentation images and their publication exceptions; preserve the inline demo and English/Russian README parity.
- Update the pinned checkout action and retain verified model-free development packages and matching sources as CI artifacts.
- Run the public install command through Bash explicitly, so it also works from zsh and fish.

## 0.14.7 (127) — 2026-12-11

- Allow a completed or failed file job to run again with the current mode, languages, voice and subtitle options. Protect an active import and its job settings from duplicate starts.
- Translate source fragments with checked cue coverage instead of asking the model to shorten subtitles for timing. Invalidate translations cached under an older prompt.
- Explain how to select the subtitle language in QuickTime and when to burn subtitles into the picture.

## 0.14.7 (126) — 2026-12-11

- Keep passive Orbiz and caption windows on the same glass appearance as settings when keyboard focus changes. Highlight only the sector under the pointer, without lighting the whole surface or retaining a selection for an open page.
- Refresh the English interface captures on pure white and dark backgrounds, and the five-action guided tour with native animations and an editorial pointer. Keep both README languages in sync.

## 0.14.7 (125) — 2026-12-11

- Open saved call reviews directly from recording settings, so past reviews remain reachable after the completion notification closes.

## 0.14.7 (124) — 2026-12-11

- Preserve separate capture spans when a callback gap interrupts a partial audio packet. Emit the short tail with its measured timestamp instead of merging it into the next span and losing both clocks.

## 0.14.7 (123) — 2026-12-11

- Keep measured capture timestamps and bound sub-millisecond clock rounding at packet tails, so hardware-clock drift does not accumulate into a false recording overlap. Preserve every original PCM sample and real capture gaps.
- Render the standalone captions through the same native glass host as the joined Orbiz surface, restoring legibility on light backgrounds.
- Refresh the English and Russian GitHub guides with native interface captures and an animated Orbiz action tour.

## 0.14.7 (122) — 2026-12-10

- Use the same glass surface and contrast treatment for Orbiz and attached captions, including reduced-transparency rendering.
- Preserve the first capture failure in the recording manifest and timeline when a physical microphone disconnects.

## 0.14.7 (121) — 2026-12-10

- Start process-tap audio devices off the UI thread with bounded startup, cancellation and deferred cleanup. Establish the recording microphone before starting its process tap.
- Recover silent passive call recordings through the same alternate capture used for translation.
- Show an active voice-transmission failure in the readiness checklist even when the virtual microphone is installed.
- Trim duplicate original audio at process-tap/ScreenCaptureKit handoff while preserving capture timestamps; persist recording failure reasons.
- Recognize Zoom's Russian end control and complete Home screen so a finished call stops even when Zoom retains its audio engine.

## 0.14.7 (120) — 2026-12-10

- File processing now shows and remembers the source language independently of call languages. The selected language is passed to ASR, including transcript-only jobs.
- The GitHub demo plays inline; installation instructions explain where to reopen Metaxy after restarting.

## 0.14.7 (117) — app-only Mac installer

- Keep the standard installer focused on the app, virtual microphone and portable service Python. Remove mandatory model downloads, inference engines and Homebrew/media-tool installation.
- Connect user-selected local/remote providers; local models and optional media tools are installed separately by the user. Fresh profiles leave optional speaker separation disabled, and builds never import model files implicitly.
- Preserve existing saved connections and the running app while preparing a verified package. Build 116 below is a superseded local experiment, not the distribution default.

## 0.14.7 (116) — complete Mac source installer

- Add `bash install.sh` to download and verify the complete baseline runtime, build/test the app and package it with the mandatory virtual microphone. `--prepare-only` preserves the active app and audio system.
- Include portable Python, Whisper large-v3-turbo, speaker-separation models, a private on-demand Qwen3-4B text server and a relocated FFmpeg dependency closure. New complete installations default to bundled Whisper; existing settings remain in effect.
- File translation uses the bundled text model when no backend was explicitly configured. Live translation and paid voice services retain their provider requirements.
- Keep source installation independent of paid Apple Developer membership. Downloaded notarized binary releases and clean-Mac driver/call acceptance remain separate release checks.

## 0.14.7 (115) — public-source preparation

- Added user-focused English and Russian setup guides, a synthetic interface preview, issue forms and contributor guidance.
- Licensed the project under GPL-3.0-only, preserved upstream attribution and replaced undocumented audio fixtures with reproducible synthetic inputs and SHA-256 provenance.
- Added publication checks and matching application source/license sidecars to local installer packaging. No signed, notarized public binary is available yet.
- Added shared development rules, EditorConfig, unique build numbering and `make status`; `make test` rejects stale build inputs.

## 0.14.7 (114) — files: transcript, translation, subtitles, dubbing

- Drop a voice message or video on Orbiz, or choose «Голосовое или видео…» in recording settings, and pick a mode: labelled transcript, text translation, spoken translation, subtitles or multi-voice translation.
- Translation runs on a local Ollama model or the configured text model; dubbing uses Apple system voices, a configured local voice command, or OpenAI/ElevenLabs with your key. Each speaker gets a distinct voice, fitted to the original timing over the lowered original sound.
- Subtitles are saved as SRT and VTT in the original language, the translation or both, plus one video whose subtitle track you switch on and off in the player. Multi-voice translation puts the translated subtitles as a track inside the same dubbed video, so there is one file instead of two. Burning subtitles into the picture lives under «Дополнительно», for Telegram and social networks that ignore a subtitle track. Results appear in the recording's «Материалы» folder, which opens when processing finishes.
- The transcript and materials stay available when translation or dubbing fails; the reason is shown in processing status.
- Each file type opens its own page on the Orbiz glass: «Голосовое сообщение» (labelled transcript, text translation, spoken translation, one voice) and «Видео» (labelled transcript, subtitles, multi-voice translation, subtitle language). «Перевести на», «Голоса», «Субтитры» and «Дополнительно» open their own pages with «‹ Назад», like the rest of settings; choices are remembered per type, and «Другой файл» offers only files of that type.
- While a file is dragged over Orbiz the orb leans toward it and a glass caption says whether it can be dropped; this also works when the orb is docked at a screen edge. The caption sits above or below the orb so the dragged file's image does not cover it, and never over an open panel.
- A dropped file counts as done once its translation, subtitles or dub are written, even when the optional review model is not configured.

## 0.14.7 (112) — physical device settings

- Keep Devices limited to Microphone and Sound even when the experimental native driver is installed; preserve the selected call driver.
- Cover native, legacy, both and missing-driver inventories in the native device-settings scenario.

## 0.14.7 (111) — integrated local version

- Integrated first launch, unified model connections and device settings, compact recording controls and retention, attached hints, hover animations and stable orb dragging.
- Combined independent speech recognition and diarization with validated reconciliation, clean text and review; original recordings and completed results remain available when a later stage fails.
- Removed unused interface components and the remaining unused caption example.
- Fixed the test runner for application paths containing spaces. Native driver acceptance remains a separate ongoing task.

## 0.14.7 (110) — Metaxy

- Renamed the application from Between to Metaxy (μεταξύ, "between"): bundle name, menus, titles, localization in ten languages, installers, driver folders, docs and CI.
- The virtual microphone now presents itself as Metaxy after the driver is reinstalled; its UID `Between_UID`, `audio.between.*` identifiers, factory symbols and installed `.driver` names are unchanged, so saved routes and the installed driver keep working.
- The app bundle identifier and Application Support, keychain and preference storage are unchanged.
- Named the future speech-translation models Eidos and recorded Koine as the project direction in the README.

## 0.14.7 (108) — Between and inline caption history

- Renamed the application to Between while preserving its existing bundle identity and saved preferences.
- Clicking recorded captions opens scrollable full-text history in the same transparent stack; «К эфиру» resumes live captions.
- Integrated the compact meeting processing controls, original recording import and readable translation exports.

## 0.14.7 (107) — captions attach around the orb

- Captions keep the contact chosen anywhere around the orb instead of returning to a fixed side after release.
- The attachment follows orb movement and menu expansion, adapts to disappearing caption rows and display edges, and survives relaunch.

## 0.14.7 (106) — caption docking and compact settings home

- Removed the logo, application name and slogan block from settings; the list opens directly with devices.
- Captions settle beside the visible expanded wheel after reattachment; an invisible legacy preview no longer pushes their destination away. Native drag checks cover both overlap and edge capture with an off-centre grab.

## 0.14.7 (105) — Между, meeting processing and native controls

- Unified the Между name, shared two-voice mark, blue and black icon assets, and a speech gesture that settles when the user's phrase ends.
- Group dragging works from buttons, switches and wheel sectors while short clicks, sliders and text selection retain their normal behavior; captions reattach with settings open.
- Language selectors are smaller and all seven keyboard bindings fit in the attached settings panel.
- Notifications appear under the notch with a calm neutral palette and open their context by clicking the capsule.
- Meeting processing exposes six saved backend profiles, automatic or manual start, retry and reprocessing while preserving original audio and translations.

## 0.14.7 (104) — attached panels and compact language cards

- Captions reconnect when their visible rounded edge approaches Orbiz, including from the opposite side of the original dock.
- Attached panels trail group movement with a bounded spring and settle after release; free panel borders also drag the group while interactive controls retain their gestures.
- The language picker uses compact cards for the two speakers, with searchable choices and an explicit swap action.
- Wheel actions have clearer symbols, state indicators and short connected hover labels that fit the available screen space.

## 0.14.7 (103) — unified local version

- Consolidated the completed local developments in the canonical `VoiceLabSource` tree and one `VoiceLab.app` build.
- Conversation languages have separate searchable pickers; captions can detach and rejoin, and attached controls move together.
- Translation models can reconnect without replacing the recording session; WebSocket recovery and direct problem navigation are included.
- The inner Orbiz mark turns blue for enabled outgoing translation and responds only to the user's microphone; redundant outer activity rings are removed.
- Bundled meeting processing keeps original audio, translated audio, live text, transcription and workflow results in one meeting folder, with history, processing settings and explicit reprocessing.

## 0.14.7 (101) — calmer jelly, natural tear-off

- Jelly response reduced by about a third.
- Tear-off and docking are one liquid union of a wall mound and a drop (`OrbMeniscus.swift`): the mound drains, the neck thins and snaps, the drop ends as an exact circle. One glass lens lives through the whole move.
- The mark no longer has its own 0.18 s pose animation, so it cannot lag behind the glass on a fast release.

## 0.14.7 (98) — soft Orbiz

- The docked Orbiz and the free drop behave like jelly: hover swells with a soft overshoot, the crown leans toward the pointer, dragging leaves a tail that swings and rests round.
- Paint, mark and click contour share one physics pose (`OrbJelly.swift`); its display link sleeps at rest. Reduce Motion keeps the still shape.

## 0.14.7 (97) — repository consolidation

- Canonical source-only tree, build/test/release commands, publication allowlist, CI and developer documentation.
- Release packaging no longer includes historical benchmark results or personal call materials. Build caches are temporary by default.
- Preserved the existing application identity, provider configuration, and audio logic.

## 0.14.7 (96) — Orbiz stability

- Removed the duplicate circular hover layer from the hub, preserving the single shared glass surface.
- Constrained the logo, maximum speech pulse and recording indicator to the visible glass at screen edges and corners.
- Added 40 edge/corner regression assertions; local signed build passed 4,164 assertions.

## 0.14.7 (95) — Orbit identity

- Original Orbit logo, unified app and menu-bar icons, and voice-reactive central mark.
- Consolidated earlier 0.14.7 improvements including session language setup, ten interface languages, navigation, consent, shortcuts, recordings and automatic call review.
