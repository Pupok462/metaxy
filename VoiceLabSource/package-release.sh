#!/bin/zsh
set -euo pipefail
[[ $# -le 1 ]] || { print -u2 "Usage: ./package-release.sh [output.zip]"; exit 2; }
version="$("${0:A:h}/build.sh" --version)"
build_number="$("${0:A:h}/build.sh" --build-number)"
dst="${1:-${0:A:h:h}/dist/Metaxy-${version}-${build_number}.zip}"
dst="${dst:a}"
qa_evidence="${VOICE_LAB_QA_EVIDENCE:-}"
if [[ -n "$qa_evidence" ]]; then qa_evidence="${qa_evidence:a}"; fi
cd "${0:A:h}"
export LC_ALL=C
build_number="$(./build.sh --build-number)"
app="${VOICE_LAB_BUILD_APP:-../Metaxy.app}"
mkdir -p "${dst:h}"
work="$(mktemp -d "${dst:h}/.voicelab-package.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
pkg="$work/Metaxy-Studio"
python3 ../scripts/public_source.py export "$pkg"
ditto "$app" "$pkg/Metaxy.app"
bundle="$pkg/Metaxy.app/Contents"

fail() { print -u2 -- "$*"; exit 1; }
validate_bundle() {
    local target="$1"
    local contents="$target/Contents"
    local manifest="$contents/Resources/BuildInputs.sha256"
    local report="$contents/Resources/SelfTests.txt"
    codesign --verify --strict "$target"
    [[ "$(plutil -extract CFBundleIdentifier raw "$contents/Info.plist")" == local.vladimir.livecalltranslator.studio.next ]] || fail "Not a Metaxy bundle"
    [[ "$(plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")" == "$version" ]] || fail "Version mismatch: rebuild Metaxy $version"
    [[ "$(plutil -extract CFBundleVersion raw "$contents/Info.plist")" == "$build_number" ]] || fail "Build number mismatch: rebuild Metaxy ($build_number)"
    [[ -s "$manifest" && -s "$report" ]] || fail "Missing signed build evidence; rebuild Metaxy"
    local expected_digest="$(shasum -a 256 -- "$manifest" | cut -d ' ' -f 1)"
    local count="$(grep -c '^PASS:' "$report")"
    grep -Fxq -- "Metaxy $version ($build_number)" "$report" || fail "Test report is from another release"
    grep -Fxq -- "BuildInputs.sha256 digest: $expected_digest" "$report" || fail "Test report is from different sources"
    [[ "$count" -gt 0 ]] && grep -Fxq -- "Passed assertions: $count" "$report" || fail "Invalid self-test assertion count"
    if grep -qF 'FAIL:' "$report"; then fail "Signed report contains a failed assertion"; fi
}
validate_bundle "$pkg/Metaxy.app"
# Compare the exact public source against the signed build manifest.
(cd "$pkg/VoiceLabSource" && ./build.sh --manifest) | cmp - "$bundle/Resources/BuildInputs.sha256"
while IFS= read -r resource; do
    cmp "$pkg/VoiceLabSource/$resource" "$bundle/Resources/${resource#Resources/}"
done < <(./build.sh --resources)
cp "$bundle/Resources/BuildInputs.sha256" "$bundle/Resources/SelfTests.txt" "$pkg/VoiceLabSource/"
# Only explicitly selected, synthetic fixture evidence from this exact
# build is eligible. Never scrape old Materials screenshots or real reviews.
if [[ -n "$qa_evidence" ]]; then
    cmp "$qa_evidence/BuildInputs.sha256" "$bundle/Resources/BuildInputs.sha256" || fail "UI fixture evidence belongs to a different build"
    python3 - "$qa_evidence" "$pkg/qa" <<'PY_EVIDENCE'
import json
from pathlib import Path
from shutil import copyfile
import sys

source, destination = map(Path, sys.argv[1:])
report_file = source / 'ui-smoke.json'
report = json.loads(report_file.read_text())
if report.get('status') != 'passed':
    raise SystemExit('UI QA must pass before packaging this evidence')
images = sorted((source / 'snapshots').glob('*.png'))
if len(images) != report.get('snapshots'):
    raise SystemExit('UI QA snapshot count differs from report')
destination.mkdir()
for path in (report_file, source / 'BuildInputs.sha256'):
    if path.is_symlink() or not path.is_file():
        raise SystemExit(f'Invalid fixture evidence: {path.name}')
    copyfile(path, destination / path.name)
if images:
    (destination / 'snapshots').mkdir()
    for path in images:
        if path.is_symlink() or not path.is_file() or path.read_bytes()[:8] != b'\x89PNG\r\n\x1a\n':
            raise SystemExit(f'Invalid fixture image: {path.name}')
        copyfile(path, destination / 'snapshots' / path.name)
    mode = source / 'snapshots' / 'snapshot-mode.txt'
    if mode.is_file() and not mode.is_symlink():
        copyfile(mode, destination / 'snapshots' / mode.name)
PY_EVIDENCE

fi
# Fixed metadata permits identical releases from the same verified bundle.
python3 - "$pkg" "$work/release.zip" <<'PY_ZIP'
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
import sys

root, output = map(Path, sys.argv[1:])
with ZipFile(output, "w") as archive:
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        name = path.relative_to(root.parent).as_posix()
        info = ZipInfo(name, (1980, 1, 1, 0, 0, 0))
        info.create_system = 3
        info.external_attr = (0o100755 if path.stat().st_mode & 0o111 else 0o100644) << 16
        archive.writestr(info, path.read_bytes(), compress_type=ZIP_DEFLATED, compresslevel=6)
PY_ZIP
mkdir "$work/check"
ditto -x -k "$work/release.zip" "$work/check"
extracted="$work/check/Metaxy-Studio"
extracted_bundle="$extracted/Metaxy.app/Contents"
validate_bundle "$extracted/Metaxy.app"
cmp "$bundle/MacOS/LiveCallTranslator" "$extracted_bundle/MacOS/LiveCallTranslator"
(cd "$extracted/VoiceLabSource" && ./build.sh --manifest) | cmp - "$extracted_bundle/Resources/BuildInputs.sha256"
cmp "$extracted/VoiceLabSource/BuildInputs.sha256" "$extracted_bundle/Resources/BuildInputs.sha256"
cmp "$extracted/VoiceLabSource/SelfTests.txt" "$extracted_bundle/Resources/SelfTests.txt"
show_release_test_failure() {
    print -u2 -- 'Extracted release self-test failed. Standard error:'
    cat "$work/release-tests.stderr.txt" >&2
    grep -nF 'FAIL:' "$work/release-tests.txt" >&2 || true
    print -u2 -- 'Last 40 lines of standard output:'
    tail -40 "$work/release-tests.txt" >&2
}
"$extracted_bundle/MacOS/LiveCallTranslator" --self-test > "$work/release-tests.txt" 2> "$work/release-tests.stderr.txt" || {
    show_release_test_failure
    exit 1
}
if grep -qF 'FAIL:' "$work/release-tests.txt" "$work/release-tests.stderr.txt"; then
    show_release_test_failure
    exit 1
fi
[[ "$(grep -c '^PASS:' "$work/release-tests.txt")" == "$(grep -c '^PASS:' "$extracted_bundle/Resources/SelfTests.txt")" ]] || fail "Extracted release test count differs from its signed report"
mv -f "$work/release.zip" "$dst"
print -r -- "$dst"
