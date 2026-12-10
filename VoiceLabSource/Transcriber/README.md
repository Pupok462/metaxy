# VoiceLab folder processor

This is the production post-call backend bundled into VoiceLab. Its input is a
closed VoiceLab meeting folder, never a microphone or a meeting URL.

Origin: the prepared `mt-work` VoiceLab adapter and processor chain at commit
`35260b6ab35c799325586d89a928893117788891`. The independent recording, meeting
joining, OpenWhispr publishing and legacy cloud bridge entry points are removed.
Personalization, credentials and personal recordings are not copied here.

## Contract

```sh
python3 transcribe.py --voicelab /absolute/meeting/folder \
  --model /absolute/ggml-model.bin \
  --voicelab-processor-config /absolute/processors.json
```

- `manifest.json` schema 1 must describe a complete, valid capture. Original
  WAVs are recognized locally and mapped through their explicit sample clocks.
- Raw ASR responses, health/provenance and immutable transcript revisions are
  retained under `processors/meeting-transcribe/<revision>/`.
- Incoming ASR and `diarization.py` run independently on the complete immutable
  original track, then `alignment.py` joins their timestamps. The bundled
  sherpa-onnx segmentation/embedding pair or an explicit JSON command supplies
  acoustic turns. Separate microphone audio is always self; imported mixed audio
  has anonymous speakers. STT speaker labels remain raw metadata and never replace
  the acoustic pass. Word timestamps permit text splits at speaker changes;
  text-only responses retain the full text with uncertain speaker candidates,
  without re-recognizing cropped audio. Overlap is not source separation.
  `METAXY_DIARIZATION_CONFIG` is a child-only snapshot. Failed diarization keeps
  the ASR text and an explicit warning; retries reuse ASR and retry the diarizer.
  Native segmentation padding is clipped to captured samples. Command outputs
  must have valid bounds. See [model connections](../../docs/model-connections.ru.md).
- Local Whisper timestamps extending into model padding are clipped to captured
  samples; original boundaries are retained in `model_boundary_adjustments` in
  the saved ASR response. External adapters must return valid captured bounds.
- Translation WAVs remain in the meeting folder. Unknown playback alignment
  stays unknown; no latency or utterance pairing is inferred.
- `meeting_context.py` adds bounded, session-validated live source/translation
  text to every processor input. Receipt times are not audio alignment.
- `reconcile` reviews only disputed words and speaker assignments, using text
  context and diarization candidates. It never hears the audio or identifies
  a person from the topic. Validated decisions, unresolved passages and source
  IDs are saved in a derived revision; raw ASR remains unchanged. The LLM pass
  can be disabled in recording settings. A failed pass remains retryable.
- Mandatory `clean` changes text only and preserves segment IDs, speakers and
  timing from the validated reconciled revision (or raw transcript on failure).
  `review` depends on validated clean output. Additional processors use
  `processor.json` specs, declared dependencies, outputs and bounded execution.
- One lock covers ASR and processors. Revisions include inputs, backend settings,
  prompts/code and meeting context. Failed processing preserves capture and
  previously completed results; retries reuse valid completed revisions.
- LLM adapters support Ollama, OpenAI-compatible HTTP and explicitly configured
  noninteractive CLI commands. Secrets arrive through child-only environment
  variables supplied by the app's Keychain boundary. No paid default is chosen.
  Ollama supplies the output JSON Schema in the system prompt and uses schema
  transport for structured processors. Review uses JSON mode to preserve
  Markdown line breaks while keeping the same output validation. These requests
  disable thinking and explicitly allocate a 16,384-token context. Its backend entry
  can override `context_tokens` (2,048–131,072); choose a window supported by the
  model with room for both the meeting envelope and response. Longer meetings
  may require a larger window and more memory. Invalid JSON or contract changes
  receive one retry with validation feedback; a second failure stays an error.

Runtime binaries are supplied locally during the app build, not tracked in Git.
`VOICE_LAB_ASR_RUNTIME` overrides their directory. Otherwise the build uses the
ignored local `VoiceLabSource/TranscriberRuntime/` directory when present, then
the existing OpenWhispr runtime. Keep a validated complete runtime in that local
directory to preserve its models across rebuilds; TitaNet is copied when present
and preferred by diarization, with CAMPPlus retained for older supplied runtimes.
An incomplete local runtime fails the build instead of silently changing models.
The speech recognition model can be selected in
the app; existing OpenWhispr model files may be reused read-only. Optional repair
terms live in the app's `Processing/dictionary.txt`, never in this source tree.

Tests use synthetic WAVs and local fake HTTP/CLI backends. Synthetic ASR bypass
requires both explicit CLI test options and `VOICELAB_ALLOW_TEST_FIXTURES=1`;
normal app launches never set them. Run `make test` from the repository root.

User setup and folder layout: [meeting processing](../../docs/meeting-processing.ru.md).
