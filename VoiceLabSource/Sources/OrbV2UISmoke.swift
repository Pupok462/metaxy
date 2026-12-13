import AppKit
import CoreAudio
import ApplicationServices
import SwiftUI
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// Synthetic state in the production remote and PassivePanel. Captures are
/// WindowServer screenshots of this process's visible window, never view exports.
@MainActor enum OrbV2UISmoke {
    private struct Shot: Encodable {
        let name: String
        let windowNumber: Int
        let windowFrame: [Double]
        let attentionFrame: [Double]?
        let accessibility: [String]
        let hitZones: Int
        let settingsFrame: [Double]?
        let submenuFrame: [Double]?
        let screenFrame: [Double]
        let stickyAttached: Bool
    }
    private struct Report: Encodable {
        var status = "running"
        let mode = "synthetic production NSPanel; WindowServer window screenshot; no audio or network"
        let pid = getpid()
        var checks: [String] = []
        var shots: [Shot] = []
        var error: String?
    }
    private struct AXRow: Codable, Sendable {
        let role: String
        let identifier: String
        let label: String
        let value: String
        let enabled: Bool
        let frame: [Double]?
        var description: String { [role, label, value].joined(separator: " | ") }
    }
    private struct AXSnapshot: Codable, Sendable {
        let trusted: Bool
        let rows: [AXRow]
        let pressStatus: Int32?
    }
    private struct Scenario {
        let name: String
        let input: ActivityState.Input
        var captions = false
        var menu = false
        var level = 0.75
        var held = false
    }
    private static let scenarios: [Scenario] = [
        .init(name: "idle", input: .init()),
        .init(name: "connected-idle", input: .init(active: true)),
        .init(name: "own-voice-silent", input: .init(active: true, ownVoiceOn: true), level: 0),
        .init(name: "own-voice-paused", input: .init(active: true, paused: true, ownVoiceOn: true), level: 0),
        .init(name: "own-voice", input: .init(active: true, speaking: true, ownVoiceOn: true)),
        .init(name: "held", input: .init(active: true, speaking: true, ownVoiceOn: true), held: true),
        .init(name: "peer-voice", input: .init(active: true, peerVoiceOn: true)),
        .init(name: "speaking-low", input: .init(active: true, speaking: true), level: 0.15),
        .init(name: "speaking", input: .init(active: true, speaking: true)),
        .init(name: "interrupt", input: .init(active: true, speaking: true, interrupting: true, ownVoiceOn: true)),
        .init(name: "features", input: .init(active: true, captionsOn: true, peerVoiceOn: true, ownVoiceOn: true, recording: true)),
        .init(name: "captions", input: .init(active: true, captionsOn: true), captions: true),
        .init(name: "warning", input: .init(active: true, ownVoiceOn: true, monitorUnavailable: true)),
        .init(name: "error", input: .init(active: true, captionsOn: true, incomingFailure: "Перевод не доходит. Проверь подключение.")),
        .init(name: "warning-menu", input: .init(active: true, ownVoiceOn: true, monitorUnavailable: true), menu: true),
        .init(name: "error-menu", input: .init(active: true, captionsOn: true, incomingFailure: "Перевод не доходит. Проверь подключение."), menu: true),
        .init(name: "resolved", input: .init(active: true, captionsOn: true, peerVoiceOn: true))
    ]

    static func run(directory: URL, hudIntegration: Bool = false, wheelIntegration: Bool = false, settingsIntegration: Bool = false, voiceIntegration: Bool = false, hoverIntegration: Bool = false) async -> Int32 {
        var report = Report()
        func writeReport() throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("orb-smoke.json"), options: .atomic)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeReport()
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            if let manifest = Bundle.main.url(forResource: "BuildInputs", withExtension: "sha256") {
                try Data(contentsOf: manifest).write(to: directory.appendingPathComponent("BuildInputs.sha256"))
            }
            let suite = "local.voicelab.orb-qa." + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: suite) else { throw CallError("Не удалось создать тестовые настройки.") }
            defer { defaults.removePersistentDomain(forName: suite) }
            let reviewURL = directory.appendingPathComponent("synthetic-review.json")
            let exactReviewID = UUID()
            if wheelIntegration || settingsIntegration {
                let entries = [NotebookReview.Entry(id: UUID(), date: Date(), result: "SYNTHETIC NEWER REPORT"),
                    NotebookReview.Entry(id: exactReviewID, date: Date(timeIntervalSinceNow: -60), result: "W6 SYNTHETIC EXACT REVIEW")]
                try JSONEncoder().encode(entries).write(to: reviewURL)
            }
            let review = NotebookReview(archive: reviewURL)
            defaults.set(directory.appendingPathComponent("processors.json").path, forKey: "VOICE_LAB_PROCESSOR_CONFIG")
            let localVoiceMeter = FakeLocalVoiceMeter()
            let vm = Interpreter(notebookReview: review, defaults: defaults,
                                 voiceMeter: voiceIntegration ? localVoiceMeter : nil)
            // Keep every fixture offline; individual scenarios inject their
            // own fake provider after checking the unavailable state.
            vm.dictationProviderFactory = { nil }
            vm.devices = [Device(id: 42, uid: "synthetic-monitor", name: "Наушники", input: 0, output: 2, transport: 0)]
            vm.speakerUID = "synthetic-monitor"
            let navigation = StudioInterfaceState()
            let hud = SystemHUD()
            if hudIntegration { vm.active = true } // Synthetic active flag only; never starts a session.
            let hudBridge = hudIntegration ? SystemHUDSessionBridge(vm: vm, hud: hud) : nil
            defer { hud.close() }
            let surface = OrbSurface(defaults: defaults)
            let state = OrbSmokeState()
            let shortcuts = ShortcutConfiguration(defaults: defaults)
            let pages = PreferencesNavigation()
            hud.onFixAttention = { attention in
                AttachedSettings.openProblem(attention, navigation: navigation, pages: pages, surface: surface)
            }
            func openSettings(_ section: StudioSection, reviewID: UUID? = nil) {
                AttachedSettings.open(section, reviewID: reviewID, navigation: navigation, pages: pages, surface: surface)
            }
            let pagesObserver = pages.$page.removeDuplicates().sink { page in
                surface.deviceRoute = nil
                if page != .models && page != .speechModel { surface.modelSubmenu = nil }
                surface.prepareSettingsPage(page)
            }
            defer { pagesObserver.cancel(); if wheelIntegration { SystemHUD.shared.close() } }
            let root = OrbSmokeRoot(vm: vm, navigation: navigation, surface: surface, shortcuts: shortcuts, pages: pages, state: state,
                settings: { openSettings($0) })
            let panel = PassivePanel(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "Metaxy V2 orb — synthetic QA"
            panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
            panel.hidesOnDeactivate = false; panel.level = .floating; panel.hasShadow = false
            let host = NSHostingView(rootView: root); panel.contentView = host
            surface.panelHintMotion.attach(to: host)
            defer { surface.panelHintMotion.finish() }
            defer { panel.orderOut(nil); panel.close() }
            let bounds = screen.visibleFrame
            let positions: [(String, CGPoint, OrbEdge?)] = [
                ("free", CGPoint(x: bounds.midX, y: bounds.midY), nil),
                ("left", CGPoint(x: bounds.minX, y: bounds.midY), .left),
                ("right", CGPoint(x: bounds.maxX, y: bounds.midY), .right),
                ("corner", CGPoint(x: bounds.maxX, y: bounds.maxY), .right)
            ]
            func arrange(_ center: CGPoint) -> ActivityOrbGeometry.Layout {
                surface.extendsRight = center.x < bounds.midX; surface.extendsUp = center.y < bounds.midY
                let placement = surface.arrange(at: center, in: bounds)
                let visual = ActivityOrbVisual(state: state.activity, level: state.level, reduced: state.reduced,
                                               contrast: state.contrast, time: state.time, held: state.held, dictating: vm.dictation.state.isActive)
                let ornaments = ActivityOrbGeometry.layout(hub: placement.visibleHub(radial: surface.wheelOpen),
                    radius: surface.wheelOpen ? placement.radius : StickyOrbGeometry.orbRadius,
                    screen: bounds, visual: visual, menu: navigation.activityRepairTarget != nil,
                    avoiding: surface.captions && !placement.captionDock.isNull ? [placement.captionDock] : [])
                var frame = placement.bounds.union(ornaments.envelope)
                if surface.captions { frame = frame.union(placement.captionDock) }
                if let hint = surface.attachedHint(in: placement) {
                    surface.panelHintMotion.configure(source: hint.attachment.parent, target: hint.attachment.child,
                        content: hint.attachment.child, sourceRadius: hint.attachment.parentRadius)
                    frame = frame.union(hint.attachment.bounds)
                } else if surface.panelHintMotion.visible {
                    surface.panelHintMotion.setVisible(false)
                }
                if let pose = surface.edgePose, !surface.wheelOpen {
                    frame = frame.union(CGRect(x: pose.side == .left ? bounds.minX : bounds.maxX-76,
                        y: placement.hub.y-66, width: 76, height: 132))
                }
                frame = frame.insetBy(dx: -6, dy: -6).intersection(bounds).integral
                surface.placement = placement; surface.panelFrame = frame
                panel.setFrame(frame, display: true)
                host.frame = CGRect(origin: .zero, size: frame.size)
                panel.orderFrontRegardless()
                return ornaments
            }
            func settle() async {
                try? await Task.sleep(for: .milliseconds(350))
                host.layoutSubtreeIfNeeded(); panel.displayIfNeeded()
            }
            func capture(_ name: String, _ ornaments: ActivityOrbGeometry.Layout, window: NSWindow? = nil) async throws {
                let panel = window ?? panel
                guard panel.isVisible, panel.windowNumber > 0 else { throw CallError("Тестовое окно не показано.") }
                let file = directory.appendingPathComponent(name + ".png")
                let process = Process(); let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-o", "-l", String(panel.windowNumber), file.path]
                process.standardOutput = pipe; process.standardError = pipe
                try process.run(); process.waitUntilExit()
                guard process.terminationStatus == 0, let image = NSImage(contentsOf: file), image.size.width > 20 else {
                    let detail = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    throw CallError("WindowServer capture unavailable: " + detail)
                }
                let ax = try await accessibilitySnapshot()
                guard ax.trusted else { throw CallError("Системный AX API недоступен тестовому процессу.") }
                report.shots.append(Shot(name: name, windowNumber: panel.windowNumber, windowFrame: rect(panel.frame),
                    attentionFrame: ornaments.attention.isNull ? nil : rect(ornaments.attention),
                    accessibility: ax.rows.map(\.description), hitZones: state.hitZones.count,
                    settingsFrame: surface.drawer == .settings ? surface.placement.map { rect($0.capsule) } : nil,
                    submenuFrame: surface.placement.flatMap { $0.captionSources.isNull ? nil : rect($0.captionSources) },
                    screenFrame: rect(bounds), stickyAttached: surface.placement?.stickyAuxiliary == true))
            }
            if hoverIntegration {
                surface.expanded = true
                state.level = 0
                let ornaments = arrange(positions[0].1); await settle()
                let ring = surface.placement!.ringFrame
                let hitZones = state.hitZones
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else {
                    throw CallError("Hover fixture window missing")
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = Int(panel.frame.width * CGFloat(filter.pointPixelScale))
                config.height = Int(panel.frame.height * CGFloat(filter.pointPixelScale))
                config.ignoreShadowsSingleWindow = true; config.showsCursor = false; config.shouldBeOpaque = false
                func snapshot() async throws -> CGImage {
                    try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                }
                func stationary(_ label: String) async throws {
                    await settle()
                    var pixels = Set<Data>()
                    for _ in 0..<4 {
                        let image = try await snapshot()
                        if let data = image.dataProvider?.data { pixels.insert(data as Data) }
                        try? await Task.sleep(for: .milliseconds(170))
                    }
                    guard pixels.count == 1 else { throw CallError("Hover did not settle: " + label) }
                    report.checks.append("stationary: " + label)
                }
                try await stationary("no pointer")
                for control in RadialMenuLayout.controls {
                    surface.hovered = control
                    surface.trackPointer(inMenu: true, sector: control, now: ProcessInfo.processInfo.systemUptime)
                    var images: [CGImage] = [], times: [Double] = []
                    var early = Set<Data>(), late = Set<Data>()
                    let began = Date()
                    while Date().timeIntervalSince(began) < 4.2 {
                        let image = try await snapshot()
                        let elapsed = Date().timeIntervalSince(began)
                        images.append(image); times.append(elapsed)
                        if let pixels = image.dataProvider?.data {
                            if elapsed > 0.3 && elapsed < 1.9 { early.insert(pixels as Data) }
                            if elapsed > 2.4 { late.insert(pixels as Data) }
                        }
                        try? await Task.sleep(for: .milliseconds(65))
                    }
                    guard early.count >= 3, late.count >= 3 else {
                        throw CallError("Hover must keep looping: \(control.rawValue), frames \(early.count)/\(late.count)")
                    }
                    let file = directory.appendingPathComponent("hover-" + control.rawValue + ".gif")
                    guard let gif = CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, images.count, nil) else {
                        throw CallError("Cannot create hover animation")
                    }
                    CGImageDestinationSetProperties(gif, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
                    for index in images.indices {
                        let delay = index + 1 < times.count ? times[index + 1] - times[index] : 0.1
                        CGImageDestinationAddImage(gif, images[index], [kCGImagePropertyGIFDictionary:
                            [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
                    }
                    guard CGImageDestinationFinalize(gif), surface.placement!.ringFrame == ring, state.hitZones == hitZones else {
                        throw CallError("Hover changed wheel geometry or capture failed: " + control.rawValue)
                    }
                    report.checks.append("looping \(control.rawValue): \(images.count) real-window frames; early/late distinct \(early.count)/\(late.count); fixed ring and input")
                    surface.hovered = nil
                    surface.trackPointer(inMenu: false, sector: nil, now: ProcessInfo.processInfo.systemUptime)
                    try await stationary("pointer left " + control.rawValue)
                    state.reduced = true; surface.hovered = control
                    surface.trackPointer(inMenu: true, sector: control, now: ProcessInfo.processInfo.systemUptime)
                    try await stationary("Reduce Motion " + control.rawValue)
                    surface.hovered = nil; state.reduced = false
                    surface.trackPointer(inMenu: false, sector: nil, now: ProcessInfo.processInfo.systemUptime)
                }
                try await capture("hover-rest", ornaments)
                report.status = "passed"; try writeReport(); return 0
            }
            if voiceIntegration {
                // Sample the real composited NSPanel while SwiftUI interpolates.
                // This captures only our synthetic window, never the desktop.
                for (position, center, edge) in positions.prefix(3) {
                    surface.edgePose = edge.map { OrbEdgePose(side: $0) }
                    surface.expanded = false; surface.captions = false
                    state.activity = ActivityState(.init(active: true))
                    vm.outStats.inputLevel = 0; vm.inStats.inputLevel = 1
                    let ornaments = arrange(center); await settle()
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                    guard let window = content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else {
                        throw CallError("Synthetic voice window missing from WindowServer")
                    }
                    let filter = SCContentFilter(desktopIndependentWindow: window)
                    let config = SCStreamConfiguration()
                    config.width = Int(panel.frame.width * CGFloat(filter.pointPixelScale))
                    config.height = Int(panel.frame.height * CGFloat(filter.pointPixelScale))
                    config.ignoreShadowsSingleWindow = true; config.showsCursor = false
                    config.shouldBeOpaque = false
                    let framesURL = directory.appendingPathComponent(position + "-frames")
                    try FileManager.default.createDirectory(at: framesURL, withIntermediateDirectories: true)
                    let steps: [(start: Double, enabled: Bool, level: Double)] = [
                        (0, false, 0), (0.7, true, 0), (1.6, true, 0.06), (2.4, true, 0.9),
                        (3.2, true, 0.12), (3.9, true, 0.7), (4.6, true, 0), (5.6, false, 0)
                    ]
                    var images: [CGImage] = [], times: [Double] = [], phase = -1
                    var transitionPixels = Set<Data>()
                    let began = Date()
                    while Date().timeIntervalSince(began) < 6.4 {
                        let elapsed = Date().timeIntervalSince(began)
                        let index = steps.lastIndex(where: { $0.start <= elapsed })!
                        if index != phase {
                            phase = index
                            let step = steps[index]
                            state.activity = ActivityState(.init(active: true, speaking: step.level > 0, ownVoiceOn: step.enabled))
                            vm.outStats.inputLevel = step.level
                        }
                        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                        let sampled = Date().timeIntervalSince(began)
                        images.append(image); times.append(sampled)
                        let file = framesURL.appendingPathComponent(String(format: "%04d.png", images.count - 1))
                        guard let png = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                            throw CallError("Cannot create voice frame")
                        }
                        CGImageDestinationAddImage(png, image, nil)
                        guard CGImageDestinationFinalize(png) else { throw CallError("Cannot save voice frame") }
                        // Include both held endpoints as well as interpolation.
                        // WindowServer screenshots arrive at about 9 fps here.
                        if elapsed >= 2.25, sampled < 2.9, let pixels = image.dataProvider?.data {
                            transitionPixels.insert(pixels as Data)
                        }
                        try? await Task.sleep(for: .milliseconds(35))
                    }
                    try JSONEncoder().encode(times).write(to: directory.appendingPathComponent(position + "-frame-times.json"))
                    guard transitionPixels.count >= 3 else { throw CallError("Voice contours did not interpolate in the real window: " + position) }
                    let gifURL = directory.appendingPathComponent(position + "-voice.gif")
                    guard let gif = CGImageDestinationCreateWithURL(gifURL as CFURL, UTType.gif.identifier as CFString, images.count, nil) else {
                        throw CallError("Cannot create voice animation")
                    }
                    CGImageDestinationSetProperties(gif, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
                    for index in images.indices {
                        let delay = index + 1 < times.count ? times[index + 1] - times[index] : 0.08
                        CGImageDestinationAddImage(gif, images[index], [kCGImagePropertyGIFDictionary:
                            [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
                    }
                    guard CGImageDestinationFinalize(gif) else { throw CallError("Cannot save voice animation") }
                    report.checks.append(position + ": \(images.count) real-window animation frames, \(transitionPixels.count) distinct frames across one held speech transition")
                    for (name, input, level, reduce) in [
                        ("off", ActivityState.Input(active: true), 0.0, false),
                        ("silent", .init(active: true, ownVoiceOn: true), 0.0, false),
                        ("low", .init(active: true, speaking: true, ownVoiceOn: true), 0.06, false),
                        ("high", .init(active: true, speaking: true, ownVoiceOn: true), 0.9, false),
                        ("peer-only", .init(active: true, speaking: true, peerVoiceOn: true, ownVoiceOn: true), 0.0, false),
                        ("paused", .init(active: true, paused: true, ownVoiceOn: true), 0.9, false),
                        ("failed", .init(active: true, ownVoiceOn: true, outgoingFailure: "synthetic"), 0.9, false),
                        ("reduced", .init(active: true, speaking: true, ownVoiceOn: true), 0.9, true)
                    ] {
                        state.activity = ActivityState(input); state.reduced = reduce; vm.outStats.inputLevel = level
                        await settle()
                        try await capture(position + "-voice-" + name, ornaments)
                    }
                    state.reduced = false
                    try writeReport()
                }
                // Drive the real bind -> Interpreter -> local meter -> production orb path.
                // Empty credentials and failed cloud state stay unchanged throughout.
                surface.edgePose = nil; state.reduced = false
                state.activity = ActivityState(.init(active: true, ownVoiceOn: true, outgoingFailure: "quota_exceeded"))
                let mic = Device(id: 31, uid: "synthetic-local-mic", name: "Local mic", input: 1, output: 0, transport: 0)
                vm.devices.append(mic); vm.micUID = mic.uid
                vm.active = true; vm.duplex = true; vm.outgoingMode = .translation; vm.outPhase = .failed
                vm.key = ""; vm.elevenKey = ""; vm.textKey = ""
                vm.outStats.inputLevel = 1; vm.inStats.inputLevel = 1
                _ = vm.beginCallTranslationPress(keyboard: true)
                defer { _ = vm.endCallTranslationPress(completed: false, keyboard: true) }
                guard localVoiceMeter.starts == [mic], vm.orbMicrophoneFeedback else { throw CallError("Failed-cloud bind did not start local feedback") }
                let ornaments = arrange(positions[0].1); await settle()
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else {
                    throw CallError("Local voice window missing")
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = Int(panel.frame.width * CGFloat(filter.pointPixelScale))
                config.height = Int(panel.frame.height * CGFloat(filter.pointPixelScale))
                config.ignoreShadowsSingleWindow = true; config.showsCursor = false; config.shouldBeOpaque = false
                var images: [CGImage] = [], times: [Double] = []
                var moving = Set<Data>(), silent = Set<Data>(), released = Set<Data>()
                var phase = -1
                let began = Date()
                while Date().timeIntervalSince(began) < 7.3 {
                    let elapsed = Date().timeIntervalSince(began)
                    let next = elapsed < 0.6 ? 0 : elapsed < 2.4 ? 1 : elapsed < 4.3 ? 2 : elapsed < 5.6 ? 3 : 4
                    if next != phase {
                        phase = next
                        if phase == 4 { _ = vm.endCallTranslationPress(completed: false, keyboard: true) }
                        else { localVoiceMeter.emit(phase == 1 || phase == 3 ? 0.7 : 0) }
                    }
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    let sampled = Date().timeIntervalSince(began)
                    images.append(image); times.append(sampled)
                    if let pixels = image.dataProvider?.data {
                        if elapsed > 0.8 && sampled < 1.8 { moving.insert(pixels as Data) }
                        if elapsed > 3.5 && sampled < 4.2 { silent.insert(pixels as Data) }
                        if elapsed > 6.7 { released.insert(pixels as Data) }
                    }
                    try? await Task.sleep(for: .milliseconds(35))
                }
                guard moving.count >= 3, silent.count == 1, released.count == 1,
                      !vm.orbMicrophoneFeedback, vm.outPhase == .failed else {
                    throw CallError("Local held voice motion/silence/release failed: \(moving.count)/\(silent.count)/\(released.count)")
                }
                let gifURL = directory.appendingPathComponent("failed-cloud-local-voice.gif")
                guard let gif = CGImageDestinationCreateWithURL(gifURL as CFURL, UTType.gif.identifier as CFString, images.count, nil) else {
                    throw CallError("Cannot create local voice animation")
                }
                CGImageDestinationSetProperties(gif, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
                for index in images.indices {
                    let delay = index + 1 < times.count ? times[index + 1] - times[index] : 0.08
                    CGImageDestinationAddImage(gif, images[index], [kCGImagePropertyGIFDictionary:
                        [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
                }
                guard CGImageDestinationFinalize(gif) else { throw CallError("Cannot save local voice animation") }
                try await capture("failed-cloud-local-voice-released", ornaments)
                report.checks.append("failed cloud + empty credentials: \(moving.count) distinct speech frames; silence and key-up each settle to one frame despite stale cloud/peer levels")
                vm.active = false
                report.status = "passed"; try writeReport(); return 0
            }
            if settingsIntegration {
                let defaultsOnly = ProcessInfo.processInfo.environment["VOICE_LAB_SETTINGS_DEFAULTS_ONLY"] == "1" ||
                    ProcessInfo.processInfo.environment["VOICE_LAB_SETTINGS_RECORDING_ONLY"] == "1"
                func check(_ condition: Bool, _ message: String) throws {
                    guard condition else { throw CallError(message) }
                    report.checks.append(message)
                }
                func press(_ title: String) async throws {
                    let snapshot = try await accessibilitySnapshot()
                    let translated = L10n.text(title)
                    guard let label = snapshot.rows.first(where: { $0.role == "AXButton" &&
                        ($0.label == translated || $0.label.hasPrefix(translated + ",")) })?.label else {
                        throw CallError("Settings AX button missing: " + translated)
                    }
                    let result = try await accessibilitySnapshot(pressLabel: label)
                    try check(result.trusted && result.pressStatus == AXError.success.rawValue, "settings AXPress: " + title)
                    await settle()
                }
                func fit(_ center: CGPoint) async -> ActivityOrbGeometry.Layout {
                    // Body measurements settle after navigation, as in the app's layout observer.
                    _ = arrange(center); await settle()
                    let ornaments = arrange(center); await settle()
                    return ornaments
                }
                func attached(_ name: String) throws {
                    guard let placement = surface.placement else { throw CallError("Settings placement absent") }
                    try check(surface.drawer == .settings && surface.wheelOpen && placement.stickyAuxiliary &&
                        bounds.contains(placement.capsule) && panel.frame.contains(placement.capsule) &&
                        !placement.capsule.intersects(placement.ringFrame), "attached settings geometry: " + name)
                    try check(NSApp.windows.filter { $0.isVisible }.allSatisfy { $0 === panel },
                              "one original NSPanel, no separate settings window: " + name)
                }
                if ProcessInfo.processInfo.environment["VOICE_LAB_SETTINGS_ANCHOR_ONLY"] == "1" {
                    for (position, center, edge) in positions {
                        surface.edgePose = edge.map { OrbEdgePose(side: $0) }
                        surface.showSettings(); pages.start(.home)
                        var ornaments = await fit(center)
                        let anchor = surface.placement!.capsule
                        try await capture("anchor-home-" + position, ornaments)
                        var backFrame: [Double]?
                        func stationary(_ name: String) async throws {
                            try attached(name + " / " + position)
                            let frame = surface.placement!.capsule
                            try check(frame.minX == anchor.minX && frame.maxY == anchor.maxY,
                                      "settings top and leading edge stay fixed: " + name + " / " + position)
                            let ax = try await accessibilitySnapshot()
                            guard let back = ax.rows.first(where: { $0.role == "AXButton" && $0.label == L10n.text("Назад") })?.frame else {
                                throw CallError("Back AX frame missing: " + name)
                            }
                            if let previous = backFrame {
                                try check(zip(previous, back).allSatisfy { pair in abs(pair.0 - pair.1) < 0.5 },
                                          "Back keeps the same screen target: " + name + " / " + position)
                            } else { backFrame = back }
                        }
                        pages.open(.models); ornaments = await fit(center)
                        try await stationary("models")
                        try await press("Перевод речи"); ornaments = await fit(center)
                        try await stationary("speech")
                        try await press("Подключить новую"); ornaments = await fit(center)
                        try await stationary("services")
                        try await press("Soniox"); ornaments = await fit(center)
                        try await stationary("key")
                        try await capture("anchor-key-" + position, ornaments)
                        for step in 1...3 {
                            try await press("Назад"); ornaments = await fit(center)
                            try await stationary("back-\(step)")
                        }
                        try check(pages.page == .models, "three Back presses return to models: " + position)
                        try await press("Назад"); ornaments = await fit(center)
                        try check(pages.page == .home && surface.placement!.capsule.minX == anchor.minX &&
                            surface.placement!.capsule.maxY == anchor.maxY, "last Back returns to the anchored home: " + position)
                        try await capture("anchor-return-" + position, ornaments)
                    }
                    report.status = "passed"; try writeReport(); return 0
                }
                if ProcessInfo.processInfo.environment["VOICE_LAB_SETTINGS_CONNECTIONS_ONLY"] == "1" {
                    func headerAnchor(in view: NSView) -> OrbAttachedHintHover.Anchor? {
                        if let anchor = view as? OrbAttachedHintHover.Anchor { return anchor }
                        return view.subviews.lazy.compactMap { headerAnchor(in: $0) }.first
                    }
                    func hint(_ text: String, name: String, center: CGPoint) async throws {
                        guard let anchor = headerAnchor(in: host), let window = anchor.window else {
                            throw CallError("Header hover anchor missing: " + name)
                        }
                        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                        // Inject only this fixture's native hover callback. No global pointer events.
                        anchor.changed(true, rect)
                        try? await Task.sleep(for: .seconds(OrbSurface.hintDwell + 0.4))
                        let ornaments = await fit(center)
                        let deadline = ProcessInfo.processInfo.systemUptime + 3
                        while !surface.panelHintMotion.pose.settled && ProcessInfo.processInfo.systemUptime < deadline {
                            try? await Task.sleep(for: .milliseconds(50))
                        }
                        let ax = try await accessibilitySnapshot()
                        try check(surface.panelHintText == L10n.text(text) && surface.panelHintMotion.pose.settled &&
                            surface.placement.flatMap { surface.attachedHint(in: $0) }.map { panel.frame.contains($0.attachment.child) } == true &&
                            ax.rows.contains { $0.description.contains(L10n.text(text)) && $0.role == "AXStaticText" },
                                  "header hint shown next to its own control: " + name)
                        try await capture(name, ornaments)
                        anchor.changed(false, nil)
                        try? await Task.sleep(for: .milliseconds(450))
                    }
                    for (position, center, edge) in positions {
                        surface.edgePose = edge.map { OrbEdgePose(side: $0) }
                        surface.showSettings(); pages.start(.models)
                        var ornaments = await fit(center)
                        let overview = try await accessibilitySnapshot()
                        try check(!overview.rows.contains { $0.label == L10n.text("Добавить подключение") },
                                  "overview has only task connections: " + position)
                        try await capture("connections-" + position, ornaments)
                        try await press("Перевод речи"); ornaments = await fit(center)
                        let empty = try await accessibilitySnapshot()
                        try check(empty.rows.contains { $0.description.contains(L10n.text("Подключи модель")) } &&
                            !empty.rows.contains { $0.label.contains(L10n.text("По направлениям")) },
                                  "empty speech page has invitation and one common model: " + position)
                        try await capture("connections-empty-" + position, ornaments)
                        try await hint("Подключить новую", name: "connections-plus-hint-" + position, center: center)
                        try await press("Подключить новую"); ornaments = await fit(center)
                        try check(pages.page == .connectionFlow(.kind(.cloud, .speech)), "direct services: " + position)
                        try await capture("connections-services-" + position, ornaments)
                        try await press("Soniox"); ornaments = await fit(center)
                        try check(pages.page == .connectionFlow(.provider(.key(.soniox, nil), .speech)), "direct key editor: " + position)
                        try await capture("connections-key-" + position, ornaments)
                        pages.start(.diagnosticReadiness); _ = await fit(center)
                        try await hint("Повторно проверить готовность к звонку", name: "connections-refresh-hint-" + position, center: center)
                    }
                    report.status = "passed"; try writeReport(); return 0
                }
                if ProcessInfo.processInfo.environment["VOICE_LAB_SETTINGS_DEVICES_ONLY"] == "1" {
                    let center = positions[0].1
                    let mic = Device(id: 43, uid: "synthetic-mic", name: "Микрофон MacBook Pro", input: 1, output: 0, transport: 0)
                    let bus = Device(id: 44, uid: VirtualMicrophone.legacyUID, name: "Metaxy", input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
                    let native = Device(id: 45, uid: VirtualMicrophone.nativeUID, name: "Metaxy Native", input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
                    vm.devices += [mic, bus]; vm.micUID = mic.uid; vm.virtualUID = bus.uid
                    surface.showSettings(); pages.start(.home)
                    _ = await fit(center)
                    try await press("Устройства")
                    var ornaments = await fit(center)
                    try attached("devices default")
                    var ax = try await accessibilitySnapshot()
                    try JSONEncoder().encode(ax).write(to: directory.appendingPathComponent("devices-default-ax.json"))
                    try check(!ax.rows.contains { $0.role != "AXWindow" &&
                        ($0.value.contains("Metaxy") || $0.label == "Metaxy" || $0.description.contains("BlackHole") ||
                         $0.label == L10n.text("Голос в звонке") || $0.value == L10n.text("Голос в звонке")) },
                              "ordinary devices show no driver or virtual route")
                    try check(!ax.rows.contains { $0.role == "AXButton" && $0.label == L10n.text("Дополнительно") },
                              "devices have no advanced disclosure")
                    for title in ["Микрофон", "Звук"] {
                        try check(ax.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(title)) }, "device picker reachable directly: " + title)
                    }
                    try check(!ax.rows.contains { $0.role == "AXButton" && $0.label == L10n.text("Автоматически") },
                              "automatic choice belongs inside the device picker")
                    try await capture("devices-default", ornaments)
                    let physicalDevices = vm.devices.filter { !VirtualMicrophone.isMetaxy($0) }
                    for (name, virtualDevices) in [("native", [native]), ("both", [bus, native]), ("none", [])] {
                        vm.devices = physicalDevices + virtualDevices
                        ornaments = await fit(center)
                        ax = try await accessibilitySnapshot()
                        try check(!ax.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text("Голос в звонке")) },
                                  "ordinary devices keep voice routing out with driver inventory: " + name)
                        for title in ["Микрофон", "Звук"] {
                            try check(ax.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(title)) },
                                      "physical device picker remains available with " + name + ": " + title)
                        }
                        try check(vm.virtualUID == bus.uid, "opening devices preserves the saved call route with inventory: " + name)
                        if name == "both" { try await capture("devices-with-native", ornaments) }
                    }
                    vm.devices = physicalDevices + [bus]
                    _ = await fit(center)
                    try await press("Микрофон"); ornaments = await fit(center)
                    try check(surface.deviceRoute == .microphone, "microphone opens its attached picker directly")
                    ax = try await accessibilitySnapshot()
                    for title in ["Автоматически", "Проверить микрофон"] {
                        try check(ax.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(title)) }, "microphone picker contains: " + title)
                    }
                    try await press(mic.name)
                    try check(!vm.autoMic && vm.micUID == mic.uid, "manual microphone choice applies without starting capture")
                    try await press("Автоматически")
                    try check(vm.autoMic, "microphone can return to automatic")
                    try await capture("devices-microphone", await fit(center))
                    try await press("Назад к устройствам"); _ = await fit(center)
                    try await press("Звук"); ornaments = await fit(center)
                    try check(surface.deviceRoute == .listening, "sound opens its attached picker directly")
                    ax = try await accessibilitySnapshot()
                    for title in ["Автоматически", "Проверить звук"] {
                        try check(ax.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(title)) }, "sound picker contains: " + title)
                    }
                    try await press("Наушники")
                    try check(!vm.autoSpeaker && vm.speakerUID == "synthetic-monitor", "manual output choice applies without audio playback")
                    try await press("Автоматически")
                    try check(vm.autoSpeaker, "output can return to automatic")
                    try await capture("devices-sound", await fit(center))
                    try await press("Назад к устройствам"); _ = await fit(center)
                    ax = try await accessibilitySnapshot()
                    try check(ax.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text("Микрофон")) }, "device selection remains directly available after returning")
                    surface.deviceRoute = .call
                    ornaments = await fit(center)
                    ax = try await accessibilitySnapshot()
                    try check(ax.rows.contains { $0.description.contains(L10n.text("Передача голоса готова")) } &&
                        !ax.rows.contains { $0.role == "AXButton" && $0.label == "Metaxy" }, "voice repair presents status without driver selection")
                    try await capture("devices-call-connection", ornaments)
                    vm.virtualUID = "missing"
                    _ = await fit(center)
                    try await press("Восстановить передачу голоса")
                    try check(vm.virtualUID == VirtualMicrophone.legacyUID, "stale saved route can be repaired without choosing a driver")
                    vm.devices.removeAll { $0.uid == VirtualMicrophone.legacyUID }
                    ornaments = await fit(center)
                    ax = try await accessibilitySnapshot()
                    try check(ax.rows.contains { $0.description.contains(L10n.text("Переустанови Metaxy, чтобы восстановить передачу голоса.")) }, "missing bundled driver offers app repair")
                    try await capture("devices-call-repair", ornaments)
                    report.status = "passed"; try writeReport(); return 0
                }
                if ProcessInfo.processInfo.environment["VOICE_LAB_SETTINGS_DIAGNOSTICS_ONLY"] == "1" {
                    let center = positions[0].1
                    for (name, page) in [("home", PreferencesPage.home), ("readiness", .diagnosticReadiness)] {
                        surface.showSettings(); pages.start(page)
                        let ornaments = await fit(center)
                        try attached(name)
                        let ax = try await accessibilitySnapshot()
                        try check(ax.rows.contains { $0.description.contains(L10n.text(page.title)) },
                                  "preferences heading rendered: " + name)
                        if page == .home {
                            try check(ax.rows.contains { $0.description.contains(L10n.text("Готовность к звонку")) },
                                      "direct settings entry: Готовность к звонку")
                            try check(!ax.rows.contains { $0.description.contains(L10n.text("Попробовать Metaxy")) },
                                      "demo entry removed from settings home")
                            try check(!ax.rows.contains { $0.role == "AXButton" && $0.label == L10n.text("Диагностика") },
                                      "technical diagnostics entry removed")
                        }
                        try await capture("settings-page-" + name, ornaments)
                    }
                    report.status = "passed"; try writeReport(); return 0
                }
                for (position, center, edge) in positions {
                    surface.drawer = nil; surface.expanded = true; surface.edgePose = edge.map { OrbEdgePose(side: $0) }
                    _ = await fit(center)
                    let ring = surface.placement!.ringFrame
                    try await press("Настройки")
                    var ornaments = await fit(center)
                    try check(pages.page == .home && surface.placement!.ringFrame == ring,
                              "settings sector keeps rigid wheel and opens original home: " + position)
                    try attached(position + " home")
                    let homeAX = try await accessibilitySnapshot()
                    for title in ["Устройства", "Подключения", "Запись и обработка", "Горячие клавиши", "Язык приложения", "Готовность к звонку"] {
                        try check(homeAX.rows.contains { $0.description.contains(L10n.text(title)) },
                                  "original settings home item at " + position + ": " + title)
                    }
                    try check(!homeAX.rows.contains { $0.description.contains(L10n.text("Попробовать Metaxy")) },
                              "demo entry removed from settings home: " + position)
                    for task in ModelTask.main {
                        try check(!homeAX.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(task.title) + ",") },
                                  "model task is absent from settings home at " + position + ": " + task.title)
                    }
                    try await capture("settings-" + position + "-home", ornaments)
                    try await press("Запись и обработка"); ornaments = await fit(center)
                    try check(pages.page == .records, "recording settings open inside original panel: " + position)
                    try attached(position + " recording")
                    let recordingAX = try await accessibilitySnapshot()
                    try check(!recordingAX.rows.contains { row in
                        ["Параметры сеанса", "Дополнительные параметры", "Перевод при удержании",
                         "Восстановление связи", "Подключаться к звонкам автоматически"].contains {
                            row.description.contains(L10n.text($0))
                        }
                    }, "built-in call behavior has no switches or nested settings: " + position)
                    try check(!recordingAX.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix("Транскрибация") }, "transcription removed from recording settings: " + position)
                    let recordingActions = ["Автозапись звонков", "Обрабатывать после записи", "Открыть папку записей", "Срок хранения"]
                    for title in recordingActions {
                        try check(recordingAX.rows.contains { $0.description.contains(L10n.text(title)) }, "recording action reachable: " + title)
                    }
                    try check(!recordingAX.rows.contains { $0.label == L10n.text("Папка встречи") ||
                        $0.description.contains(L10n.text("Оригиналы, переводы и результаты — в одной папке встречи.")) },
                              "recording settings omit the meeting folder and permanent footer: " + position)
                    for title in ["Обработать вручную…", "Подключения", "LLM-обработка"] {
                        try check(!recordingAX.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(title)) },
                                  "unrelated recording entry removed: " + title)
                    }
                    try await capture("settings-" + position + "-recording", ornaments)
                    if defaultsOnly {
                        try await press("Срок хранения"); ornaments = await fit(center)
                        try check(pages.page == .recordingRetention, "retention opens its own titled page: " + position)
                        try attached(position + " retention choices")
                        let choices = try await accessibilitySnapshot()
                        try JSONEncoder().encode(choices).write(to: directory.appendingPathComponent("retention-" + position + "-ax.json"))
                        try await capture("settings-" + position + "-retention-choices", ornaments)
                        try check(choices.rows.contains { $0.role != "AXWindow" && $0.role != "AXButton" && $0.description.contains(L10n.text("Срок хранения")) } &&
                            !choices.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text("Срок хранения")) },
                                  "retention title replaces the duplicate settings row: " + position)
                        for policy in RecordingRetention.allCases {
                            try check(choices.rows.contains { $0.role == "AXButton" && $0.label == L10n.text(policy.title) },
                                      "retention choice reachable at " + position + ": " + policy.title)
                        }
                        try check(!choices.rows.contains { $0.role == "AXScrollBar" },
                                  "all retention choices fit without scrolling: " + position)
                        let policy: RecordingRetention = position == positions[0].0 ? .forever : position == positions[1].0 ? .week : position == positions[2].0 ? .year : .month
                        try await press(policy.title); ornaments = await fit(center)
                        try check(pages.page == .records && vm.meetingProcessing.retention == policy && RecordingRetention.stored(in: defaults) == policy,
                                  "retention AX choice reaches persistent recorder policy: " + policy.title)
                        let selected = try await accessibilitySnapshot()
                        try check(selected.rows.contains { $0.role == "AXButton" && $0.label.contains(L10n.text("Срок хранения")) && $0.label.contains(L10n.text(policy.title)) },
                                  "retention value is shown after returning: " + position)
                        try await capture("settings-" + position + "-retention-selected", ornaments)
                        try await press("Срок хранения"); _ = await fit(center)
                        if policy == .forever {
                            let reopened = try await accessibilitySnapshot()
                            try check(reopened.rows.contains { $0.description.contains(L10n.text("Автоудаление выключено. Записи сохраняются, пока ты не удалишь их сам.")) }, "no-delete explanation shown on retention page")
                        }
                        try await press("Назад"); _ = await fit(center)
                        try check(pages.page == .records && vm.meetingProcessing.retention == policy,
                                  "retention Back returns to recording settings without changing policy: " + position)
                        try await press("Назад"); _ = await fit(center)
                        try check(pages.page == .home, "recording Back returns home: " + position)
                        try await press("Запись и обработка"); _ = await fit(center)
                        try check(vm.meetingProcessing.retention == policy, "retention survives recording page reopen: " + position)
                        try await press("Назад"); _ = await fit(center)
                        try await press("Закрыть настройки"); _ = await fit(center)
                        try check(surface.drawer == nil && surface.wheelOpen, "Close returns to original wheel: " + position)
                        try writeReport()
                        continue
                    }
                    try await press("Назад"); _ = await fit(center)
                    try await press("Подключения"); ornaments = await fit(center)
                    try check(pages.page == .models, "connections overview opens from settings home: " + position)
                    let connectionsAX = try await accessibilitySnapshot()
                    try await capture("settings-" + position + "-connections", ornaments)
                    for task in ModelTask.main {
                        try check(connectionsAX.rows.contains { $0.role == "AXButton" && $0.label.hasPrefix(L10n.text(task.title) + ",") },
                                  "model task is inside connections at " + position + ": " + task.title)
                    }
                    try await capture("settings-" + position + "-connections", ornaments)
                    try await press("Обработка текста"); ornaments = await fit(center)
                    try check(pages.page == ModelTask.text.page, "text task reachable inside connections: " + position)
                    try attached(position + " text task")
                    try await capture("settings-" + position + "-text", ornaments)
                    try await press("Подключить новую"); _ = await fit(center)
                    try await press(ModelConnectionKind.api.title); _ = await fit(center)
                    try await press("Текст · совместимый API"); ornaments = await fit(center)
                    if case .connectionFlow(.editor(let record, .text, true)) = pages.page {
                        try check(record.adapter == .textAPI, "compatible API editor reachable: " + position)
                    } else { try check(false, "compatible API editor reachable: " + position) }
                    try attached(position + " editor")
                    try check(surface.modelSubmenu == nil, "connection editor stays in settings panel: " + position)
                    try await capture("settings-" + position + "-connection", ornaments)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Записи встреч"); _ = await fit(center)
                    try await press("Язык и участники встречи"); ornaments = await fit(center)
                    try check(pages.page == .meetingTranscription, "meeting language page reachable inside task: " + position)
                    try attached(position + " transcription")
                    try await capture("settings-" + position + "-transcription", ornaments)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Субтитры звонка"); ornaments = await fit(center)
                    try check(pages.page == .captionSource && surface.modelSubmenu == nil,
                              "captions open in same settings panel: " + position)
                    try attached(position + " captions")
                    try await capture("settings-" + position + "-captions", ornaments)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Перевод речи"); _ = await fit(center)
                    let speechAX = try await accessibilitySnapshot()
                    try check(!speechAX.rows.contains { $0.label.contains(L10n.text("По направлениям")) }, "speech has one model for both directions: " + position)
                    try await capture("settings-" + position + "-speech", ornaments)
                    try await press("Подключить новую"); _ = await fit(center)
                    try check(pages.page == .connectionFlow(.kind(.cloud, .speech)), "plus opens services directly: " + position)
                    try await press("Soniox"); _ = await fit(center)
                    try check(pages.page == .connectionFlow(.provider(.key(.soniox, nil), .speech)), "service opens key directly: " + position)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Назад"); _ = await fit(center)
                    try await press("Назад"); _ = await fit(center)
                    try check(pages.page == .models, "Back returns from speech to connections: " + position)
                    try await press("Назад"); _ = await fit(center)
                    try check(pages.page == .home, "Back returns from connections to settings home: " + position)
                    try await press("Закрыть настройки"); _ = await fit(center)
                    try check(surface.drawer == nil && surface.wheelOpen, "Close returns to original wheel: " + position)
                    openSettings(.coaching, reviewID: exactReviewID)
                    ornaments = await fit(center)
                    try attached(position + " review")
                    let reviewAX = try await accessibilitySnapshot()
                    try check(pages.page == .coaching && pages.reviewFocusID == exactReviewID &&
                        reviewAX.rows.contains { $0.description.contains("W6 SYNTHETIC EXACT REVIEW") } &&
                        !reviewAX.rows.contains { $0.description.contains("SYNTHETIC NEWER REPORT") },
                        "attached onAppear preserves exact older review: " + position)
                    try await capture("settings-" + position + "-review", ornaments)
                    try await press("Назад"); _ = await fit(center)
                    try check(pages.page == .home, "review Back returns home without reopening consumed request: " + position)
                    try writeReport()
                }
                if defaultsOnly { report.status = "passed"; try writeReport(); return 0 }
                // Every preferences destination shares the production header and
                // measured body. Review all of them, including the longer forms.
                // A manual-command draft keeps the model page entirely offline.
                vm.meetingProcessing.select(.command, persist: false)
                surface.edgePose = nil
                let center = positions[0].1
                let galleryStore = ModelConnectionsStore(defaults: defaults, writeKey: { _, _ in
                    throw CallError("Fixture cannot store credentials")
                })
                var galleryAPI = ModelConnectionRecord(adapter: .openAITranscription)
                galleryAPI.name = "Рабочее распознавание"; galleryAPI.model = "speech-model"
                galleryAPI.endpoint = "https://speech.example.test/v1"; galleryAPI.cloudAllowed = true
                try galleryStore.save(galleryAPI)
                let galleryApple = galleryStore.document.connections.first { $0.adapter == .appleSpeech }!
                let destinations: [(String, PreferencesPage)] = [
                    ("home", .home), ("language", .appLanguage), ("devices", .devices),
                    ("models", .models), ("speech", .speechModel), ("captions", .captionSource),
                    ("directions", .directions), ("shortcuts", .shortcuts), ("recording", .records),
                    ("transcription", .meetingTranscription), ("llm", .meetingLLM),
                    ("model", .meetingModel), ("connection", .meetingConnection), ("advanced", .meetingAdvanced),
                    ("languages", .meetings), ("call-app", .meetingApplication),
                    ("my-language", .myLanguage), ("peer-language", .peerLanguage),
                    ("review", .coaching), ("readiness", .diagnosticReadiness),
                    ("connection-types", .connectionFlow(.types(nil))),
                    ("connection-add", .connectionFlow(.types(.dictation))),
                    ("connection-choose-dictation", ModelTask.dictation.page),
                    ("connection-choose-meetings", ModelTask.meetings.page),
                    ("connection-choose-text", ModelTask.text.page),
                    ("connection-choose-diarization", ModelTask.diarization.page),
                    ("connection-cloud", .connectionFlow(.kind(.cloud, nil))),
                    ("connection-local", .connectionFlow(.kind(.local, nil))),
                    ("connection-own-api", .connectionFlow(.kind(.api, nil))),
                    ("connection-programs", .connectionFlow(.kind(.program, nil))),
                    ("connection-openai", .connectionFlow(.service(.openAI, nil))),
                    ("connection-apple", .connectionFlow(.editor(galleryApple, nil))),
                    ("connection-api", .connectionFlow(.editor(galleryAPI, nil))),
                    ("connection-saved", .connectionFlow(.saved(galleryAPI))),
                    ("connection-command", .connectionFlow(.editor(ModelConnectionRecord(adapter: .sttCommand), .dictation, selectOnSave: true))),
                    ("connection-diarization", .connectionFlow(.editor(ModelConnectionRecord(adapter: .sherpaONNX), nil))),
                    ("connection-diarization-command", .connectionFlow(.editor(ModelConnectionRecord(adapter: .diarizationCommand), nil))),
                    ("connection-provider-edit", .connectionFlow(.provider(.actions(.live), .speech))),
                    ("connection-provider-key", .connectionFlow(.provider(.key(.openAI), .speech))),
                    ("connection-incoming", .connectionFlow(.direction(.incoming)))
                ]
                for (name, page) in destinations {
                    surface.showSettings(); surface.modelSubmenu = nil; surface.deviceRoute = nil
                    pages.start(page)
                    let ornaments = await fit(center)
                    try attached("all pages / " + name)
                    let ax = try await accessibilitySnapshot()
                    if page == .records {
                        try check(!ax.rows.contains { row in
                            ["Параметры сеанса", "Дополнительные параметры", "Перевод при удержании",
                             "Восстановление связи", "Подключаться к звонкам автоматически"].contains { row.description.contains(L10n.text($0)) }
                        }, "recording settings expose no switches or navigation for built-in call behavior")
                    }
                    try check(ax.rows.contains { $0.description.contains(L10n.text(page.title)) },
                              "preferences heading rendered: " + name)
                    try await capture("settings-page-" + name, ornaments)
                }
                pages.start(.devices)
                for route in DeviceRoute.allCases {
                    surface.deviceRoute = route
                    let ornaments = await fit(center)
                    try attached("device picker / " + String(route.rawValue))
                    try await capture("settings-device-" + String(route.rawValue), ornaments)
                }
                report.status = "passed"; try writeReport(); return 0
            }
            if wheelIntegration {
                let center = positions[0].1
                surface.expanded = true
                surface.activeSession = true // Visual fixture only; Interpreter remains offline.
                vm.outgoingMode = .original; vm.listeningMode = .originalAndSubtitles; vm.subtitlesEnabled = false
                var ornaments = arrange(center); await settle()
                func check(_ condition: Bool, _ message: String) throws {
                    guard condition else { throw CallError(message) }
                    report.checks.append(message)
                }
                func press(_ label: String) async throws {
                    let ax = try await accessibilitySnapshot(pressLabel: L10n.text(label))
                    try check(ax.trusted && ax.pressStatus == AXError.success.rawValue, "AXPress: " + label)
                    await settle()
                }
                func synchronizeVisual() {
                    state.activity = ActivityState(.init(active: true, captionsOn: vm.subtitlesEnabled,
                        ownVoiceOn: vm.outgoingMode == .translation))
                    surface.captions = vm.subtitlesEnabled
                    state.captions = vm.subtitlesEnabled ? [CaptionPhrase(id: .init(direction: .incoming, number: 1),
                        text: "Синтетические субтитры без аудио", began: Date(), updated: Date())] : []
                }
                let initialAX = try await accessibilitySnapshot()
                try await capture("wheel-five-sectors", ornaments)
                for action in WheelAction.allCases {
                    try check(initialAX.rows.contains { $0.role == "AXButton" && $0.label == L10n.text(action.title) },
                              "five-sector label: " + action.title)
                }
                let fixedRing = surface.placement!.ringFrame
                let baseHitZones = state.hitZones.count
                for control in RadialMenuLayout.controls {
                    surface.hovered = control
                    surface.trackPointer(inMenu: true, sector: control, now: ProcessInfo.processInfo.systemUptime, debounce: false)
                    await settle()
                    ornaments = arrange(center)
                    try check(surface.preview == nil && surface.pinned == nil && surface.drawer == nil
                        && surface.hint == control && state.hitZones.count == baseHitZones
                        && surface.placement!.ringFrame == fixedRing, "hover label passes input; no panel; rigid wheel: " + control.rawValue)
                    try await capture("wheel-hover-" + control.rawValue, ornaments)
                }
                let hintPositions = positions + [
                    ("bottom-left", CGPoint(x: bounds.minX, y: bounds.minY), OrbEdge.left),
                    ("bottom-right", CGPoint(x: bounds.maxX, y: bounds.minY), OrbEdge.right),
                    ("top-left", CGPoint(x: bounds.minX, y: bounds.maxY), OrbEdge.left)
                ]
                for (position, point, edge) in hintPositions {
                    surface.edgePose = edge.map { OrbEdgePose(side: $0) }
                    surface.hovered = .language
                    surface.trackPointer(inMenu: false, sector: .language, now: ProcessInfo.processInfo.systemUptime, debounce: false)
                    ornaments = arrange(point); await settle()
                    let placement = surface.placement!
                    try check(bounds.contains(placement.hint) && !placement.hint.intersects(placement.disk), "attached hint fits: " + position)
                    try await capture("wheel-hint-" + position, ornaments)
                }
                surface.edgePose = nil
                surface.trackPointer(inMenu: false, sector: nil, now: ProcessInfo.processInfo.systemUptime)
                ornaments = arrange(center); await settle()
                try check(surface.hint == nil, "leaving wheel hides attached hint")
                surface.hovered = nil
                try await press("Мой голос")
                try check(vm.outgoingMode == .translation, "own-voice AX tap enables continuous preference offline")
                synchronizeVisual(); ornaments = arrange(center); await settle()
                try await capture("wheel-own-voice", ornaments)
                try await press("Мой голос")
                try check(vm.outgoingMode == .original, "own-voice second AX tap disables continuous preference")
                try await press("Субтитры")
                try check(vm.subtitlesEnabled && !vm.listeningMode.playsAudio, "captions AX tap preserves peer voice off")
                synchronizeVisual(); ornaments = arrange(center); await settle()
                try await capture("wheel-captions", ornaments)
                try await press("Субтитры"); synchronizeVisual()
                let beforePair = vm.languagePair
                try await press("Язык")
                ornaments = arrange(center); await settle()
                try check(vm.languagePair == beforePair && !vm.active && surface.pinned == .language,
                          "globe AX tap opens list without changing pair or starting session")
                let languageAX = try await accessibilitySnapshot()
                for side in MeetingLanguageDirection.allCases {
                    try check(languageAX.rows.contains { $0.role == "AXButton" && $0.label == L10n.text(side.title)
                        && $0.value == side.name(in: vm) }, "language card exposes role and current value: " + side.rawValue)
                }
                try await capture("wheel-language-list", ornaments)
                try await press(L10n.languageName("de", russian: "Немецкий"))
                try check(vm.outTarget == "de" && vm.target == beforePair.mine && surface.pinned == .language,
                          "language list changes peer target and keeps pair visible")
                try await press("Мой язык")
                try await press(L10n.languageName("es", russian: "Испанский"))
                try check(vm.target == "es" && vm.outTarget == "de" && !vm.active,
                          "language list changes own target independently without starting audio")
                try await press("Поменять языки местами")
                try check(vm.target == "de" && vm.outTarget == "es" && surface.callLanguageDirection == .mine,
                          "language swap reverses pair and preserves selected card without starting audio")
                try await press("Поменять языки местами")
                vm.notebookSpeaking = true
                await settle()
                let lockedAX = try await accessibilitySnapshot()
                try check(lockedAX.rows.contains { $0.label == L10n.text("Поменять языки местами") && !$0.enabled }
                    && lockedAX.rows.contains { $0.label == L10n.languageName("en", russian: "Английский") && !$0.enabled },
                          "language swap and choices expose the shared busy-state lock")
                try await capture("wheel-language-locked", ornaments)
                vm.notebookSpeaking = false
                for (position, point, edge) in positions {
                    surface.edgePose = edge.map { OrbEdgePose(side: $0) }
                    ornaments = arrange(point); await settle()
                    let languagePanel = surface.placement!.otherPreviews[.language]!
                    try check(bounds.contains(languagePanel) && !languagePanel.intersects(surface.placement!.disk),
                              "language list fits beside wheel: " + position)
                    try await capture("wheel-language-pair-" + position, ornaments)
                }
                surface.edgePose = nil
                ornaments = arrange(center); await settle()
                try await press("Язык")
                try check(surface.pinned == nil && vm.target == "es" && vm.outTarget == "de",
                          "second globe AX tap closes picker and retains selected pair")
                try await press("Язык")
                try check(surface.callLanguageDirection == .peer, "reopening globe starts with peer list")
                try await press("Закрыть раздел")
                try check(surface.pinned == nil, "language picker close button dismisses panel")
                try await press("Диктовка")
                try check(vm.dictation.state == .unavailable && !vm.dictation.state.isActive,
                          "unavailable dictation never becomes active")
                let item = SystemHUD.shared.store.entries.first { $0.item.title == "Диктовка не настроена" }
                try check(item?.item.symbol == "mic.slash", "unavailable dictation uses shared HUD confirmation")
                if let window = SystemHUD.shared.visibleWindows.first {
                    try await capture("dictation-unavailable-hud", ornaments, window: window)
                } else { throw CallError("Shared dictation HUD window missing") }
                SystemHUD.shared.close()
                let provider = OrbSmokeDictationProvider()
                vm.dictation = DictationSession(provider: provider)
                vm.dictation.onChange = { vm.objectWillChange.send() }
                try await press("Диктовка")
                try check(vm.dictation.state.isActive && provider.starts == 1, "synthetic provider successful start enables actual DictationSession active state")
                ornaments = arrange(center); await settle()
                try await capture("wheel-dictation-active", ornaments)
                for (position, point, edge) in positions {
                    surface.edgePose = edge.map { OrbEdgePose(side: $0) }; surface.expanded = false
                    ornaments = arrange(point); await settle()
                    try check(ornaments.drops.isEmpty,
                              "dictation stays in hub and controls without floating drops: " + position)
                    try await capture("dictation-" + position, ornaments)
                }
                surface.edgePose = nil; surface.expanded = true
                ornaments = arrange(center); await settle()
                try await press("Диктовка")
                try check(!vm.dictation.state.isActive && provider.stops == 1, "dictation second AX tap stops same synthetic provider")
                ornaments = arrange(center); await settle()
                try await capture("wheel-dictation-stopped", ornaments)
                try await press("Настройки")
                ornaments = arrange(center); await settle()
                try check(surface.drawer == .settings && surface.placement?.stickyAuxiliary == true && pages.page == .home,
                          "settings AX tap opens original attached drawer in same NSPanel")
                try await capture("settings-attached", ornaments)
                surface.back()
                openSettings(.coaching, reviewID: exactReviewID)
                ornaments = arrange(center); await settle()
                let reviewAX = try await accessibilitySnapshot()
                try check(pages.page == .coaching && pages.reviewFocusID == exactReviewID
                    && reviewAX.rows.contains { $0.description.contains("W6 SYNTHETIC EXACT REVIEW") }
                    && !reviewAX.rows.contains { $0.description.contains("SYNTHETIC NEWER REPORT") },
                    "review request → attached drawer onAppear → exact older report visible in exported AX")
                try await capture("review-exact-deep-link", ornaments)
                surface.back()

                // Own app event queue only, no CGEvent/global post. Polling reads this
                // fixture's modifier state; no physical modifier or other process is changed.
                var fixtureFlags: NSEvent.ModifierFlags = []
                var effects: [String] = []
                let monitor = CommandHoldMonitor()
                monitor.install(observeGlobal: false, modifiers: { fixtureFlags }, tap: {
                    effects.append("tap"); WheelAction.ownVoice.perform(on: vm, settings: {})
                }, begin: {
                    effects.append("begin"); vm.selectOutgoingMode(.translation); state.held = true
                }, end: {
                    effects.append("end"); if state.held { vm.selectOutgoingMode(.original) }; state.held = false
                })
                defer { monitor.stop() }
                func key(_ flags: NSEvent.ModifierFlags, chord: Bool = false) async {
                    fixtureFlags = flags
                    if let event = NSEvent.keyEvent(with: chord ? .keyDown : .flagsChanged, location: .zero,
                        modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: panel.windowNumber, context: nil, characters: chord ? "c" : "",
                        charactersIgnoringModifiers: chord ? "c" : "", isARepeat: false, keyCode: chord ? 8 : 55) {
                        NSApp.postEvent(event, atStart: false)
                    }
                    try? await Task.sleep(for: .milliseconds(45))
                }
                effects.removeAll()
                await key(.command); await key([])
                try check(effects == ["tap"] && vm.outgoingMode == .translation,
                          "native own-queue Command short tap → production monitor tap → latched action")
                synchronizeVisual(); ornaments = arrange(center); await settle()
                try await capture("command-short-tap-latched", ornaments)
                await key(.command); await key([])
                try check(effects == ["tap", "tap"] && vm.outgoingMode == .original,
                          "native second Command tap switches latched action off")
                effects.removeAll()
                await key(.command)
                try? await Task.sleep(for: .milliseconds(300))
                try check(effects == ["begin"] && state.held, "native Command hold reaches production monitor begin")
                synchronizeVisual(); ornaments = arrange(center); await settle()
                try await capture("command-held", ornaments)
                await key([])
                try check(effects == ["begin", "end"] && !state.held && vm.outgoingMode == .original,
                          "native Command release ends temporary synthetic ownership without tap")
                synchronizeVisual(); ornaments = arrange(center); await settle()
                try await capture("command-released", ornaments)
                effects.removeAll()
                await key(.command); await key(.command, chord: true); await key([])
                try check(effects.isEmpty && vm.outgoingMode == .original, "native Command-C chord cannot emit tap or hold")
                report.checks.append("Keyboard delivery is native NSEvent to own queue; modifier sampling and audio ownership are synthetic. No global event, audio, provider network, or live session.")
                report.status = "passed"; try writeReport(); return 0
            }
            let selectedScenarios = hudIntegration ? [
                Scenario(name: "hud-call-microphone", input: .init(active: true, callMicrophoneRequired: true), menu: true),
                Scenario(name: "hud-monitor", input: .init(active: true, monitorUnavailable: true), menu: true),
                Scenario(name: "hud-source", input: .init(active: true, silentIncomingHint: "Нет звука"), menu: true),
                Scenario(name: "hud-incoming", input: .init(active: true, incomingFailure: "Проверь подключение."), menu: true),
                Scenario(name: "hud-outgoing", input: .init(active: true, outgoingFailure: "Проверь подключение."), menu: true)
            ] : scenarios
            for (position, center, edge) in (hudIntegration ? Array(positions.prefix(1)) : positions) {
                for expanded in (hudIntegration ? [false] : [false, true]) {
                    surface.edgePose = edge.map { OrbEdgePose(side: $0) }; surface.expanded = expanded
                    for scenario in selectedScenarios {
                        navigation.activityRepairTarget = nil
                        state.activity = ActivityState(scenario.input); state.level = scenario.level; state.held = scenario.held
                        vm.inStats.inputLevel = scenario.level
                        vm.outStats.inputLevel = scenario.level
                        surface.activeSession = scenario.input.active; surface.captions = scenario.captions
                        state.captions = scenario.captions ? [CaptionPhrase(id: .init(direction: .incoming, number: 1),
                            text: "Обсудим план на следующую неделю.", began: Date(), updated: Date())] : []
                        var ornaments = arrange(center)
                        await settle()
                        if scenario.menu {
                            guard ornaments.attention.isNull else { throw CallError("Остался отдельный пузырь внимания.") }
                            hud.close()
                            if let hudBridge { hudBridge.consume(.attentionChanged(state.activity.attention)) }
                            else if let item = SystemHUDItem.attention(state.activity.attention) {
                                let attention = state.activity.attention
                                hud.show(item, action: { hud.onFixAttention?(attention) })
                            }
                            await settle()
                            guard let alert = hud.store.entries.first(where: { $0.item.kind == .alert })?.item,
                                  alert.persistent, alert.button == "Исправить" else {
                                throw CallError("Bridge не показал HUD исправления.")
                            }
                            let name = alert.title + ". " + alert.subtitle
                            let pressed = try await accessibilitySnapshot(pressLabel: name)
                            guard pressed.trusted, pressed.pressStatus == AXError.success.rawValue else {
                                throw CallError("Системное AX-нажатие исправления не сработало: " + name)
                            }
                            await settle()
                            guard navigation.activityRepairTarget == nil, pages.problem == state.activity.attention,
                                  surface.drawer == .settings else { throw CallError("Исправление не открыло проблему и настройки.") }
                            ornaments = arrange(center); await settle()
                            report.checks.append(position + " / " + String(expanded) + " / " + scenario.name + ": HUD AX press → problem and repair controls " + state.activity.attention.target!.rawValue)
                        }
                        try await capture(position + "-" + (expanded ? "expanded-" : "compact-") + scenario.name, ornaments)
                        if scenario.menu {
                            // Preserve view identity while the source clears; production onChange must close the menu.
                            state.activity = ActivityState(.init(active: true))
                            hudBridge?.consume(.attentionChanged(.none))
                            await settle()
                            if hudIntegration {
                                guard !hud.store.entries.contains(where: { $0.item.kind == .alert }),
                                      hud.store.entries.contains(where: { $0.item.kind == .confirmation && $0.item.title == "Перевод снова доходит" }) else {
                                    throw CallError("Устранение причины не сменило alert на подтверждение.")
                                }
                                report.checks.append(scenario.name + ": source cleared → alert dismissed and recovery HUD shown")
                            }
                            guard navigation.activityRepairTarget == nil else { throw CallError("Исправленное внимание оставило меню открытым.") }
                            pages.problem = nil; surface.dismissPanels()
                            report.checks.append(position + " / " + String(expanded) + ": source resolved → alert closed")
                        }
                        try writeReport()
                    }
                }
            }
            // Accessibility variants use exactly the same rendered view, not OS preference writes.
            for (position, center, edge) in (hudIntegration ? [] : positions) {
                surface.edgePose = edge.map { OrbEdgePose(side: $0) }; surface.expanded = false; surface.captions = false
                for variant in ["reduce-motion", "increase-contrast"] {
                    state.reduced = variant == "reduce-motion"; state.contrast = variant == "increase-contrast"
                    state.activity = ActivityState(.init(active: true, speaking: true, captionsOn: true, peerVoiceOn: true,
                        ownVoiceOn: true, recording: true, monitorUnavailable: true))
                    state.time = 1.2
                    let ornaments = arrange(center); await settle()
                    try await capture(position + "-" + variant, ornaments)
                }
            }
            report.checks.append(hudIntegration ? "5 HUD repair targets: exported AXPress → problem details and settings → source clear → recovery confirmation"
                : "\(report.shots.count) actual-window snapshots: \(scenarios.count) states × 4 positions × compact/expanded + 8 accessibility variants")
            report.status = "passed"; try writeReport(); return 0
        } catch {
            report.status = "failed"; report.error = error.localizedDescription; try? writeReport()
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); return 1
        }
    }
    private static func rect(_ rect: CGRect) -> [Double] { [rect.minX, rect.minY, rect.width, rect.height].map(Double.init) }
    /// Inspect from a second process: SwiftUI's exported accessibility elements
    /// are not NSAccessibilityProtocol objects in the hosting view's local tree.
    private static func accessibilitySnapshot(pressLabel: String? = nil) async throws -> AXSnapshot {
        let executable = Bundle.main.executableURL!
        let pid = getpid()
        return try await Task.detached {
            let process = Process(); let output = Pipe()
            process.executableURL = executable
            process.arguments = ["--v2-orb-ax", String(pid)] + (pressLabel.map { [$0] } ?? [])
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CallError("Внешний AX probe завершился с ошибкой.") }
            return try JSONDecoder().decode(AXSnapshot.self, from: data)
        }.value
    }

    /// Isolated helper entry, before normal app startup. It only reads the named
    /// process's windows and may press one explicitly named accessibility element.
    nonisolated static func inspectAccessibility(pid: pid_t, pressLabel: String?, pressLast: Bool = false) -> Int32 {
        func attribute(_ element: AXUIElement, _ name: String) -> Any? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        func frame(_ element: AXUIElement) -> [Double]? {
            guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute),
                  CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
                  CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero, dimensions = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
                  AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
            return [point.x, point.y, dimensions.width, dimensions.height].map(Double.init)
        }
        let app = AXUIElementCreateApplication(pid)
        var queue = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var rows: [AXRow] = []; var pressStatus: Int32?; var pressTarget: AXUIElement?
        while !queue.isEmpty && rows.count < 300 {
            let element = queue.removeFirst()
            let row = AXRow(role: attribute(element, kAXRoleAttribute) as? String ?? "",
                identifier: attribute(element, kAXIdentifierAttribute) as? String ?? "",
                label: attribute(element, kAXDescriptionAttribute) as? String ?? attribute(element, kAXTitleAttribute) as? String ?? "",
                value: attribute(element, kAXValueAttribute).map { String(describing: $0) } ?? "",
                enabled: attribute(element, kAXEnabledAttribute) as? Bool ?? true, frame: frame(element))
            rows.append(row)
            if let pressLabel, row.label == pressLabel, pressTarget == nil || pressLast {
                pressTarget = element
            }
            queue.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        if let pressTarget { pressStatus = AXUIElementPerformAction(pressTarget, kAXPressAction as CFString).rawValue }
        do {
            let snapshot = AXSnapshot(trusted: AXIsProcessTrusted(), rows: rows, pressStatus: pressStatus)
            FileHandle.standardOutput.write(try JSONEncoder().encode(snapshot)); return 0
        } catch { return 1 }
    }

}

@MainActor private final class OrbSmokeState: ObservableObject {
    @Published var activity = ActivityState()
    @Published var level = 0.75
    @Published var captions: [CaptionPhrase] = []
    @Published var reduced = false
    @Published var contrast = false
    @Published var time = 0.4
    @Published var held = false
    var hitZones: [CGRect] = []
}
@MainActor private struct OrbSmokeRoot: View {
    let vm: Interpreter
    let navigation: StudioInterfaceState
    let surface: OrbSurface
    let shortcuts: ShortcutConfiguration
    let pages: PreferencesNavigation
    @ObservedObject var state: OrbSmokeState
    var settings: (StudioSection) -> Void = { _ in }
    var body: some View {
        StudioRemote(vm: vm, navigation: navigation, shortcuts: shortcuts, surface: surface,
            toggleExpansion: {}, transport: {}, settings: settings, endSession: {},
            hitZones: { state.hitZones = $0 }, pages: pages, captionPreview: state.captions,
            activityPreview: state.activity, activityTime: state.time, heldPreview: state.held,
            reduceMotionPreview: state.reduced, increaseContrastPreview: state.contrast)
    }
}

/// Explicit synthetic provider: it records contract calls without microphone or network.
@MainActor private final class OrbSmokeDictationProvider: DictationProvider {
    var onFailure: ((String) -> Void)?
    var starts = 0
    var stops = 0
    func start() async throws { starts += 1 }
    func stop() async throws { stops += 1 }
}
