# Maintained N07 component — explicit standard-account policy

The external policy selects one already provisioned standard account by exact
name, UID, GID and /Users/<name> HOME. There is no default account or fallback.
The root controller checks getpwnam/getpwuid, exact Directory Services fields,
unique UID, non-admin membership and HOME ownership before execution and every
child spawn. The child drops supplementary groups/GID/real and effective UID
and verifies that exact non-root identity before exec. READY and RESULT must
report the selected UID. This does not create an account, authenticate, log in,
change TCC, or prove GUI/microphone access. A same-spawn awake smoke must PASS.

The protected owner's UID501 app/data preservation is a separate external
handoff obligation and is never substituted with the test identity. Existing
owner-only diagnostic results are historical, not dedicated-account acceptance.

Build the driver after integrating these sources and adding their exact provenance
entries. Then invoke prepare_n07_assets.py with explicit absolute source-tree,
SourceManifest, BuildReport, metadata-tools, NEW build/output directories and an
external execution-policy JSON. No generated config, package, binary, manifest,
log or result belongs in the source tree. The policy must contain schemaVersion1,
executionIdentity exactly as checked by the controller, a fresh direct-child
stagingBase under /Library/Application Support/MetaxyNativeQA, and assetRoot equal
to stagingBase/n07-assets. The preparer validates the exact source manifest and
actual driver image, uses the finished driver's architecture/toolchain/SDK/minimum
OS, and writes all build products externally. It never stages or executes root.

Generated REVIEW-REQUIRED-N07.json is a hash-binding template, not an approval.
The parent reviews the build/proof, copies the exact generated assets to the
chosen root-owned non-writable stage without overwriting an existing stage, and
pins the config, assets, review and bootstrap hashes. Results are a NEW direct
child of stagingBase/lifecycle-results. Existing permissions, accounts, sessions,
foreign caffeinate/jobs/wakes and default routes are preserved.

Before execution: all other QA workers must have ended and exported; require
fresh complete whole-HAL strict idle, the approved default UIDs and reviewed
app/foreign/receipt/data preservation. Use the existing split proof: the owner
hashes protected Desktop app bytes before/after, root compares exact kernel
PID/start/UID/path/argv; root does not traverse Desktop to read those bytes.
A changed environment is a refusal, not a new baseline. These handoff proofs
remain external and mandatory; the component coordinator does not invent them.

The runtime command remains:

```
/usr/bin/python3 -B /ABS/STAGING/n07-assets/n07/n07_coordinator.py \
  --config /ABS/STAGING/n07-assets/n07/N07-FrozenInputs.json \
  --out /ABS/STAGING/lifecycle-results/NEW_RUN \
  --execute-sleep --authorize-synthetic \
  --review-evidence /ABS/IMMUTABLE/REVIEWED-N07.json
```

Run only with the reviewed root handoff. The script and its sibling lifecycle_qa
import must both be in the pinned root-owned non-writable asset tree; do not add
unreviewed Python import directories. Do not execute unresolved /ABS placeholders.

A same-spawn selected-account awake smoke must PASS before any sleep. Then there are exactly
10 idle plus10 duplex cycles:9×30s and1×600s for each mode,1740s total scheduled
sleep. Whole-HAL guards, 48k Float32 stereo, source/schema/telemetry identity,
clock/PCM/epoch checks, real full-wake proof and every original scoring predicate
are unchanged. No warmup is discarded; sleep continuity is not claimed.

Cleanup always attempts cancellation/readback of only the exact owned wake, even
when observer stop/evidence work fails. Nonzero cancel may be ALREADY_ABSENT_VERIFIED
only after successful readback proves the event absent. Unknown readback,
forced stop, stop failure or evidence failure latches FAIL. No foreign process,
event, default or power preference is changed. Any failed cycle stops the run.

The20-cycle component does not prove all N07. Lock/unlock, GUI logout/login,
reboot and app route/consent revalidation remain separate actual tests; preserve
user sessions and record true manual/login access needs.
