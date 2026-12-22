# Development workflow

## One source of truth

The current Git checkout is the source of truth. Swift code belongs in
`VoiceLabSource/Sources`, file processing in `VoiceLabSource/Transcriber` and
shared build/release tools in `scripts`. App bundles and exported source snapshots
are outputs: do not make a second development tree by copying an app's resources
back into source. Work in a focused branch, normally `codex/<change>` for Codex,
and integrate reviewed work into `main`.

Before changing code, inspect `git status`, recent commits and `make status`.
Several sessions may share a checkout: agree file ownership or use separate Git
worktrees. Preserve unrelated edits and keep each task's progress/evidence under
an ignored scratch directory. A dirty checkout is not an instruction to reset it.

## Local research stays local

Keep model trials, exploratory tests, benchmarks, reports, recordings and other
research under `local-research/<topic>/` at the checkout root. This directory is
ignored by Git and excluded from source exports. Existing `.runs/`, `.local-qa/`,
`output/` and `local-archive/` are local working directories too. The same reserved
directory names, plus `research/`, `experiments/` and `local-tests/`, are excluded
even when nested inside an otherwise publishable source tree.

Keep the application's maintained regression tests, fixed synthetic fixtures,
build tools and CI checks in Git. A one-off investigation does not become an
application test merely because it uses Swift or Python. Move a reviewed result
into application source and add a maintained regression test when integrating it.
Do not force-add local research: the publication check rejects tracked files
outside the application allowlist. Ignoring a path does not remove existing Git
history; reviewing and removing any previously tracked material is a separate step.

## Identify the exact build

`version` and `build_number` in `VoiceLabSource/build.sh` are the only version
definitions. Use semantic versioning for releases and a monotonically increasing
integer build number. A newly distributed or installed build with changed inputs
must get a new number; never reuse a number for a different binary. Uninstalled
local test builds may retain their task's number until integration.

```sh
make status
VOICE_LAB_BUILD_APP=/absolute/scratch/Metaxy.app make status
```

This reads the selected app's version and `BuildInputs.sha256`, then compares all
build inputs with the checkout, including added/removed inputs. It does not
launch, install or replace the app. A matching version label alone is not proof
of matching code. `make test` rejects a stale app before running its offline suite.
The build itself rejects inputs changed during compilation; the package tool
requires matching application source before creating release sidecars.

## Make a change and verify it

Use UTF-8, LF and the indentation in `.editorconfig`. Follow nearby code and
avoid reformatting unrelated files. Preserve upstream code and license text.
Keep UI strings in `Localizations.json`; preserve audio identifiers, bundle IDs
and user storage paths when changing names. Add regression tests for changed
behavior and use synthetic data with recorded provenance.

Keep the running app and its sessions intact. Choose a new scratch destination
and use it consistently for build, status and test:

```sh
export VOICE_LAB_BUILD_APP=/absolute/scratch/Metaxy.app
make verify
make build
make status
make test
```

For environments where listening on 127.0.0.1 is prohibited, use
`METAXY_TEST_HTTP=socketpair make test`. This runs the same Python test
cases and HTTP handlers over Unix socket pairs. It does not exercise TCP
connection setup. Keep the regular loopback run in CI and for release testing.

Source builds include the small, pinned Silero VAD model for original-audio
catch-up; see [the audio architecture](original-audio-vad.md). ASR models remain
excluded unless an ASR runtime is explicitly supplied. For the standard app and
driver package with portable Python, use `bash install.sh --prepare-only`;
it keeps the running app intact and downloads no models.
For a custom runtime, follow [setup](getting-started.md#local-transcription) and
test it separately. UI fixtures
run as separate processes. Record graphical UI, live-call, provider and driver
checks separately; offline tests do not establish those results.

## Review and integrate

Use small commits describing the resulting behavior (`feat:`, `fix:`, `docs:`,
`test:` or `chore:`). Inspect explicit staging with `git diff --cached` and
`git diff --cached --check`; never stage an entire working directory blindly.
Keep recordings, transcripts, tokens, runtime/model dependencies and build
outputs outside Git. `make verify` checks the publication boundary, audio hashes,
localization and tool tests. CI repeats source checks, build, tests and local
packaging without installing drivers or publishing releases.

Before integration, review the diff and update `CHANGELOG.md` for user-visible
changes. Before publishing, follow [release verification](release.md), obtain
the owner's confirmation and check the actual remote CI result. Source
publication and a signed/notarized binary release are separate milestones.

## Shared coding-agent instructions

The canonical project instructions are `.agentsmesh/rules/_root.md`, configured
by `agentsmesh.yaml`. Both Claude and Codex use generated adapters. Change the
canonical source, inspect generation targets, back up existing target files,
run `agentsmesh generate --dry-run`, then generate and check drift. Never edit
generated `CLAUDE.md` or `AGENTS.md` directly. Generated adapters, the lock and
`agentsmesh.local.yaml` are local outputs/overrides; only reviewed canonical
instructions belong in the public source snapshot. AgentsMesh is optional for
building Metaxy.
