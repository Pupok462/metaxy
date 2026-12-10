# N07 timing and ownership proof

Status: design fixed before performance tuning. This is a QA client, not a driver
change. No native stream or power operation has been executed by this agent.

The source contract is supplied explicitly to prepare_n07_assets.py as an exact
source tree, SourceManifest.json and matching BuildReport.json. The generated
external config pins that source-manifest SHA-256 and the actual driver binary
SHA-256. Both are required runtime values; no historical build is a default.
The build proof records actual header and QA source hashes separately.

## Timeline and oracle

Only `audio.between.virtual-microphone.native.v1`, virtual transport, 48 kHz,
interleaved native Float32 stereo is eligible. Both stream-usage directions are
set and read back independently for each client. Two readers and one writer are
separate IOProcs. The synthetic samples are exactly representable binary
fractions below 0.032; no physical input or speaker is used.

For every writer frame the oracle atomically publishes absolute sample tag,
generation and packed 64-bit stereo PCM. For every reader frame the expected
value is the matching tag and generation at the frozen driver's declared delay,
or exactly zero when absent. This tests independent readers without advancing a
shared cursor. Fixed capacity 16384 matches the driver's retained transport
window; every callback rejects more than 4096 frames. Unwritten, overwritten,
in-flight or old-generation oracle entries yield zero, never a stale payload.

Phases are: 0 scored initial silence/duplex; 1 observed actual sleep/recovery;
2 scored fresh-lease silence; 3 scored fresh duplex; 4 scored drained silence.
`willSleep` switches phase to 1 atomically. This phase retains mismatch, invalid,
gap, frame and clock counters, but has no continuity pass criterion. The root
controller independently requires an exact IOKit willSleep, willPowerOn,
hasPoweredOn pair and a pmset Sleep plus full Wake log. The measured suspended
duration is the delta of mach_continuous_time minus the delta of
mach_absolute_time, scaled by the recorded Mach timebase. Wall-clock passage,
DarkWake alone or a stopped process is insufficient.

After full wake the controller sends a new marker. Every active IOProc is
balanced-stopped before generation changes. A new lease must have a nonzero seed
different from both pre-sleep and held-after-wake seeds. The latest telemetry
PCM epoch must match that seed; adding a writer must keep it unchanged. The
telemetry's beginTicks is callback metadata, not the driver's returned timestamp
host value. Actual IOProc timestamps independently require contiguous sample
intervals and host/sample slope error at most 1000 ns in every scored awake
phase. No clock continuity across sleep is asserted.

Every reader frame in phase 2 must be zero, including its first callback and
first frame. Every scored awake frame is compared; there is no startup or warmup
discard. A callback straddling a true phase-1 power boundary is retained in phase
1. Awake-to-awake phase boundaries stay scored in the starting phase. Phase 4
begins only after one second without a writer, exceeding the retention window.

Idle sleep cycles have no open IOProc during sleep. Their post-wake-only client
checks the fresh seed/PCM epoch, first-frame silence, stable writer admission,
exact duplex and drained silence. They cannot compare a pre-sleep lease which
did not exist.

## Ownership and real-time bounds

Each IOProc owns its HAL buffers only for that callback and never stores buffer
pointers. The writer is the sole writer of oracle slots. All slot fields and
sequence values are atomic with sequentially consistent ordering. Readers make
one bounded sequence/payload/sequence observation; an odd or changing sequence
rejects the value. No non-atomic seqlock payload race exists. Different readers
write different counter arrays. A client's HAL callback thread is the sole
writer of its timestamp history and counters. The controller reads counters
after every IOProc has stopped.

The generation is immutable for the lifetime of every active callback. It changes
only after all AudioDeviceStop calls succeeded. If any stop fails, changing the
generation and starting a new lease is prohibited. Callback objects, slots and
counter arrays remain alive until all IOProcs are stopped/destroyed. Failure is
reported if balanced teardown cannot be proved.

The power callback and controller communicate using atomic phase/event counts.
The power callback acknowledges sleep promptly and performs no file IO. Audio
callbacks use fixed storage, bounded frame loops and atomic operations; they
allocate nothing and invoke no property, file, mutex, sleep or run-loop API.
Maxima use a single load/store because each client has one callback writer.
Property queries, telemetry CF ownership, file writes and whole-HAL isolation
checks occur only on control threads.

The build requires 64-bit and unsigned atomics to be always lock-free. If a
balanced HAL stop cannot be proved, the QA process writes FAIL and exits at the
process boundary without unwinding callback-owned stack state.

Telemetry is enabled only after the exact device and complete whole HAL are
idle and telemetry was originally disabled. An enable attempt is tracked even
if readback fails, so cleanup still attempts restoration. Cleanup disables it
only after the whole HAL is proven idle. A foreign active/unknown consumer
prevents this mutation and causes FAIL with required recovery, rather than
resetting another session's state.

## Privilege and power boundaries

The root controller owns only power scheduling and its evidence directory. The
synthetic child drops supplementary groups to staff, then GID20 and existing
owner UID501 before exec of the immutable approved binary. READY and final
reports record real and effective UID. HOME remains the reviewed existing owner
HOME; TMPDIR is private to that child. No account, GUI login, non-admin or TCC
claim is inferred. The mandatory same-spawn awake smoke must PASS before any
sleep request. The parent preserves user sessions and supplies fresh reviewed
app/default/preservation guards using owner byte hashes plus root kernel identity,
without root traversal of the owner's Desktop.

Every wake has a unique owned absolute date and owner. Cleanup cancels that exact
event and verifies the owner is absent; it never changes repeating events or
foreign schedules. Signals target only Popen-owned children/process groups.
Forced termination fails acceptance and records a telemetry-recovery obligation.
No foreign caffeinate, app, launch agent or active UI fixture is terminated.

The root coordinator checks raw path components before resolving them; symlink
components are rejected. JSON input is bounded to 1 MiB and hashed files to
32 MiB, opened with O_NOFOLLOW and checked as regular files through their file
descriptors. The immutable review marker must match the config, asset hashes
and bootstrap hashes for Python, pmset, the controller and its lifecycle import.
The open also uses O_NONBLOCK so a FIFO replacement cannot block before fstat.
The descriptor must retain its size, identity, mode, owner, link count and
nanosecond modification/change times across the complete bounded read; bytes
read must equal the initial regular-file size. Mutable QA READY/RESULT JSON
must have exactly one link both before and after reading.

## Provenance

NativeSleepDuplex.cpp and PowerEvents.cpp are original QA code for this task.
The original project's NativeSuite.cpp HAL usage pattern and the frozen
Core.hpp, ProbeHAL.hpp and ProbeSupport.hpp contracts are used with their
existing copyright notices. No GPL legacy source, tests or scripts were copied.
Python controllers are original task code using Python's standard library and
system command interfaces. Primary local SDK headers define IOPower messages and
Mach clock behavior. Source hashes, compiler/SDK identity, commands and output
binary hashes belong in N07-BUILD-PROOF.json; later optimizations require a new
proof and regression evidence.
