# Public audio fixtures

The six public audio resources are synthetic and reproducible. They contain no
human recording, cloned voice, call audio or personal information. The earlier
undocumented fixtures were preserved only in local preparation evidence and are
not part of the new public source snapshot or its history.

Speech is generated with **eSpeak NG 1.52.0**, a separate GPL-3.0-or-later tool,
from the neutral original text embedded in `scripts/generate_test_audio.py`.
The short clips ask why an architecture was chosen. The longer fictional project
story retains the January, Thursday and September anchors used by the opt-in
cloud smoke test. Speech is mono, 24 kHz, signed 16-bit little-endian PCM.
`SwitchSmoke.wav` has a canonical 44-byte PCM header. The two short drop sounds
are original sine tones generated mathematically, at 48 kHz.

The generator is not run by ordinary builds and does not call paid APIs. To
reproduce into a separate directory with eSpeak NG and ffmpeg installed:

```bash
python3 scripts/generate_test_audio.py --output /tmp/metaxy-audio-check
```

Compare output hashes against
`VoiceLabSource/Resources/TestAudioProvenance.json` before replacing anything.
The ledger records the exact scripts, voices, engine, resampler, format,
durations and hashes. Different synthesis/resampling versions can change
bytes; review the resulting audio and update the ledger deliberately.
`make verify` rejects missing, unexpected or changed fixtures.

These examples verify software behavior, not the quality of a personal voice,
real-call performance or a provider's translation. The eSpeak executable and
voice data are not included in the application or source archive.
