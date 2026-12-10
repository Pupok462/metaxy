# HAL contract

Apple macOS SDK AudioServerPlugIn.h, AudioHardwareBase.h and CFPlugInCOM.h are
API declarations, not implementation inputs. Static objects: plugin 1, device 2,
input stream 3, output stream 4. Main element only; invalid scopes/elements are
unknown-property errors. No controls, boxes or dynamically created objects.

Common global properties: BaseClass/Class/Owner (UInt32), Name/Manufacturer
(retained CFStringRef), OwnedObjects (AudioObjectID[], optional class-ID qualifier).
Plugin: BundleID (retained CFStringRef), DeviceList (ID[]), TranslateUIDToDevice
(CFStringRef qualifier -> ID or unknown), ResourceBundle (retained empty CFString).
Device: DeviceUID/ModelUID (retained CFString), TransportType/ClockDomain/Alive/
IsRunning/IsHidden/ClockIsStable/ClockAlgorithm/ZeroTimeStampPeriod (UInt32),
NominalSampleRate (Float64), AvailableNominalSampleRates (one AudioValueRange),
Streams (ID[], global or input/output), ControlList (empty), RelatedDevices (ID[]),
PreferredChannelsForStereo (two UInt32, directional), Latency/SafetyOffset/
CanBeDefaultDevice/CanBeDefaultSystemDevice (directional UInt32), Icon (CFURLRef).
Stream global: IsActive/Direction/TerminalType/StartingChannel/Latency (UInt32),
VirtualFormat/PhysicalFormat (ASBD), AvailableVirtualFormats/AvailablePhysicalFormats
(one AudioStreamRangedDescription). Fixed IsActive=1. Only setting current nominal
rate, current stream format or IsActive=1 succeeds idempotently; incompatible
values fail without state change. No mutable topology/config request is issued.
Perform/Abort reject unrequested actions. Create/Destroy return unsupported.

All fixed scalars need their exact minimum size; Get reports actual written size.
Lists copy whole available elements that fit. Invalid/null size/data/qualifiers
return checked errors. CF results are +1 for caller release. Supported properties
are executable table-driven descriptors in Properties.cpp; host tests enumerate
all advertised selector/scope/element combinations and short/oversized data.
First/last start changes IsRunning: notify host outside control mutex, never RT.
Duplicate Add is idempotent. Start/Stop for registered IDs acquire/release
balanced device IO leases, independent of the client identity passed to Stop.
Repeated Start acquires another lease; Stop at zero is a documented no-op.
Overflow is rejected. Unknown Remove/Start/Stop fail. Registry capacity 128,
no growth. Removing a registration does not release a device IO lease: the host
can coalesce many public clients into one device start and later stop with a
surviving client's ID. Only final Stop ends the epoch. Client bundle/pid are not
retained because unused. This replaces the original per-client started boolean:
macOS 26.6.1 remote driver service supplied Start(755), Remove(755) with client
783 still streaming, then Stop(783). TU08 reproduces that exact ownership handoff;
NativeCrash exercises actual SIGKILL and reconnect. No RT callback reads registry.

StreamConfiguration, BufferFrameSize and IOProcStreamUsage are public HAL-derived
properties, NOT implemented by this plug-in. NativeProbe checks public values.
ReadInput/WriteMix are the only DoIO operations, in-place. Thread/Cycle are only
accepted by Begin/End. Invalid device/stream/operation/time/size produces errors;
legal input buffers are zeroed on invalid time, oversized requests are rejected
without touching an untrusted extent. Input-only is silence, output-only has no
reader cursor. Realtime client's ID is not dereferenced by IO: HAL owns callback
lifecycle and already mixes clients. Native host behavior remains N01–N09.

Custom bten control is a +1 CFNumber (0/1), declared CFPropertyList for remote
HAL marshaling. None means no data in the SDK, not opaque scalar bytes. btrp is
a +1 dictionary. NativeMetrics owns/releases replies; changes require idle.

## Consumed mixed-buffer storage (2026-12-11)

WriteMix's `ioMainBuffer` is mutable in-place callback-scoped storage owned by
HAL. After synchronously copying the supplied full mix into our separate atomic
transport, clear exactly `frames * bytesPerFrame` in that supplied extent. A
valid-time write during an unavailable clock snapshot is also cleared and not
published. Invalid argument/time errors do not claim to consume the buffer. No
pointer or asynchronous ownership survives the callback. No per-client mixing,
ProcessOutput tap or reader-side clearing is introduced. A fake host reuses a
512-frame consumed buffer after one 16384-frame period, refills only its trailing
256 frames, and verifies silent prefix plus exact fresh suffix for four readers;
this regression failed against the prior runtime. Native catch-up behavior and
continuous soak remain separate acceptance gates.
