# Original audio, translation handoff and local VAD

The outgoing original microphone is 24 kHz mono PCM16. Its ordinary route follows
capture/playout clocks and retains the existing 100 ms freshness window if the
consumer stalls. VAD never gates this route, ASR, provider turn detection, the
recording, or incoming translated audio.

```mermaid
flowchart TD
    M[Microphone PCM + source epoch] --> R{Original route}
    R -->|Live| L[Bounded live FIFO: unchanged PCM]
    R -->|Waiting behind translation| Q[Ordered original FIFO: unchanged PCM]
    Q -. analysis copy .-> V[Bounded worker: FIR 24 to 16 kHz + Silero]
    V --> G[Low speech probability AND calibrated acoustic floor]
    G --> P[Confirm pause interior by epoch and original frame index]
    P -. permission only .-> Q
    T[Translated speech finishes] --> O[Release the original epoch]
    Q --> O
    O --> C[Read on playout clock: skip confirmed pause interiors]
    C --> S[Existing pitch-preserving tempo: 1.06 / 1.12 / 1.20]
    L --> OUT[Virtual microphone]
    S --> OUT
```

## Model choice and packaging

Silero VAD **6.2.1**, MIT, upstream revision
`7e30209a3e901f9842f81b225f3e93d8199902b1`. It is a strong, small streaming
candidate, not a claim of universal superiority across microphones and noises.
See the [upstream project](https://github.com/snakers4/silero-vad) and
[authors' comparative evaluation](https://github.com/snakers4/silero-vad/wiki/Quality-Metrics).
The conversion retains FP32 precision and runs on CoreML CPU, without Python,
ONNX Runtime, a network request, or a model download during a call.

Each inference consumes **512 new samples at 16 kHz (32 ms)**, plus the previous
64 samples and explicit recurrent state. The context samples are not new audio.
A 25-tap, two-phase FIR resamples only the analysis copy. Its 0.5 ms nominal group
delay is covered by the pause-edge guards. Device callback boundaries do not
change inference windows. Epoch changes or missing analysis data reset all
recurrent, filter and confirmation state.

The 1,241,004-byte source model, upstream MIT license, hashes and reference
probabilities live in `VoiceLabSource/Resources/SileroVAD.*` and
`SileroVAD-LICENSE.txt`. The build compiles the model with Apple's
`coremlcompiler`; both source weights and provenance belong to the build manifest
and the explicit publication allowlist. The VAD is the small bundled model
exception; translation, ASR, LLM and TTS providers remain separately configured.

To reproduce the conversion in an isolated Python environment, install
`torch==2.1.2 numpy==1.26.4 coremltools==9.0`, check out the pinned upstream
revision, then run:

```sh
python scripts/rebuild_vad_model.py --upstream /path/to/silero-vad --output /scratch/SileroVAD.mlmodel
```

The script checks upstream weights and validates its explicit-state form against
PyTorch before conversion. Compare generated model probabilities with the
committed upstream reference vectors; a serialized file hash may also depend on
conversion tool versions. Ordinary app builds do not run the conversion script.

## Permission to shorten a pause

- Admit and retain the original PCM first. Analysis has a separate serial worker
  with at most 500 ms of pending input. It never blocks capture or render on a
  model result. A cold model can miss the first opportunity to shorten a pause.
- Require speech probability at most **0.10** and the existing conservative
  acoustic floor check. A low VAD posterior alone cannot delete voice, music or
  a sustained tone. Stable low-level broadband noise needs 750 ms calibration;
  uncertain/louder/tonal backgrounds are preserved.
- Require at least **576 ms** of continuously eligible audio. Preserve **192 ms
  at each edge**, giving at least 384 ms of natural pause. Never infer the safety
  of old queued words from silence at the current microphone.
- Remove only confirmed, still-queued sample ranges on an ordered read. Retain
  at least 120 ms of queue and use the existing tempo controller for the rest.
  A 5 ms blend inside the protected quiet tail softens each splice.
- Late/missing/invalid analysis preserves samples. Queue overload drops analysis
  copies only; a subsequent source gap resets the detector. Model errors disable
  VAD for that flow and retain the existing speed catch-up. Hard cuts revoke
  compaction; old epochs cannot modify new audio. Original storage retains its
  24-second hard bound; if it overflows, the existing explicit overflow path runs.

VAD does **not** remove translation generation latency or time already scheduled
in the playback engine. Continuous speech still needs tempo catch-up. It cannot
guarantee perfect silence decisions or preserve lip sync while a translated
utterance has different timing. Recovery depends on available pauses, queue
length and playback state.

## Verification and diagnostics

Maintained offline tests cover upstream probability parity, resampling/context,
missing models, uncertainty, source gaps, epoch changes, shutdown, analysis
backpressure, exact PCM retention, FIFO limits and integration with real CoreML.
English/Russian eSpeak fixtures are synthetic. The integration test inserts a
seeded noisy pause between phrases and repeats it with speech attenuated to 3%.
This is software regression coverage, not proof of human whisper/noisy-call
accuracy. Inference p50/p95 is printed by the self-test. Flow shutdown logs only
frame counts, failure/analysis rejection counts and removed milliseconds, no PCM.

Before claiming live quality, listen to real microphone speech with breathy
onsets, whispered consonants, keyboard/fan noise, echo and overlapping speakers,
and measure capture-to-virtual-microphone delay. Keep the installed application's
active session intact while validating a separate candidate.
