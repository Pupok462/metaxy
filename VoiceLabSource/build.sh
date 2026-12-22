#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
export LC_ALL=C
version=0.15.2
build_number=147
resources=(Resources/drop-on.wav Resources/drop-off.wav Resources/Monologue-ru.pcm Resources/Metaxy.icns Resources/Metaxy-Black.icns Resources/Orbit.svg Resources/Orbit-Blue.svg Resources/SwitchSmoke.wav Resources/ProviderSmoke-ru.pcm Resources/ProviderSmoke-en.pcm Resources/Localizations.json Resources/TestAudioProvenance.json Resources/SileroVAD.json Resources/SileroVAD-LICENSE.txt)
localized_resources=(Resources/*.lproj/InfoPlist.strings)
transcriber=(Transcriber/*.py)
# Keep ignored local credentials and experimental processors out of the signed app.
for processor in clean learning reconcile review; do
  transcriber+=("Transcriber/processors/$processor/processor.json" "Transcriber/processors/$processor/$processor-v1.txt")
done
inputs=(Resources/SileroVAD.mlmodel build.sh package-release.sh prepare-ui-qa.sh ../LICENSE ../THIRD_PARTY_NOTICES.md ../scripts/prepare_transcriber_runtime.py ../scripts/assemble_runtime.py ../scripts/runtime_validation.py ../scripts/runtime-lock.json Tools/generate-orbit-icon.sh Tools/GenerateOrbitIcon.swift Sources/*.swift "${resources[@]}" "${localized_resources[@]}" "${transcriber[@]}")
case "${1:-}" in
  --version) print -r -- "$version"; exit 0 ;;
  --build-number) print -r -- "$build_number"; exit 0 ;;
  --resources) printf '%s\n' "${resources[@]}" "${localized_resources[@]}"; exit 0 ;;
  --manifest) shasum -a 256 -- "${inputs[@]}"; exit 0 ;;
  "") ;;
  *) print -u2 "Usage: ./build.sh [--version | --build-number | --resources | --manifest]"; exit 2 ;;
esac

dest="${VOICE_LAB_BUILD_APP:-../Metaxy.app}"
dest="${dest:a}"
[[ "${dest:e}" == app && ! -L "$dest" ]] || { print -u2 "Expected a non-symlink .app destination"; exit 1; }
mkdir -p "${dest:h}"
work="$(mktemp -d "${dest:h}/.voicelab-build.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
APP="$work/Metaxy.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
manifest="$APP/Contents/Resources/BuildInputs.sha256"
shasum -a 256 -- "${inputs[@]}" > "$manifest"
module_cache="${VOICE_LAB_MODULE_CACHE:-$work/module-cache}"
mkdir -p "$module_cache"
swiftc -swift-version 5 -O -j "${VOICE_LAB_BUILD_JOBS:-2}" -module-cache-path "$module_cache" -target arm64-apple-macosx15.0 \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/LiveCallTranslator"
# Exercise the same compact executable that will be signed and distributed.
strip -x "$APP/Contents/MacOS/LiveCallTranslator"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>LiveCallTranslator</string>
<key>CFBundleIdentifier</key><string>local.vladimir.livecalltranslator.studio.next</string>
<key>CFBundleName</key><string>Metaxy</string>
<key>CFBundleDisplayName</key><string>Metaxy</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleLocalizations</key><array><string>ru</string><string>en</string><string>es</string><string>fr</string><string>de</string><string>pt</string><string>it</string><string>zh-Hans</string><string>ja</string><string>ko</string></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Metaxy.icns</string>
<key>CFBundleShortVersionString</key><string>${version}</string>
<key>CFBundleVersion</key><string>${build_number}</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSMicrophoneUsageDescription</key><string>Переводить твою речь для собеседника при включении двустороннего режима.</string>
<key>NSAudioCaptureUsageDescription</key><string>Переводить звук выбранного приложения в наушники или динамики.</string>
<key>NSScreenCaptureUsageDescription</key><string>Захватывать звук выбранного приложения для синхронного перевода.</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
xcrun coremlcompiler compile Resources/SileroVAD.mlmodel "$APP/Contents/Resources"
cp -- "${resources[@]}" "$APP/Contents/Resources/"
cp -- ../LICENSE ../THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
for source in "${localized_resources[@]}"; do
  mkdir -p "$APP/Contents/Resources/${source:h:t}"
  cp -- "$source" "$APP/Contents/Resources/${source:h:t}/"
done
for source in "${transcriber[@]}"; do
  mkdir -p "$APP/Contents/Resources/${source:h}"
  cp -- "$source" "$APP/Contents/Resources/$source"
done
python3 ../scripts/prepare_transcriber_runtime.py "$APP/Contents/Resources/TranscriberRuntime"
python3 - "$APP" <<'PY_MINIMUM_OS'
import json
from pathlib import Path
import plistlib
import sys
app = Path(sys.argv[1])
runtime = json.loads((app / 'Contents/Resources/TranscriberRuntime/runtime.json').read_text())
if 'minimum_macos' in runtime:
    path = app / 'Contents/Info.plist'
    metadata = plistlib.loads(path.read_bytes())
    metadata['LSMinimumSystemVersion'] = runtime['minimum_macos']
    path.write_bytes(plistlib.dumps(metadata))
PY_MINIMUM_OS
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
show_test_failure() {
    print -u2 -- 'Self-test failed. Standard error:'
    cat "$work/tests.stderr.txt" >&2
    grep -nF 'FAIL:' "$work/tests.txt" >&2 || true
    print -u2 -- 'Last 40 lines of standard output:'
    tail -40 "$work/tests.txt" >&2
}
"$APP/Contents/MacOS/LiveCallTranslator" --self-test > "$work/tests.txt" 2> "$work/tests.stderr.txt" || {
    show_test_failure
    exit 1
}
if grep -qF 'FAIL:' "$work/tests.txt" "$work/tests.stderr.txt"; then
    show_test_failure
    exit 1
fi
test_count="$(grep -c '^PASS:' "$work/tests.txt")"
[[ "$test_count" -gt 0 ]] || { print -u2 "Self-test reported no passed assertions"; exit 1; }

# Keep the validation evidence alongside its immutable build inputs.  The
# second signature seals the evidence in the bundle distributed to users.
{
    print -r -- "Metaxy $version ($build_number)"
    print -r -- "BuildInputs.sha256 digest: $(shasum -a 256 -- "$manifest" | cut -d ' ' -f 1)"
    print -r -- "Passed assertions: $test_count"
    print
    cat "$work/tests.txt"
    if [[ -s "$work/tests.stderr.txt" ]]; then
        print
        print -r -- 'Standard error:'
        cat "$work/tests.stderr.txt"
    fi
} > "$APP/Contents/Resources/SelfTests.txt"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
./build.sh --manifest | cmp -s - "$manifest" || { print -u2 "Inputs changed during build; rerun to publish"; exit 1; }

# Darwin exchanges both directory entries atomically on the same volume.
# The process using the previous executable can finish its current call.
python3 - "$APP" "$dest" <<'PY_SWAP'
import ctypes
import os
from pathlib import Path
import plistlib
import sys

candidate, destination = map(Path, sys.argv[1:])
if os.path.lexists(destination):
    metadata = destination / "Contents" / "Info.plist"
    if destination.is_symlink() or plistlib.loads(metadata.read_bytes()).get("CFBundleIdentifier") != "local.vladimir.livecalltranslator.studio.next":
        raise SystemExit(f"Destination does not contain Metaxy: {destination}")
    libc = ctypes.CDLL(None, use_errno=True)
    exchange = libc.renamex_np
    exchange.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    exchange.restype = ctypes.c_int
    if exchange(os.fsencode(candidate), os.fsencode(destination), 0x00000002) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))
else:
    candidate.rename(destination)
PY_SWAP

# Do not overwrite the main source tree's report when building a separate
# test/rehearsal bundle. The signed report always travels with that bundle.
default_dest="${PWD:h}/Metaxy.app"
if [[ "$dest" == "$default_dest" ]]; then
    cp "$dest/Contents/Resources/SelfTests.txt" "$work/published-tests.txt"
    cp "$dest/Contents/Resources/BuildInputs.sha256" "$work/published-manifest.sha256"
    mv -f -- "$work/published-tests.txt" SelfTests.txt
    mv -f -- "$work/published-manifest.sha256" BuildInputs.sha256
fi
print -r -- "Metaxy $version ($build_number) ready: $dest"
print -r -- "Passed $test_count self-tests"
