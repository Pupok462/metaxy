# N05 setter evidence contract

This original QA source has two distinct components. Neither starts audio, creates an IOProc, changes a default device, or performs a recovery write. Run the native component only on an approved idle test stand, after other QA jobs have ended. Keep complete stdout/stderr, exit status, the exact build/source manifests and JSONL files. A missing terminal, signal/deadline termination or a nonzero process exit is a failure.

`NativePluginABI` loads the explicitly pinned, root-owned installed executable in its own process. It resolves the factory and AudioServerPlugIn interface, initializes with a process-local rejecting host stub, and directly exercises the property callbacks. It makes no system AudioObject calls. The 28-case matrix requires exactly 23 `kAudioDeviceUnsupportedFormatError` returns (`'!dat'`, 560226676) and five supported no-op `noErr` returns. Rate and all four ASBDs remain identical. Host callbacks, IO clients and running state remain zero. Image bytes and metadata are identical before loading, after loading and after unloading. The local object IDs come from the compiled `Plugin.hpp`; they are exported as role bindings rather than inferred from the native server's object IDs.

`NativeFormatRejection` exercises the system client API against the same device UID, image SHA and loaded source SHA. It requires all three default UIDs as explicit arguments; it never adopts observed defaults. A complete whole-HAL device/process inventory must be idle before and after each setter. Native rate stays 48000 and virtual/physical formats stay Float32 packed interleaved stereo. It records stable disk metadata and loaded source identity in every read-only snapshot. Lists whose size is zero still use a non-null storage pointer for the data getter and require `noErr` and exactly zero returned bytes; getter errors are not ignored.

For each client setter a listener is installed first. The tool waits at least two monotonic seconds **after the setter returns and the return record is saved**, then removes the listener and checks the complete snapshot. Setter latency cannot consume this observation interval. Any notification, listener cleanup failure, state change, unexpected status, incomplete inventory or route change fails the component. Removal is also attempted on exception through the local listener owner. Process termination releases its client connection; incomplete evidence cannot pass.

The shared ordered case descriptor includes device/input/output role, nominal/virtual/physical property, exact requested value or all ASBD fields, invalid/supported classification, byte size, global scope and main element. Both components include the same descriptor. The matrix is: supported 48 kHz and unsupported 16/24/44.1 kHz nominal rates; for each input/output stream and virtual/physical selector, supported ASBD, three unsupported sample rates, mono Float32, and stereo Int16. No unspecified format field or format is silently normalized.

## Decision: callback errors and client acknowledgement are separate

The Apple SDK `AudioHardware.h` documentation for `AudioObjectSetPropertyData` describes asynchronous property changes and listeners. Its immediate `noErr` does not establish that the plugin callback accepted the ASBD or that a change completed. The `AudioServerPlugIn.h` driver-interface `SetPropertyData` callback has its own return status. `AudioHardwareBase.h` defines the unsupported-format constant and the virtual/physical ASBD selectors. Build evidence records the SDK identity and header hashes used for these contracts.

Therefore the direct ABI oracle remains exact. Client outcomes are `SUPPORTED_NOOP`, `REJECTED` only on the exact unsupported-format status, or `ACK_NO_CHANGE_OBSERVED` only for an unsupported stream-format request returning `noErr` with unchanged state and zero notifications through the full observation window. A nominal-rate `noErr` for an unsupported rate fails. An ACK is never renamed rejection, and two seconds without notification does not prove indefinite completion. This split does not waive callback errors, add a fallback, or alter the driver.

`n05_report.py` consumes both complete JSONL streams without ignoring extra records, checks the exact 28-case order and all predicates, and binds the same source SHA, image SHA, path and disk metadata. It reports `PASS_N05_SETTER_COMPONENTS_ONLY` with separate client outcome counts. Conversion remains `NOT_EVALUATED`, overall N05 remains `NOT_CLAIMED`. AudioUnit client conversion at 16/24/44.1 kHz, Int16 and mono requires separate native evidence and an explicit acceptance review.

## Timing and ownership

These tools are control-path diagnostics, with no real-time callback allocations. JSON/Foundation objects, format vectors and hash buffers belong to the invoking process. The plugin-local interface references and dynamic library have one RAII owner; it releases both interface references before unloading. The host stub remains alive until release. The native listener uses a process-lifetime atomic counter and a scope owner; its callback only increments that counter. There is one listener and one setter at a time. JSON output uses an exclusive new regular file and synchronous writes; evidence failure cannot produce PASS.

The local ABI process has a 15-second alarm. The native client has a 120-second alarm plus an explicit monotonic check before its success terminal. Each of its 28 cases has a full post-return two-second observation (at least 56 seconds total). The merger checks reported observation totals against total monotonic elapsed time and rejects a terminal at or beyond 120 seconds. A hard termination may leave partial JSONL; that is retained failure evidence. No timing threshold is relaxed to obtain a successful report.

## Build and run

Build outside the source tree. `DRIVER` is the final exported source root; `BUILD` and `OUT` are fresh absolute directories outside it. Headers must belong to that same reviewed source export. The all-input SourceManifest is computed from final sources including this document and tools; the resulting source SHA is supplied at runtime, avoiding a self-reference in source text.

```sh
SDK="$(xcrun --sdk macosx --show-sdk-path)"
CXX="$(xcrun --find clang++)"
"$CXX" -std=c++20 -O2 -Wall -Wextra -Werror -fobjc-arc -arch arm64 -mmacosx-version-min=15.0 -isysroot "$SDK" -I "$DRIVER/include" "$DRIVER/tools/NativePluginABI.mm" -framework Foundation -framework CoreFoundation -o "$BUILD/NativePluginABI"
"$CXX" -std=c++20 -O2 -Wall -Wextra -Werror -fobjc-arc -arch arm64 -mmacosx-version-min=15.0 -isysroot "$SDK" "$DRIVER/tools/NativeFormatRejection.mm" -framework Foundation -framework CoreAudio -o "$BUILD/NativeFormatRejection"

"$BUILD/NativePluginABI" --image "$IMAGE" --source-manifest-sha256 "$SOURCE_SHA" --binary-sha256 "$BINARY_SHA" --jsonl "$OUT/abi.jsonl"
"$BUILD/NativeFormatRejection" --uid audio.between.virtual-microphone.native.v1 --source-manifest-sha256 "$SOURCE_SHA" --binary-sha256 "$BINARY_SHA" --image "$IMAGE" --default-input-uid "$INPUT_UID" --default-output-uid "$OUTPUT_UID" --default-system-output-uid "$SYSTEM_OUTPUT_UID" --jsonl "$OUT/client.jsonl" --authorize-property-probe
/usr/bin/python3 -I -B "$DRIVER/tools/n05_report.py" --abi "$OUT/abi.jsonl" --client "$OUT/client.jsonl" --source-manifest-sha256 "$SOURCE_SHA" --binary-sha256 "$BINARY_SHA" --default-input-uid "$INPUT_UID" --default-output-uid "$OUTPUT_UID" --default-system-output-uid "$SYSTEM_OUTPUT_UID" --output "$OUT/components.json"
```

Both tools refuse root, invalid arguments and an existing output file. The native tool requires an explicit authorization flag. The stand owner records the exact installed bundle/image and loaded identity before and after, process exit/cleanup, and protected app/session preservation. If root participates in surrounding staging, owner-side app byte hashes and root-side exact process/argv identity remain separate proofs; no root Desktop traversal or TCC workaround is needed. Neither a writable image copy nor an unrelated image path can replace that external installed-image binding.

Offline controls (no AudioObject calls):

```sh
/usr/bin/python3 -I -B "$DRIVER/tools/test_n05_report.py"
```

Actual native retesting is required after a final all-input source manifest or executable changes. Prior failures and earlier binary evidence remain historical; this source addition does not promote them.
