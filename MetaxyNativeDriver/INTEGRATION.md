# Integration and decision record

Native has a distinct UID, bundle, factory and package identity. The existing
legacy `Between_UID` and saved user selection are preserved. Discovery recognizes
native only with its exact UID, virtual transport and stereo input/output
capabilities. Automatic initial discovery excludes native. An explicit missing
selection returns unavailable; no replacement device is selected. Provider
changes are permitted only while idle and no route diagnostic is running.

Application changes are limited to VirtualMicrophone discovery, AudioBackend
classification, DeviceSettings selection and regression tests. No UI redesign,
call graph or DSP change is required. Existing SharedLoopbackSafety and active
session guards remain in the owning app. A virtual bus has no per-call privacy.
Local tests do not establish real consumer visibility or hot-removal behavior.

The public packager retains its legacy default and GPL source/notices. Explicit
`--driver-profile native` produces a separate experimental product with the
original driver. Production requires Developer ID application/installer identities;
the app must also have a Developer ID Application signature. Notarization and
release acceptance remain separate gates. No packager installs/restarts/reroutes.

The implementation uses two C++ translation units plus header-only transport and
clock instead of the illustrative multi-directory layout in the specification.
The ownership boundary, ABI, test IDs and mandatory gates are unchanged. Frame
atomics use sequential consistency for a simple ownership proof; no optimization
was substituted for correctness. Ring retention 16384 frames is independent of
the zero additional transport delay selected from the measured native schedule.
TIMING.md records why the provisional 512-frame delay was rejected. Native matrix,
latency, silence and soak must verify this decision before native acceptance;
large legal callbacks can safely return missing-source zeros.

All code and fixtures here are original. Optional compatible reuse was authorized
by the owner, but no external implementation was necessary. Apple SDK declarations
and official API documentation are API inputs, not an imported sample driver.
