# Native QA source

These original QA sources collect and evaluate synthetic native audio against an explicit driver identity. They do not install drivers, request administrator privileges, restart Core Audio, create accounts, select defaults, or accept release readiness. Native execution still requires an authorized idle stand; preserve active application sessions. Owner UID501 success is not a claim of a separate test-account session.

Use Python 3.9+ without `-O`. Run scripts with `python3 -B` (not `-I`, because sibling imports are intentional). Apple clang/SDK and arm64 macOS15+ are required for native clients. No third-party Python dependency.

## Build and bind

1. Build the canonical driver and native tools using its existing build.py in a **fresh external output**. Retain SourceManifest.json, tested bundle/package, compiler/SDK identity and native-tools outputs. This QA directory is part of the canonical source manifest after integration; no hidden exclusions. Integration requires a new standalone source identity and corresponding validation, even when runtime driver bytes remain equal.
2. `python3 -B qa/build_qa_clients.py --source-tree DRIVER_SOURCE --output NEW_QA_BUILD` directly compiles the three final original client sources. No derivation patches or audio are executed. BuildReport records source/header/script hashes and exact commands. Generated binaries are not source files. Compiler/SDK/path differences can change binary bytes: do not promise cross-machine binary reproducibility from source equality alone.
3. Prepare a reviewed JSON containing exactly `sourceManifestSha256`, `binarySha256`, `bundleTreeSha256`, `packageSha256`. This is reviewed final identity, not automatically adopted live state.
4. `python3 -B qa/configure.py --source-tree DRIVER_SOURCE --source-manifest SOURCE_MANIFEST --native-bundle INSTALLED_BUNDLE --package PACKAGE --qa-build NEW_QA_BUILD --native-tools NATIVE_TOOLS --reviewed-identity REVIEWED_JSON --output NEW_CONFIG`. All config/results paths must be outside the source tree. This hashes retained inputs only. Collection separately verifies installed bundle/tree and codesign before audio.

Native tools dependency: canonical NativeMetrics, NativeProbe, NativeCrash, NativeConversion; build.py and tools/native_bench.py remain canonical, not duplicated. Final clients include canonical Core.hpp/ProbeSupport.hpp/ProbeHAL.hpp and local ProbeHALQA.hpp/QACoverage.hpp. All referenced tools and QA source bytes enter `qaInputs`.

## Execute only on an authorized stand

Plan: `python3 -B qa/run_acceptance.py --config CONFIG --profile validation`.

Individual collection: add `--execute --authorize-synthetic --output NEW_RESULTS --clean-seconds 30 --wait-limit 600`; `--profile acceptance --only native-soak8h` selects one complete case. Each retry needs a new directory; never stitch partial windows. Evaluate a case with `python3 -B qa/evaluate.py CASE_DIRECTORY`. A collection PASS alone is not acceptance.

Whole bounded serial sequence: `python3 -B qa/run_owned_pipeline.py --config CONFIG --output NEW_OWNED_RESULTS --execute --authorize-synthetic`. It uses the original held-session ownership protocol. Timeout/interruption/child failure stays FAIL; cleanup reports are retained independently. The sequence includes validation, CPU preflight, regression and acceptance; maximum collection wall57600s plus bounded cleanup. No root wrapper/account provisioning is included.

Thresholds and isolation predicates are unchanged from tested collectors. Strict complete HAL/default/UID checks apply; the previously reviewed exact built-in output exception applies only to N09 8h sampling, not prestart/N08. N09 interference is retained and invalidates its CPU comparison. CPU requires an independently matched idle baseline and full duration; validation has no CPU acceptance. Full eight-hour trends require review; APP/call/release gates stay separate. N05 direct unsupported-format rejection and N07 sleep/wake remain separate tools; not claimed covered by this export.

## Offline and later native controls

`python3 -B qa/controls.py --approved-assets HISTORICAL_APPROVED_ASSETS --output NEW_CONTROLS` checks source equality, unchanged functional AST, fail-closed isolation, duration and ownership-result forwarding using mocks only. The approved assets argument is read-only provenance; it is not a default execution path.

`validate_coverage.py --qa-root qa --source-tree DRIVER_SOURCE --output NEW_CONTROLS` includes a C++ synthetic callback compilation and is deferred during performance measurements. `validate_route_guard.py` and `validate_regression_harness.py` accept explicit evidence fixtures; historical fixtures are not copied into source and never count as new native runs. Native QA build and callback-control execution must pass before adopting this candidate.

Build binding: run these tools from the integrated `source-tree/qa` directory. Build records the exact required source/header/script set and SHA256 before and after compilation; any change fails the build report. Configure requires that complete set, both identical snapshots and digest against this selected source tree; empty, partial, foreign-tree and stale reports refuse. This is coherence detection, not a hostile-writer filesystem lock: keep the source snapshot immutable throughout compilation.

The ordinary-user launcher refuses root and result paths inside either source tree. Build/config outputs likewise stay outside sources. Configuration and every collection identity check compare the complete canonical `build.sources()` inventory, including provenance, to the reviewed source manifest; added files or symlinks refuse.

Matched CPU revision: read CPU-PROTOCOL.md. Fresh configure emits the required explicit method; old configs refuse. Run focused pure controls with `python3 -B -m unittest discover -s qa -p "test_matched*.py"`. Runtime comparison requires successful exact guard logs and counter brackets; no numeric readiness is implied by compilation.

## Absolute PCM controls

Read PCM-PROTOCOL.md before changing the long-suite signal or its timing/ownership. The maintained N09 suite carries an injective absolute sequence in Float32 PCM across the accepted eight-hour domain. Earlier affine-signal native results do not establish this revision's stale-audio or performance acceptance. Run its two pure controls without opening audio:

```sh
python3 -B qa/test_prbs_oracle.py --source-tree DRIVER_SOURCE --output NEW_PURE_RESULTS
```

The runner compiles and executes only the original pure tests, binds QA source inputs before/after, and requires a fresh output outside the source tree. Fresh native collection remains mandatory.
