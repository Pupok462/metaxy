import AppKit
import SwiftUI

// Run only in the dedicated synthetic UI process; no credentials or defaults are used.
@MainActor enum ConnectionHealthUISmoke {
    final class Fixture: ObservableObject {
        @Published var metadata: CredentialLifecycleMetadata?
    }
    struct Content: View {
        @ObservedObject var fixture: Fixture
        var body: some View {
            CredentialLifecycleControls(metadata: $fixture.metadata, fingerprint: "synthetic-fingerprint")
                .padding().frame(width: 550, height: 180)
        }
    }
    static func run() async -> Int32 {
        let fixture = Fixture()
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 550, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // The synthetic panel must stay exported to AX if another app gains
        // focus while the helper starts. NSPanel otherwise hides on deactivate.
        window.hidesOnDeactivate = false
        if let form = ProcessInfo.processInfo.environment["METAXY_CONNECTION_SMOKE_FORM"], ["primary", "saved"].contains(form) {
            let suite = "local.metaxy.ui.fixture." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite); window.close() }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            defaults.set(scratch.appendingPathComponent("processors.json").path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
            let vm = Interpreter(notebookReview: NotebookReview(archive: scratch.appendingPathComponent("archive.json"), sessionRoot: scratch), defaults: defaults)
            vm.key = "synthetic-ui-key"
            let fingerprint = CredentialLifecycleMetadata.fingerprint(key: vm.key, scope: StudioCredential.openAI.rawValue + "/")
            CredentialLifecycleMetadata(fingerprint: fingerprint, expiresAt: Date().addingTimeInterval(-86400), source: .user, checkedAt: Date().addingTimeInterval(-3600)).save(slot: StudioCredential.openAI.rawValue, defaults: defaults)
            window.setContentSize(NSSize(width: 650, height: 680))
            if form == "primary" {
                let page = ModelProviderPage.key(.openAI)
                window.setContentSize(page.size)
                window.contentView = NSHostingView(rootView: ModelProviderPanel(lifecycleDefaults: defaults, vm: vm, page: page, navigate: { _ in }).frame(width: page.size.width, height: page.size.height))
            } else {
                let store = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in }, deleteKey: { _ in })
                var record = ModelConnectionRecord(adapter: .textAPI)
                record.name = "Synthetic connection"; record.endpoint = "http://127.0.0.1:1234/v1"; record.model = "fixture"
                record.lifecycle = CredentialLifecycleMetadata(fingerprint: "fixture", expiresAt: Date().addingTimeInterval(-86400), source: .user, checkedAt: Date().addingTimeInterval(-3600))
                let processing = MeetingProcessingController(configURL: scratch.appendingPathComponent("processors.json"), defaults: defaults, storeKey: { _, _ in }, loadKey: { _ in "" })
                window.contentView = NSHostingView(rootView: ProviderConnectionEditor(record: record, store: store, processing: processing, automaticLocale: "en", done: {}).padding())
            }
            window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(for: .milliseconds(500))
            if let directory = ProcessInfo.processInfo.environment["METAXY_CONNECTION_SMOKE_SNAPSHOT_DIR"] {
                do { try await TranscriptHQTests.screenshot(window, name: "credential-" + form, directory: URL(fileURLWithPath: directory, isDirectory: true)) }
                catch { print("connection form screenshot failed: \(error)"); return 1 }
            }
            if let raw = ProcessInfo.processInfo.environment["METAXY_CONNECTION_SMOKE_HOLD_SECONDS"], let seconds = Double(raw), seconds > 0, seconds <= 120 { try? await Task.sleep(for: .seconds(seconds)) }
            return 0
        }
        window.contentView = NSHostingView(rootView: Content(fixture: fixture))
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        func pause() async { try? await Task.sleep(for: .milliseconds(300)) }
        await pause()
        guard (fixture.metadata?.status() ?? .unknown) == .unknown else { print("expiry UI: initial state is not unknown"); return 1 }
        guard await TranscriptHQTests.pressButton(L10n.text("Указать срок"), in: window) else { print("expiry UI: set AXPress unavailable"); return 1 }
        await pause()
        guard fixture.metadata?.status() == .future, fixture.metadata?.source == .user else { print("expiry UI: set did not produce future user expiry"); return 1 }
        guard await TranscriptHQTests.pressButton(L10n.text("Очистить срок"), in: window) else { print("expiry UI: clear unavailable"); return 1 }
        await pause()
        guard fixture.metadata?.expiresAt == nil, fixture.metadata?.status() == .unknown else { print("expiry UI: clear failed"); return 1 }
        let checked = Date().addingTimeInterval(-3600)
        fixture.metadata = CredentialLifecycleMetadata(fingerprint: "synthetic-fingerprint", expiresAt: Date().addingTimeInterval(86400), source: .user, checkedAt: checked)
        await pause()
        guard fixture.metadata?.status() == .soon, fixture.metadata?.checkedAt == checked else { print("expiry UI: soon or historical check missing"); return 1 }
        fixture.metadata = CredentialLifecycleMetadata(fingerprint: "synthetic-fingerprint", expiresAt: Date().addingTimeInterval(-86400), source: .user, checkedAt: checked)
        await pause()
        guard fixture.metadata?.status() == .expired, fixture.metadata?.checkedAt == checked else { print("expiry UI: expired or historical check missing"); return 1 }
        if let directory = ProcessInfo.processInfo.environment["METAXY_CONNECTION_SMOKE_SNAPSHOT_DIR"] {
            do { try await TranscriptHQTests.screenshot(window, name: "credential-expired", directory: URL(fileURLWithPath: directory, isDirectory: true)) }
            catch { print("expiry UI: screenshot failed: \(error)"); return 1 }
        }
        if let raw = ProcessInfo.processInfo.environment["METAXY_CONNECTION_SMOKE_HOLD_SECONDS"], let seconds = Double(raw), seconds > 0, seconds <= 120 {
            try? await Task.sleep(for: .seconds(seconds))
        }
        print("expiry UI: state and AXPress checks passed; rendered labels require external inspection")
        return 0
    }
}
