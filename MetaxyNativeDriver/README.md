# Metaxy Native 1.0.0

Original, standalone macOS AudioServerPlugIn. No app, account, network service or
physical audio device is needed by the plugin. This is a development build;
native timing, calls and production acceptance remain unverified. See the final
TEST-REPORT rather than inferring native support from successful host tests.

The device is `Metaxy`, UID `audio.between.virtual-microphone.native.v1`,
48 kHz native packed interleaved Float32 stereo. Writes are HAL's already mixed
WriteMix buffers. Readers address absolute samples independently. Unwritten,
overwritten and previous-epoch intervals return zero. The fixed retention is
16384 frames; additional transport latency is zero, maximum operation 4096.
See TIMING.md, MEMORY-MODEL.md and HAL-CONTRACT.md before changing these values.

Build with Apple command-line tools and Python 3 (standard library only). All
outputs must be new/empty directories outside this source directory. These
commands never install or restart anything:

```sh
python3 MetaxyNativeDriver/build.py build --output "$RUN/build"
python3 MetaxyNativeDriver/build.py test --output "$RUN/tests"
python3 MetaxyNativeDriver/build.py test --sanitizer address-undefined --output "$RUN/asan"
python3 MetaxyNativeDriver/build.py test --sanitizer thread --output "$RUN/tsan"
python3 MetaxyNativeDriver/build.py package --profile development --output "$RUN/package"
python3 MetaxyNativeDriver/tools/rebuild.py --output "$RUN/rebuild"
python3 MetaxyNativeDriver/tools/report.py validate "$RUN/TEST-REPORT.json"
```

Only arm64 is currently implemented. Deployment target 15.0 does not establish
native validation on macOS 15 or any other release. resources/compatibility.json
records identities, format, limits, app compatibility and validation status.
Release tests use a dyld-injected test-only RT interposer and a separate negative
control library. A dead interposer fails TU12. ASan/UBSan and TSan run separately;
Darwin LeakSanitizer is unsupported, so it is explicitly disabled. No sanitizer,
test interposer, fixture or source is included in the driver bundle or package.

The bundle hash is SHA-256 of build.py's canonical sorted tree manifest (UTF-8,
compact JSON, sorted object keys, no newline). It includes relative paths, file
sizes/hashes, octal modes, directories and symlink targets. The executable and
package also have separate ordinary SHA-256 values. SourceManifest enumerates
all inputs, their hashes and provenance. tools/rebuild.py exports only this tree,
rebuilds it independently and compares normalized unsigned Mach-O plus resources;
code signatures and linker UUID are explicitly excluded from this comparison.

For app integration, explicitly select the Native row while idle. Installation
alone never selects Native. Saved legacy or missing UIDs are preserved with no
fallback. Native is a shared system bus; the existing app consumer policy still
blocks unknown or competing readers. It is not a private per-call channel.
The default installer remains legacy; choose native explicitly:

```sh
python3 scripts/package_installer.py --app "$VERIFIED_APP" \
  --driver-profile native --profile development --output "$RUN/combined"
```

The native package contains no legacy component. Legacy source and GPL notices
are preserved in the repository and legacy distributions. The original native
source is GPL-3.0-only as well: see LICENSE, PROVENANCE.md and
resources/provenance.json. The standalone export and driver bundle include the
license text. This does not establish
production or native lifecycle acceptance.

System installation, audio host restart, reboot, route changes and real-call QA
require the owner's explicit confirmation. First prepare a reviewed package and
hash, inspect current clients and create a rollback plan:

```sh
python3 MetaxyNativeDriver/tools/lifecycle.py plan --package "$PKG" \
  --sha256 "$SHA256" --output "$RUN/install-plan"
"$RUN/build/NativeProbe" discover --uid audio.between.virtual-microphone.native.v1 \
  --json "$RUN/discovery.json"
```

The plan tool is read-only; it never invokes installer, sudo, pkgutil --forget,
deletion, Core Audio restart or reboot. Installation uses the standard system
installer, root:wheel ownership and only the exact new HAL bundle path. Arrange
an authorized reboot with clients closed; registration is a separate native test.
Do not remove or replace BlackHole or Between.driver. Reinstall/upgrade preserves
the UID. Before replacing an existing Native bundle, back it up with metadata,
verify its old tree hash and retain the exact old package and receipt metadata.
Rollback restores that exact bundle/package while clients are stopped, followed
by a separately authorized reboot. Native packages explicitly disable bundle
version skipping, require the same bundle identifier at the fixed HAL path and
atomically replace the bundle. This allows an explicitly selected older known-good
version to replace a newer one; the expanded package policy is audited. A receipt
alone does not prove replacement: verify installed tree and loaded source identity.
Run `python3 MetaxyNativeDriver/tests/test_package.py` for offline package controls.
The supported uninstall tool defaults to a
read-only dry-run. It requires the installed canonical bundle tree hash and the
reviewed NativeInventory executable's ordinary SHA-256:

```sh
python3 MetaxyNativeDriver/tools/uninstall.py \
  --bundle-tree-sha256 "$INSTALLED_TREE_SHA256" \
  --inventory "$VERIFIED_NATIVE_INVENTORY" --inventory-sha256 "$INVENTORY_SHA256" \
  --output "$RUN/uninstall-dry-run"
```

To remove the component after reviewing the dry-run, run the same reviewed script
as root with isolated Python (`/usr/bin/python3 -I`), `--execute` and a **new root-owned, non-writable, same-volume output
path**, for example `/var/root/NativeUninstall-20261205` (use its canonical
`/private/var/root/...` path). Review the script/helper hashes before granting root
execution: the helper's supplied hash is an explicit trust decision, not a
sandbox for arbitrary programs. The tool pins its verified Mach-O bytes into the
protected output before executing it, without a shell or inherited loader env.
Execute also rejects extended ACLs on the output ancestry.
It refuses symlinks, unexpected bundle/signing/receipt identities, payload outside
the exact component, incomplete HAL visibility, any active audio client and Native
being a system default. All audio clients must remain closed through removal.

Before removal it retains a verified bundle copy, exact raw receipt plist/BOM,
identity, tree manifest and idle/default snapshots. It atomically moves only
`/Library/Audio/Plug-Ins/HAL/BetweenNative.driver` into that retained directory and
forgets only `audio.between.VirtualMicrophone.Native.pkg`. No recursive deletion,
legacy/app-data/default/preference changes, restart or reboot is performed. Keep
the whole output for rollback. A failure after the move is explicitly reported
as partial; the retained bundle/receipt are not erased. HAL may retain its loaded
registration until a separately authorized restart. Verify the exact UID absent
and defaults/legacy unchanged after that restart before calling uninstall passed.

Run portable uninstall controls without an installation, then optionally verify
the actual idle installed component with the same reviewed integration inputs:

```sh
python3 MetaxyNativeDriver/tests/test_uninstall.py --output "$RUN/uninstall-controls"
python3 MetaxyNativeDriver/tests/test_uninstall.py \
  --inventory "$VERIFIED_NATIVE_INVENTORY" --inventory-sha256 "$INVENTORY_SHA256" \
  --bundle-tree-sha256 "$INSTALLED_TREE_SHA256" --output "$RUN/uninstall-integration"
```

Both commands write to new directories. The integration test is a dry-run;
the only execute test asserts normal-user refusal before any action. No test
performs a privileged uninstall, forgets a receipt or restarts a service.

Read-only discover/inspect needs no PCM. Only an authorized isolated test bench
may run loopback with both `--require-idle --authorize-synthetic`. It fails closed
on absent exact UID, incomplete visibility, format mismatch or other consumers.
It does not open a physical device or alter defaults. NativeSuite supplies
frame-exact independent reader/HAL mixed writer checks, silence/epoch cycles,
1000 reader reopens and an eight-hour mode. NativeConversion supplies the
AVAudioEngine client conversion matrix. These tools do not by themselves approve
the complete N01–N12 matrix or establish driver CPU attribution. Follow the unchanged
docs/own-driver/06-native-qa.md procedures, retaining separate evidence for every
case. The probe's callback durations measure the probe, not the HAL driver.

```sh
"$RUN/build/NativeSuite" --mode multi --duration 30 --readers 4 --writers 2 \
  --quantum 256 --uid audio.between.virtual-microphone.native.v1 \
  --json "$RUN/native-multi.json" --require-idle --authorize-synthetic
"$RUN/build/NativeSuite" --mode silence-cycle --duration 60 --readers 4 --writers 1 \
  --quantum 256 --uid audio.between.virtual-microphone.native.v1 \
  --json "$RUN/native-silence.json" --require-idle --authorize-synthetic
"$RUN/build/NativeSuite" --mode soak --duration 28800 --readers 4 --writers 1 \
  --quantum 256 --uid audio.between.virtual-microphone.native.v1 \
  --json "$RUN/native-soak.json" --require-idle --authorize-synthetic
"$RUN/build/NativeConversion" --duration 5 \
  --uid audio.between.virtual-microphone.native.v1 \
  --json "$RUN/native-conversion.json" --require-idle --authorize-synthetic
```

Every output JSON must be new. NativeSuite preserves the original quantum and
restores it after stopping all owned clients. It compares every frame, with no
warmup exclusion. Overload notifications and the disabled direction's buffer
shape are observations reported separately. The stream usage flags are set and
verified before and after start; clients never touch their disabled direction.
macOS 26.6.1 was observed to pass nonnull disabled buffers despite the SDK's NULL
description. This is retained in failed diagnostic evidence and does not weaken
the PCM, continuity or stream-usage checks. NativeConversion selects the exact
device explicitly for both engine nodes and rechecks the route after start;
hardware format is taken from inputNode's input scope, because its initial
client scope can retain the previous device's channel layout.

Production signing requires explicit Developer ID Application and Installer
identities. `--profile production` refuses missing identities; notarization and
quarantined clean-Mac/call/rollback acceptance are additional gates. No tool here
publishes, spends money or notarizes automatically.

NativeCrash exercises separate processes with SIGKILL, surviving writers/readers,
late join and idle silence. NativeLatency reports decoded absolute-frame lag and
client callback delivery latency separately; functional PASS does not imply R03
performance PASS. Explicit `--legacy-baseline --uid BlackHole2ch_UID` is available
only for a separately authorized idle comparison; no provider fallback occurs.

Optional NativeMetrics enables metadata collection while idle and exports a CF
plist snapshot. It never stores PCM. 'bten' enables/resets only while stopped;
'btrp' returns a caller-owned property list. Schema 2 brackets the whole functional RT callback, including validation,
clock snapshot, zeroing and epoch checks. Optional metadata publication after the
exit timestamp is excluded; the plist states this boundary explicitly. This does
not alone prove timing including instrumentation or process CPU attribution.
Events identify ReadInput=1/WriteMix=2/GetZeroTimeStamp=3/Begin-End=4, absolute
sample, epoch, frames and mach ticks. Duration histogram bins are 128 mach ticks; maximum is a conservative
power-of-two upper bound. A contested event slot is counted and omitted.

```sh
"$RUN/build/NativeCrash" --uid audio.between.virtual-microphone.native.v1 \
  --json "$RUN/native-crash.json" --require-idle --authorize-synthetic
"$RUN/build/NativeLatency" --uid audio.between.virtual-microphone.native.v1 \
  --duration 20 --quantum 256 --json "$RUN/native-latency.json" \
  --require-idle --authorize-synthetic
"$RUN/build/NativeMetrics" --mode enable --uid audio.between.virtual-microphone.native.v1 \
  --require-idle --authorize-synthetic
# Run the synthetic bench, then export and disable metadata while idle.
"$RUN/build/NativeMetrics" --mode dump --uid audio.between.virtual-microphone.native.v1 \
  --plist "$RUN/native-metrics.plist" --authorize-synthetic
"$RUN/build/NativeMetrics" --mode disable --uid audio.between.virtual-microphone.native.v1 \
  --require-idle --authorize-synthetic
```

Legacy comparison can use `--normalize-legacy-controls` together with
`--legacy-baseline`. This explicitly snapshots the exact BlackHole device's
input/output gain and mute, sets unity gain for the synthetic test, and restores
and verifies the saved values after closing clients, including failure paths.
It never changes default routes. Without unity, PCM tags are scaled by existing
user gain and an exact marker decoder is expected to fail.

`tools/native_bench.py` runs a single steady/soak NativeSuite subprocess against an
explicit installed executable SHA-256 and samples the sum of whole-coreaudiod and exact native helper CPU/RSS every
five seconds. It holds only an idle-sleep assertion for its own child, terminates
owned children on cancellation and retains PROCESS.json, raw samples, client
report and metrics. It never installs or restarts anything. Baseline mode opens
no audio stream. Required `--inventory` points to the built NativeInventory.
Before, every five-second sample, and after collection it checks full device and
process visibility; only the owned bench PID using the exact native UID may be
active. Unknown visibility or another audio client invalidates collection. A
baseline must match the host PID, installed hash and loaded source digest.
Inventory queries add measurement overhead, and activity between samples is not
observable. Whole-host CPU/RSS includes OS work; these numbers are not exclusive
driver attribution. This bench requires exactly one separate `Core Audio Driver (BetweenNative.driver)`
helper and verifies its PID remains unchanged. Both process samples are retained;
unknown hosting or helper replacement invalidates the measurement.
NativeSuite catches SIGINT/SIGTERM to close clients, restore the saved quantum
and report interruption as FAIL. SIGKILL cannot execute restoration.

Each standalone build embeds the SHA-256 of its exact SourceManifest in the HAL
metadata property. NativeMetrics can read this even with tracing disabled. The
bench requires that loaded source digest, the expected installed executable hash
and an unchanged Core Audio host PID, avoiding a test of an older loaded plugin
after a same-version replacement on disk. The source digest is generated before
compilation from all source/provenance/build-tool inputs; it contains no local
paths or credentials. It is distinct from the executable's SHA-256.


## Maintained QA and lifecycle tools

`qa/README.md` describes direct builds of the maintained long-window clients and
explicit final identity binding. `tools/lifecycle/PROTOCOL.md` describes N07
preparation and its separate reviewed handoff. These source trees, including
`qa/coverage-revision-03/TIMING-OWNERSHIP.md`, enter the complete standalone
SourceManifest and standalone source export. Their build/config/results outputs
must stay outside this source tree. No task result directory or derivation patch
stack is an execution dependency.

After the complete source snapshot is frozen and the driver is built/package
verified, build the QA clients in a fresh external directory:

```sh
python3 -B MetaxyNativeDriver/qa/build_qa_clients.py \
  --source-tree "$DRIVER_SOURCE" --output "$RUN/qa-build"
```

Use the resulting SourceManifest, actual image, package and reviewed four-hash
identity with `qa/configure.py` before collection. Source equality and compilation
do not transfer old native PASS evidence to a new source identity.

N05 separates exact plugin-callback rejection from the system client's asynchronous
acknowledgement. Follow `N05-CONTRACT.md` for both `NativePluginABI` and
`NativeFormatRejection`, their build/run commands and the strict merger.
Both tools bind the final image and source hashes. The system client also requires
all three reviewed default UIDs and an explicitly authorized idle stand. A client
`noErr` with unchanged state is recorded as `ACK_NO_CHANGE_OBSERVED`, never as
rejection; conversion acceptance remains a separate native test. Compilation
alone opens no audio.

N07 preparation requires explicit source-tree, source-manifest, build-report,
metadata-tools, execution-policy, fresh build-dir and output arguments. Follow
`tools/lifecycle/PROTOCOL.md`; its same-spawn awake smoke and twenty-cycle
1740-second scheduled-sleep checks remain separate native tests. N07 requires
an explicit reviewed standard-account policy (username/UID/GID/home), with
exact local non-admin checks and separate protected-owner preservation. It
does not create accounts, log in, grant microphone access or infer GUI/TCC
readiness from HOME. The same-spawn awake smoke remains mandatory.

The app installer installs only the verified app and HAL bundle. QA source and
clients are not runtime payload and are not added to those bundles. For a
separate reviewed source distribution, the repository's `scripts/public_source.py`
allowlist includes these complete maintained source trees. Standalone
`tools/rebuild.py` already exports every manifested input and needs no repository
application files. Neither export constitutes publication permission or a release
acceptance claim.
