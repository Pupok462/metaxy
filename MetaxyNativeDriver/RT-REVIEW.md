# Real-time review (arm64, release)

The actual entry points are `edgeIO` (Begin/End), `doIO`, and `timestamp`.
`edgeIO` only validates driver/device, frame count, operation and cycle pointer.
`doIO` calls pointer/ID validation, bounded memset, finite/floor sample validation,
Clock snapshot/unchanged and Transport read/write. Optional metadata tracing is
disabled by default. When explicitly enabled while idle, DoIO also reads the
mach clock and records bounded atomic counters/histogram and one fixed event
slot. Recording has one strong CAS attempt, no retry loop, allocation or host
callback. Its fixed storage is below 512 KiB. Concurrent snapshots may omit
contested event slots and expose a lost-event count; duration maxima are
conservative power-of-two upper bounds. Each legal buffer is at most
4096 frames. Read visits each frame once, with two sequence loads; write visits
each frame once, with one strong CAS. Diagnostics use one strong CAS, never a
retry loop. Clock snapshot has two attempts. All concurrently accessed payload,
tags and clock fields are lock-free atomics; see MEMORY-MODEL.md.

`timestamp` reads mach_absolute_time and computes the anchor-derived whole-period
sample/host pair. No host callback is made in these paths. No client table, mutex,
CF object, string, allocation, logging, file, network or arbitrary function pointer
is reachable from them. libc memset/memcpy/floor and compiler arithmetic helpers
are permitted bounded operations. Startup constructors, Initialize, client
registration, property access, reference counting and host notification are
control paths. Their CF/mutex work is deliberately outside the RT paths.

The test-only injected RTHooks dylib marks the callback thread around actual
loaded bundle calls. A separate RTSentinel dylib first deliberately invokes
allocation/free, mutex, write and sleep; at least ten detections are required.
Only after that positive control are counters reset. TU12 then requires zero
detections across 10000 release I/O cycles. Neither test library is packaged.
ASan/UBSan and TSan runs are separate and do not claim RT timing measurements.

Final evidence also retains release disassembly/symbol/dependency audit and
actual source hashes. This review proves bounded code structure and the tested
calls, not native Core Audio scheduling or the R06 timing threshold. Native
callback traces, legacy comparison and 8-hour soak remain mandatory gates.

Schema 2 optional timing brackets the whole functional RT callback with a
scope guard, including argument checks, clock snapshot, zero fill, transport and
epoch revalidation. Early returns are measured too. DoIO, timestamp and Begin/End
are included; default-off publication itself follows the exit timestamp and is
excluded. The explicit boundary is retained in each plist and must not be hidden
when assessing R06. Native timestamps do not include HAL IPC or exclusive driver
CPU. Metadata can establish observed ordering, not future HAL guarantees.
NativeMetrics creates and releases CF lists on the control path only. Native
bench samples both the whole Core Audio host and exact native remote helper;
a separate baseline and legacy comparison are required.
The source-manifest digest returned by the loaded HAL identifies its build
inputs independently of a newer bundle already present on disk.
