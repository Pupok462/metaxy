# Timing decision — native schedule UNCONFIRMED

Version 1.0.0, P0 decision before implementation. 48000 frames/second,
interleaved stereo Float32, maximum callback 4096 frames, ring 16384 frames.
The ring capacity is retention, not a latency declaration.

WriteMix at output sample S publishes [S,S+N). ReadInput at input sample T
requests [T,T+N). There is no additional transport delay. Public device/stream
latencies and safety offsets are zero. These properties describe transport;
client scheduling latency is measured separately and is not claimed zero.

Decision revision 2026-12-04, macOS 26.6.1 arm64: original provisional delay 512
was rejected by native measurements (Q256 client p95 21.35 ms; legacy 10.71 ms).
A metadata trace of the original schedule retained 2048 ordered read/write pairs
per quantum at Q128/256. In every pair, ReadInput(T) completed before WriteMix
(T+2Q); the source T was already written two cycles earlier. An extra 512-frame
shift delayed delivery further. Evidence: native QA timing-decision-analysis.json
and timing-lease-q128/q256.plist (exact source digest in each snapshot). These
observations are not a scheduling guarantee for other OS versions or scenarios.
TU10 independently reproduces read-before-future-write at Q128/256/512/1024/4096,
startup and a skipped write with a zero-delay oracle. N03 native matrix, latency
comparison, silence tests and N09 soak must validate the revised schedule.
Any source not yet published is silence; never a whole stale quantum. Ring
retention is not additional intentional delay. Large legal callbacks remain
bounded and may contain silence when their source interval has not arrived.

Zero timestamp period is 16384, separately from retention/delay. The Apple SDK
AudioServerPlugIn.h specifies a minimum 10923. On each first device IO lease after its final
release: anchor sample 0 at mach_absolute_time, publish a new epoch/seed. Elapsed
whole periods define sample time and host time from the same anchor and rational
mach_timebase_info. Queries do not advance the clock. Adding/removing a client
while others run preserves the epoch. Final balanced StopIO invalidates it; registration removal alone does not. A host clock
regression produces an error, not an invented timestamp. Sleep/wake and host
reload remain native gates. mach_absolute_time is the HAL host clock domain;
no wall-clock, timer thread or polling is used.

Examples for Q256: first read T=0 -> silence; write S=512; next read T=256
-> silence; write S=768; read T=512 -> source 512. A missing write at S=1024
yields zeros at T=1024 even if its modulo slot contains an older cycle. Native
evidence records ordering, timestamps, seed and public latency without PCM.

2026-12-11 consumed-buffer revision: retain the same clock, zero additional
delay, capacities and absolute positions. An actual N09 attempt stopped after
3726.033403167 seconds with one HAL overload/resynchronization, a 352-frame
client timeline gap and 256 frames of previous-period PCM in all four readers.
The driver saw a 512-frame WriteMix catch-up interval. The atomic tag proof
excludes an old-tag read but does not establish which host/client stage supplied
the stale PCM. Clearing consumed mutable WriteMix storage is a bounded defensive
change; the fake-host reuse regression is evidence for that case, not proof of
complete native recovery. The strict native oracle still treats every gap or
mismatch as failure, with no warmup exclusion or stitched duration.
