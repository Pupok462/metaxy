#!/bin/zsh
# Launch the printed fixture app in the active desktop session. It writes the
# UI smoke report and snapshots in Results beside its disposable bundle.
set -euo pipefail
loopback=false
if [[ "${1:-}" == --loopback ]]; then
    loopback=true
    shift
fi
[[ $# -le 1 ]] || { print -u2 "Usage: ./prepare-ui-qa.sh [--loopback] [Metaxy.app]"; exit 2; }
source_app="${1:-${0:A:h:h}/Metaxy.app}"
source_app="${source_app:a}"
[[ -d "$source_app" && -f "$source_app/Contents/Resources/BuildInputs.sha256" ]] || {
    print -u2 'Expected a built Metaxy.app'; exit 2
}
codesign --verify --strict "$source_app"
destination=$(mktemp -d "${TMPDIR:-/tmp}/voicelab-gui-qa.XXXXXXXX")
fixture="$destination/Metaxy-UI-QA.app"
candidate="$destination/Metaxy.app"
ditto -- "$source_app" "$candidate"
codesign --verify --strict "$candidate"
mkdir -p "$fixture/Contents/MacOS"
cat > "$destination/Launcher.swift" <<'SWIFT'
import AppKit
import Foundation

// Launch a new instance of the unchanged candidate so it retains the audio
// authorization and identity of the release. Its CLI enters only the QA path.
let root = Bundle.main.bundleURL.deletingLastPathComponent()
let product = root.appendingPathComponent("Metaxy.app", isDirectory: true)
let results = root.appendingPathComponent("Results", isDirectory: true)
guard Bundle(url: product)?.bundleIdentifier == "local.vladimir.livecalltranslator.studio.next" else { exit(2) }
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let options = NSWorkspace.OpenConfiguration()
options.activates = false
options.createsNewApplicationInstance = true
let loopback = Bundle.main.object(forInfoDictionaryKey: "VoiceLabQALoopback") as? Bool == true
options.arguments = [loopback ? "--ui-smoke-loopback" : "--ui-smoke", results.path]
NSWorkspace.shared.openApplication(at: product, configuration: options) { _, error in
    if let error {
        try? error.localizedDescription.write(to: root.appendingPathComponent("launch-error.txt"), atomically: true, encoding: .utf8)
    }
    DispatchQueue.main.async { exit(error == nil ? 0 : 1) }
}
app.run()
SWIFT
cat > "$fixture/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Metaxy-UI-QA</string>
<key>CFBundleIdentifier</key><string>local.voicelab.qa.launcher.$(uuidgen)</string>
<key>CFBundleName</key><string>Metaxy UI QA</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>VoiceLabQALoopback</key><$loopback/>
</dict></plist>
PLIST
swiftc -module-cache-path "$destination/cache" "$destination/Launcher.swift" -o "$fixture/Contents/MacOS/Metaxy-UI-QA"
codesign --force --sign - "$fixture"
codesign --verify --strict "$fixture"
print -r -- "$fixture"
