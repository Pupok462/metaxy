# Ownership and memory-model proof

P0 decision, before implementation/optimization. C++20, ARM64 lock-free uint64
atomics required at compile time. Static singleton storage is never reclaimed.
Control mutex protects registered identities and the balanced device IO lease
count; RT never touches that table. Registration removal does not revoke a host
IO lease. First acquisition/final release alone transition the clock.
No heap-owned pointer or CF object crosses into transport/clock callbacks.

Each ring slot holds atomic sequence, absolute sample, epoch and packed stereo
bits. All slot accesses use sequential consistency. Writer takes one strong CAS
from even sequence to odd; on collision it drops that slot without retry. It
publishes tag/payload, then the next even sequence. Readers take two sequence
snapshots around atomic tag/payload loads. An odd, changed, exhausted sequence,
wrong epoch or absolute sample yields zeros. Under the single total order of
seq_cst operations, equal even sequences imply no writer's odd/publish interval
intersects the reads, so tags and payload belong to that committed publication.
A non-atomic payload seqlock would be a data race; this implementation has none.
Sequence exhaustion fails closed before wrap (no ABA). No reader cursor exists.
HAL supplies WriteMix already mixed; each callback is copied once, not summed.
Overlapping writes are serialized per slot with one attempt, never a spinlock.

Clock/control snapshot uses atomic fields and a sequence under the control mutex.
RT reads at most two attempts; a concurrent transition yields invalid/silence.
Old in-flight writes retain the captured epoch and cannot be read in a new one.
Read validates the control sequence again after copying and zeros the entire
legal buffer if the epoch changed. Publication is the linearization point;
a transition immediately after the final check belongs to the next operation.
Reset never clears/free/reallocates the ring. A dropped slot has its old absolute
tag and cannot be mistaken for new audio. Counters are saturating atomic values.

Callbacks have bounded O(frames) work with max 4096, no allocation, CF, logging,
file/network IO, locks, waiting, exceptions or reclamation. Test instrumentation
interposes allocation/free, mutex calls, IO and sleep for the callback thread;
static RT call graph audit complements it. Sanitizer builds are separate from
release measurements. This proof does not establish HAL's native scheduling.

## Optional native bench metadata

Telemetry is allocated once inside the process-lifetime State (less than 512 KiB),
with 4096 fixed event slots and 2049 histogram counters. It stores only operation,
frame count, absolute sample, epoch and mach tick timestamps; never PCM. Controls
can enable/reset/disable only under the control mutex while no client is started.
Default is disabled. RT performs one relaxed enabled load. When enabled, a
scope guard brackets the entire functional DoIO/GetZeroTimeStamp/Begin/End path,
including validation, initial clock snapshot, zero fill and epoch revalidation;
all early returns are included. Event operation codes are 1=ReadInput,
2=WriteMix, 3=GetZeroTimeStamp, 4=Begin/End. Optional metadata publication runs
after the exit timestamp and is excluded. This boundary is explicit in schema 2
and is not claimed as timing including diagnostic publication or HAL IPC work.

Each trace slot has atomic payload and a sequence CAS with one attempt. A
contested slot is omitted and counted, never waited for. Snapshots copy each slot
once and reject a changed sequence. Histogram additions use lock-free 64-bit
atomics. Maximum is a conservative power-of-two upper bound published by atomic
OR: concurrent shorter measurements cannot lose a longer duration. No dynamic
allocation, CF, logging, I/O or lock occurs in RT. CF dictionaries/arrays used by
'btrp' are created only on the property control path and returned with +1
ownership. The HAL custom-property declarations identify the plist for marshaling.
TU18 verifies concurrency, bounded size, idle controls and ownership; TU18 also
executes enabled transport recording under the RT interposer.

## Returning consumed HAL storage (2026-12-11)

The WriteMix source is not retained: each stereo payload is copied into atomic
owned slots before return. Only after this copy completes is the mutable in-place
HAL source extent zeroed. This prevents our consumed mix from remaining in reused
HAL storage. It does not erase any owned transport slot, serialize readers,
perform custom mixing, or change absolute sample/epoch validation. The memset is
bounded by the existing 4096-frame limit, uses no allocation/lock/reclamation,
and is included in callback timing and RT-interposer tests. A missing clock
snapshot publishes nothing and clears a valid supplied output extent. HAL must
not concurrently use callback-owned in-place storage while the operation runs.
