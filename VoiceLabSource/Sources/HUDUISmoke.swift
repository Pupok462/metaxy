import AppKit
import SwiftUI

/// Synthetic state only: no Interpreter, detectors, input devices or network.
/// Screenshots use WindowServer's visible production NSPanel, not an offscreen view.
@MainActor enum HUDUISmoke {
    static let fixtures: [(String, SystemHUDItem)] = [
        ("connection", .init(kind: .connection, title: "Подключён к Zoom", subtitle: "RU ⇄ EN · MacBook Pro Speakers", symbol: "waveform.circle")),
        ("recording", .recordingStarted),
        ("warning", SystemHUDItem.attention(.needsAction(reason: .callInputOther, target: .callMicrophone))!),
        ("error", SystemHUDItem.attention(.error(reason: .outgoingFailed, message: ActivityState.Reason.outgoingFailed.message))!),
        ("call-end", .init(kind: .callEnd, title: "Звонок записан · 12 мин", subtitle: "Готовим текст и разбор", symbol: "doc.text", tone: .success, progress: 0.42, showsProgress: true)),
        ("language", .init(kind: .language, title: "Язык перевода", subtitle: "RU ⇄ DE", symbol: "globe")),
        ("not-recording", .recordingSkipped),
        ("fixed", .init(kind: .confirmation, title: "Перевод снова доходит", subtitle: "Вход звонка: BlackHole 2ch", symbol: "checkmark", tone: .success)),
        ("partial-retry", .init(kind: .callEnd, title: "Разбор не выполнен", subtitle: "Нет обработчика", symbol: "doc.text", tone: .warning, button: "Открыть")),
        ("progress-indeterminate", .init(kind: .callEnd, title: "Звонок записан", subtitle: "Готовим текст и разбор", symbol: "doc.text", showsProgress: true)),
        ("long-text", .init(kind: .connection, title: "Подключён к звонку с очень длинным названием", subtitle: "RU ⇄ EN · Очень длинное название выбранных наушников", symbol: "waveform.circle")),
        ("trailing-symbol", .init(kind: .language, title: "Язык перевода", subtitle: "RU ⇄ DE", symbol: "globe", trailingSymbol: "headphones")),
        ("volume-zero", .ownVolume(0, device: "MacBook Pro")),
        ("volume-mid", .ownVolume(0.5, device: "MacBook Pro")),
        ("volume-full", .ownVolume(1, device: "MacBook Pro"))
    ] + ActivityState.Reason.allCases.filter { $0 != .callInputOther && $0 != .outgoingFailed }.map { reason in
        let state: ActivityState.Attention = [.incomingFailed, .sharedLoopbackBlocked].contains(reason)
            ? .error(reason: reason, message: reason.message) : .needsAction(reason: reason, target: reason.target)
        return ("attention-" + reason.rawValue, SystemHUDItem.attention(state)!)
    }
    /// Transient matched-content fixtures with the literal text, icon and level of the two system
    /// references. Never part of the production list; selected only with `--hud-state reference-*`.
    static let referenceFixtures: [(String, SystemHUDItem)] = [
        ("reference-airpods", .init(kind: .connection, title: "нови нанушники joe badon", subtitle: "Подключены", symbol: "airpods",
                                    progress: 0.8, showsProgress: true)),
        ("reference-volume", .init(kind: .volume, title: "Динамики MacBook Pro", subtitle: "", symbol: "speaker", volume: 90.0 / 445.0))
    ]
    /// `--hud-backdrop-notification FILE@X,Y` / `--hud-backdrop-volume FILE@X,Y`: raw-pixel backdrop
    /// (2×) whose pixel X,Y lands on the capsule's top-left corner at the production HUD position.
    struct Backdrop { let image: CGImage; let capsuleOrigin: CGPoint }
    static func backdrop(for item: SystemHUDItem, arguments: [String] = CommandLine.arguments) -> Backdrop? {
        let flag = item.volume == nil ? "--hud-backdrop-notification" : "--hud-backdrop-volume"
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count,
              let at = arguments[index + 1].range(of: "@", options: .backwards) else { return nil }
        let path = String(arguments[index + 1][..<at.lowerBound])
        let xy = arguments[index + 1][at.upperBound...].split(separator: ",").compactMap { Double($0) }
        guard xy.count == 2, let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let raw = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = (NSScreen.main ?? NSScreen.screens.first)?.colorSpace?.cgColorSpace,
              let context = CGContext(data: nil, width: raw.width, height: raw.height, bitsPerComponent: 8, bytesPerRow: raw.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Re-tag the untouched pixel values with the display colour space: the compositor shows them as captured.
        context.draw(raw, in: CGRect(x: 0, y: 0, width: raw.width, height: raw.height))
        guard let data = context.data.map({ Data(bytes: $0, count: raw.width * 4 * raw.height) }),
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: raw.width, height: raw.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: raw.width * 4,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return Backdrop(image: image, capsuleOrigin: CGPoint(x: xy[0], y: xy[1]))
    }
    static func capture(_ arguments: [String]) async -> Int32 {
        await Task.detached { () -> Int32 in
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = arguments
            do { try process.run(); process.waitUntilExit(); return process.terminationStatus } catch { return -1 }
        }.value
    }
    /// Background-only and full WindowServer composite of the same screen region (no window-only shortcut).
    static func captureOverBackdrop(_ backdrop: Backdrop, panel: NSWindow, view: SystemHUDView, name: String, directory: URL) async throws -> [String: Any] {
        let capsule = view.capsule.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
        let size = NSSize(width: CGFloat(backdrop.image.width) / 2, height: CGFloat(backdrop.image.height) / 2)
        let exact = NSPoint(x: capsule.minX - backdrop.capsuleOrigin.x / 2, y: capsule.maxY + backdrop.capsuleOrigin.y / 2 - size.height)
        let frame = NSRect(x: floor(exact.x), y: floor(exact.y), width: size.width + 1, height: size.height + 1)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.hasShadow = false; window.isOpaque = true; window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false; window.level = NSWindow.Level(rawValue: panel.level.rawValue - 1)
        window.colorSpace = NSScreen.main?.colorSpace
        let host = NSView(frame: NSRect(origin: .zero, size: frame.size)); host.wantsLayer = true
        host.layer?.backgroundColor = .black
        let layer = CALayer(); layer.contents = backdrop.image; layer.contentsScale = 2; layer.magnificationFilter = .nearest
        layer.frame = CGRect(x: exact.x - frame.minX, y: exact.y - frame.minY, width: size.width, height: size.height)
        host.layer?.addSublayer(layer); window.contentView = host
        defer { window.close() }
        let top = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        let region = "-R\(Int(frame.minX)),\(Int(top - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
        // SystemHUD's timer re-orders hidden panels, so hide by alpha for the background-only frame.
        panel.alphaValue = 0; window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(500))
        guard await capture(["-x", region, directory.appendingPathComponent(name + "-background.png").path]) == 0 else { throw CallError("Background capture failed: " + name) }
        panel.alphaValue = 1
        try await Task.sleep(for: .milliseconds(1200))
        guard await capture(["-x", region, directory.appendingPathComponent(name + "-composite.png").path]) == 0 else { throw CallError("Composite capture failed: " + name) }
        // Pixel position (2×, top-left origin) of the capsule's top-left inside both region captures.
        return ["state": name, "region": region, "backdropPx": [backdrop.image.width, backdrop.image.height],
                "capsuleInCapturePx": [(capsule.minX - frame.minX) * 2, (frame.maxY - capsule.maxY) * 2],
                "backdropOffsetPx": [(exact.x - frame.minX) * 2, (frame.maxY - (exact.y + size.height)) * 2],
                "capsuleScreen": ["x": capsule.minX, "y": capsule.minY, "width": capsule.width, "height": capsule.height]]
    }
    static func run(directory: URL, state: String? = nil, hold: TimeInterval = 0) async -> Int32 {
        let hud = SystemHUD()
        defer { hud.close() }
        var checks: [String] = []
        var images: [String] = []
        var windows: [[String: Any]] = []
        var composites: [[String: Any]] = []
        var failure: String?
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard NativeUISmoke.hasWindowServer else { throw CallError(NativeUISmoke.unavailable) }
            _ = NSApplication.shared; NSApp.setActivationPolicy(.accessory)
            if let manifest = Bundle.main.url(forResource: "BuildInputs", withExtension: "sha256") {
                try Data(contentsOf: manifest).write(to: directory.appendingPathComponent("BuildInputs.sha256"))
            }
            let selected = state.map { wanted in (fixtures + referenceFixtures).filter { $0.0 == wanted } } ?? fixtures
            guard !selected.isEmpty else { throw CallError("Unknown fixture state") }
            let previousApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
            for (name, value) in selected {
                hud.close()
                var fixture = value; fixture.persistent = true
                var pressed = 0
                hud.show(fixture, action: { pressed += 1 })
                try await Task.sleep(for: .milliseconds(450))
                guard let panel = hud.visibleWindows.first, panel.isVisible,
                      let view = panel.contentView as? SystemHUDView else { throw CallError("Visible HUD panel missing") }
                guard !panel.canBecomeKey && !panel.canBecomeMain && panel.styleMask.contains(.nonactivatingPanel)
                    && panel.collectionBehavior.contains(.fullScreenAuxiliary) else { throw CallError("HUD panel activation/space policy differs") }
                let placement = SystemHUDPlacement(screen: NSScreen.main ?? NSScreen.screens.first)
                let capsuleCenterX = panel.frame.minX + view.capsule.midX
                guard abs(capsuleCenterX - placement.centerX) <= 0.5,
                      abs(panel.frame.maxY - placement.top) <= 0.5 else { throw CallError("HUD is not centred below notch: " + name) }
                let expected = value.volume == nil ? NSSize(width: 272.5, height: 52) : NSSize(width: 292, height: 64)
                guard view.capsule.size == expected && panel.frame.size == view.bounds.size else {
                    throw CallError("System reference capsule geometry differs: panel \(panel.frame.size), view \(view.bounds.size), capsule \(view.capsule.size), expected \(expected)")
                }
                guard view.hitTest(NSPoint(x: 2, y: 2)) == nil,
                      view.accessibilityPerformPress(), pressed == 1 else { throw CallError("Capsule hit/action test failed") }
                if value.button != nil {
                    // Exercise native mouse delivery at both the copy and the chevron. Both
                    // affordances must invoke the same capsule action without moving focus.
                    for point in [NSPoint(x: view.contentLayout.title.midX, y: view.contentLayout.title.midY),
                                  NSPoint(x: view.contentLayout.button.midX, y: view.contentLayout.button.midY)] {
                        guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(point, to: nil),
                                                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: panel.windowNumber, context: nil,
                                                            eventNumber: 0, clickCount: 1, pressure: 1) else {
                            throw CallError("Cannot create native capsule click")
                        }
                        view.mouseDown(with: event)
                    }
                    guard pressed == 3 else { throw CallError("Copy and chevron do not invoke the capsule action: " + name) }
                    checks.append(name + ": copy and chevron invoke the same capsule action")
                }
                if let details = value.accessibilityDetails, view.accessibilityHelp() != details { throw CallError("Complete attention help differs") }
                if name != "long-text" {
                    let layout = view.contentLayout
                    guard layout.titleFits && layout.subtitleFits else { throw CallError("Important production copy truncates: " + name) }
                }
                guard view.shapeContains(NSPoint(x: view.capsule.midX, y: view.capsule.midY)),
                      !view.shapeContains(NSPoint(x: view.capsule.minX + 1, y: view.capsule.minY + 1)) else { throw CallError("Drawn outline hit mask differs: " + name) }
                hud.show(fixture)
                guard hud.visibleWindows.count == 1, hud.visibleWindows.first === panel else { throw CallError("Repeated event replaced panel") }
                let file = directory.appendingPathComponent(name + ".png")
                // Window-only capture is diagnostic; `*-composite.png` is the real compositor result.
                let result = await capture(["-x", "-o", "-l", String(panel.windowNumber), file.path])
                guard result == 0, let image = NSImage(contentsOf: file), image.size.width > 100 else { throw CallError("WindowServer screenshot unavailable for " + name) }
                images.append(file.lastPathComponent)
                func rect(_ value: NSRect) -> [String: CGFloat] { ["x": value.minX, "y": value.minY, "width": value.width, "height": value.height] }
                windows.append(["state": name, "windowNumber": panel.windowNumber, "visible": panel.isVisible,
                                "x": panel.frame.minX, "y": panel.frame.minY, "width": panel.frame.width, "height": panel.frame.height,
                                "backingScale": panel.backingScaleFactor, "capsule": rect(view.capsule),
                                "title": rect(view.contentLayout.title), "subtitle": rect(view.contentLayout.subtitle),
                                "titleText": value.title, "subtitleText": value.subtitle,
                                "accessibilityLabel": view.accessibilityLabel() ?? "", "accessibilityHelp": view.accessibilityHelp() ?? "",
                                "titleFits": view.contentLayout.titleFits, "subtitleFits": view.contentLayout.subtitleFits,
                                "icon": rect(view.contentLayout.icon), "button": rect(view.contentLayout.button),
                                "progress": rect(view.contentLayout.progress), "trailing": rect(view.contentLayout.trailing),
                                "profile": value.volume == nil ? "notification" : "volume", "cornerRadius": view.profile.cornerRadius])
                if let backdrop = backdrop(for: value) {
                    composites.append(try await captureOverBackdrop(backdrop, panel: panel, view: view, name: name, directory: directory))
                }
                checks.append(name + ": top-centre below notch; system reference dimensions; drawn outline is the hit mask; visible nonactivating NSPanel; same-type update preserves window; capsule action works")
                if hold > 0 { try await Task.sleep(for: .seconds(min(600, hold))) }
            }
            if state == nil {
                hud.close()
                for item in [fixtures[0].1, .ownVolume(0.5, device: "MacBook Pro"), fixtures[2].1] { var item = item; item.persistent = true; hud.show(item) }
                try await Task.sleep(for: .milliseconds(450))
                guard hud.visibleWindows.count == 3 else { throw CallError("Expected three stacked HUDs") }
                let frames = hud.visibleWindows.map(\.frame)
                guard frames[0].minY > frames[1].maxY && frames[1].minY > frames[2].maxY else { throw CallError("HUD frames overlap") }
                let centers = hud.visibleWindows.compactMap { panel -> CGFloat? in
                    (panel.contentView as? SystemHUDView).map { panel.frame.minX + $0.capsule.midX }
                }
                guard centers.count == 3, centers.allSatisfy({ abs($0 - centers[0]) <= 0.5 }) else { throw CallError("Mixed HUD sizes lose notch-centre alignment: centres \(centers), frames \(frames)") }
                checks.append("three mixed-size capsules stack without overlap on the notch centre")
                try await checkMotion(hud: hud, directory: directory, checks: &checks)
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == previousApp else { throw CallError("Fixture stole foreground application") }
            checks.append("foreground application unchanged")
        } catch { failure = error.localizedDescription }
        let report: [String: Any] = ["status": failure == nil ? "passed" : "failed", "synthetic": true,
                                     "pid": ProcessInfo.processInfo.processIdentifier, "checks": checks, "images": images,
                                     "windows": windows, "composites": composites, "error": (failure as Any?) ?? NSNull(), "noCaptureOrNetwork": true]
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("hud-smoke.json"))
        if let failure { FileHandle.standardError.write(Data((failure + "\n").utf8)) }
        return failure == nil ? 0 : 1
    }

    static func checkMotion(hud: SystemHUD, directory: URL, checks: inout [String]) async throws {
        hud.close()
        let item = SystemHUDItem(kind: .confirmation, title: "Уведомления по центру", subtitle: "Появляются из notch", persistent: true)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let placement = SystemHUDPlacement(screen: NSScreen.main ?? NSScreen.screens.first)
        hud.show(item)
        guard let panel = hud.visibleWindows.first else { throw CallError("Motion probe panel missing") }
        let initial = panel.frame
        guard panel.ignoresMouseEvents else { throw CallError("Entering HUD intercepts clicks") }
        try await Task.sleep(for: .milliseconds(90))
        let entering = panel.frame
        try await Task.sleep(for: .milliseconds(360))
        let settled = panel.frame
        guard abs(settled.maxY - placement.top) <= 0.5, panel.alphaValue > 0.99 else { throw CallError("HUD did not settle below notch") }
        if !reduce {
            guard initial.minY >= placement.screen.maxY, entering.minY > settled.minY,
                  entering.minX == settled.minX else { throw CallError("HUD does not slide vertically out of notch") }
        }
        let file = directory.appendingPathComponent("notch-settled.png")
        guard await capture(["-x", "-o", "-l", String(panel.windowNumber), file.path]) == 0 else { throw CallError("Notch capture failed") }
        // Updating an existing kind must keep its window and not replay the entrance.
        hud.show(item)
        guard hud.visibleWindows.first === panel, panel.frame == settled, panel.alphaValue > 0.99 else { throw CallError("Repeated HUD restarts entrance") }
        hud.dismiss(.confirmation)
        try await Task.sleep(for: .milliseconds(70))
        let exiting = panel.frame
        if !reduce {
            guard exiting.minY > settled.minY else { throw CallError("HUD does not withdraw toward notch") }
        }
        // A repeated event during withdrawal must revive the same panel safely.
        hud.show(item)
        try await Task.sleep(for: .milliseconds(450))
        guard hud.visibleWindows.first === panel, panel.isVisible, panel.alphaValue > 0.99,
              abs(panel.frame.maxY - placement.top) <= 0.5 else { throw CallError("HUD lost during exit/re-entry race") }
        hud.dismiss(.confirmation)
        try await Task.sleep(for: .milliseconds(300))
        guard !panel.isVisible && hud.visibleWindows.isEmpty else { throw CallError("Dismissed HUD remains visible") }
        func rect(_ r: NSRect) -> [CGFloat] { [r.minX, r.minY, r.width, r.height] }
        let report: [String: Any] = ["reduceMotion": reduce, "initial": rect(initial), "entering": rect(entering),
                                   "settled": rect(settled), "exiting": rect(exiting), "safeTop": placement.top,
                                   "centerX": placement.centerX, "screen": rect(placement.screen)]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("notch-motion.json"))
        checks.append((reduce ? "native Reduce Motion fade" : "native slide from notch and withdrawal")
                      + "; updates do not replay entrance; exit/re-entry reuses panel; dismissed window closes")
    }
}

/// Isolated synthetic Interpreter, production orb renderer/input surface and HUD.
/// CGEvent scrolls go through WindowServer; the underlay proves pass-through.
@MainActor extension HUDUISmoke {
    static func runVolume(directory: URL) async -> Int32 {
        var checks: [String] = [], images: [String] = []
        var failure: String?
        let hud = SystemHUD(), input = CompactEdgeInputSurface()
        var ownedPanels: [NSWindow] = []
        let originalPointer = NSEvent.mouseLocation
        let originalApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        defer {
            input.finishAndHide(); ownedPanels.forEach { $0.close() }; hud.close()
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: originalPointer.x, y: top - originalPointer.y))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            guard CGPreflightPostEventAccess() else { throw CallError("Synthetic native scroll requires existing event-post access; no permission prompt requested") }
            NSApp.setActivationPolicy(.accessory)
            let suite = "local.voicelab.volume-qa." + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: suite) else { throw CallError("Synthetic defaults unavailable") }
            defer { defaults.removePersistentDomain(forName: suite) }
            let vm = Interpreter(notebookReview: NotebookReview(archive: directory.appendingPathComponent("synthetic-review.json")), defaults: defaults)
            vm.devices = [Device(id: 42, uid: "synthetic-output", name: "Synthetic Headphones", input: 0, output: 2, transport: 0)]
            vm.speakerUID = "synthetic-output"; vm.ownTranslationVolume = 0.30
            let surface = OrbSurface(defaults: defaults)
            let navigation = StudioInterfaceState(), shortcuts = ShortcutConfiguration(defaults: defaults)
            let panel = PassivePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
            panel.hasShadow = false; panel.hidesOnDeactivate = false; panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            panel.ignoresMouseEvents = true
            ownedPanels.append(panel)
            let host = NSHostingView(rootView: StudioRemote(vm: vm, navigation: navigation, shortcuts: shortcuts,
                surface: surface, toggleExpansion: {}, transport: {}, settings: { _ in }, endSession: {}))
            panel.contentView = host
            let underlay = PassivePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            underlay.isReleasedWhenClosed = false; underlay.isOpaque = true
            underlay.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1); underlay.level = .floating
            underlay.hidesOnDeactivate = false; underlay.hasShadow = false
            ownedPanels.append(underlay)
            var underlayScrolls = 0
            underlay.onScroll = { _ in underlayScrolls += 1; return true }
            let bounds = screen.visibleFrame
            let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
            func sendScroll(at point: CGPoint, delta: Int32) async throws {
                let quartz = CGPoint(x: point.x, y: top - point.y)
                guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: quartz, mouseButton: .left),
                      let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else { throw CallError("Cannot construct synthetic scroll") }
                move.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(100))
                wheel.location = quartz; wheel.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(180))
            }
            func screenshot(_ name: String, _ window: NSWindow) async throws {
                let file = directory.appendingPathComponent(name + ".png"), number = window.windowNumber
                let status = await Task.detached { () -> Int32 in
                    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    process.arguments = ["-x", "-o", "-l", String(number), file.path]
                    do { try process.run(); process.waitUntilExit(); return process.terminationStatus } catch { return -1 }
                }.value
                guard status == 0, NSImage(contentsOf: file) != nil else { throw CallError("WindowServer screenshot failed: " + name) }
                images.append(file.lastPathComponent)
            }
            for side in [OrbEdge.left, .right] {
                input.hide()
                let hub = CGPoint(x: side.wall(in: bounds), y: bounds.midY)
                surface.edgePose = OrbEdgePose(side: side); surface.expanded = false
                surface.extendsRight = side == .left; surface.extendsUp = false
                let placement = surface.arrange(at: hub, in: bounds)
                let frame = CGRect(x: side == .left ? bounds.minX : bounds.maxX - 180, y: hub.y - 100, width: 180, height: 200)
                surface.placement = placement; surface.panelFrame = frame
                panel.setFrame(frame, display: true); host.frame = CGRect(origin: .zero, size: frame.size)
                underlay.setFrame(frame, display: true); underlay.orderFrontRegardless(); panel.orderFrontRegardless()
                let path = OrbHubHitRegion.clickPath(at: placement.visibleHub(radial: false), pose: surface.edgePose, radial: false, peek: false)
                var gesture = OrbVolumeScroll()
                input.onScroll = { event in
                    let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
                    let steps = gesture.handle(event, point: point, path: path, visible: panel.isVisible)
                    if steps != 0 { OwnVolumeAction.step(steps, vm: vm, hud: hud) }
                }
                input.show(path: path, clipping: frame, level: panel.level)
                try await Task.sleep(for: .milliseconds(300))
                let inside = CGPoint(x: hub.x + side.inward * 5.5, y: hub.y)
                let outside = CGPoint(x: hub.x + side.inward * 70, y: hub.y)
                vm.ownTranslationVolume = 0.30
                try await sendScroll(at: inside, delta: 1)
                guard vm.ownTranslationVolume == 0.35 else { throw CallError(side.rawValue + " native volume-up was not delivered") }
                try await sendScroll(at: inside, delta: -1)
                guard vm.ownTranslationVolume == 0.30 else { throw CallError(side.rawValue + " native volume-down was not delivered") }
                let prior = underlayScrolls
                try await sendScroll(at: outside, delta: 1)
                guard vm.ownTranslationVolume == 0.30, underlayScrolls > prior else { throw CallError(side.rawValue + " transparent region did not pass scroll to underlay") }
                try await screenshot(side.rawValue + "-orb", panel)
                panel.orderOut(nil); input.hide()
                let hiddenPrior = underlayScrolls
                try await sendScroll(at: inside, delta: 1)
                guard vm.ownTranslationVolume == 0.30, !input.isActive, underlayScrolls > hiddenPrior else { throw CallError(side.rawValue + " hidden orb retained scroll area") }
                checks.append(side.rawValue + ": WindowServer scroll +5/-5; transparent region and hidden orb deliver to underlay")
            }
            underlay.orderOut(nil)
            for (name, level) in [("volume-zero", 0.0), ("volume-mid", 0.5), ("volume-full", 1.0)] {
                hud.showVolume(level, device: vm.monitorDevice!.name)
                try await Task.sleep(for: .milliseconds(150))
                guard let window = hud.visibleWindows.first, let view = window.contentView as? SystemHUDView,
                      view.accessibilityValue() as? String == "\(Int(level * 100))%" else { throw CallError("Volume HUD accessibility value missing") }
                try await screenshot(name, window)
            }
            checks.append("visible production HUD zero/mid/full; actual fixture device; numeric value only in accessibility")
            let bridge = SystemHUDSessionBridge(vm: vm, hud: hud)
            let unavailable = ActivityState(.init(active: true, monitorUnavailable: true)).attention
            bridge.consume(.attentionChanged(unavailable))
            bridge.consume(.volumeChanged(value: 0.5, device: "Synthetic Headphones"))
            guard !hud.store.entries.contains(where: { $0.item.kind == .volume }),
                  hud.store.entries.contains(where: { $0.item.kind == .alert && $0.item.persistent }) else {
                throw CallError("Unavailable monitor was represented as volume instead of attention")
            }
            if let window = hud.visibleWindows.first { try await screenshot("monitor-attention", window) }
            checks.append("monitor-unavailable dismisses volume and keeps the existing persistent attention alert")
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == originalApp else { throw CallError("Native volume fixture stole foreground") }
            checks.append("foreground unchanged; no global hotkeys registered; no audio devices or network started")
            if let manifest = Bundle.main.url(forResource: "BuildInputs", withExtension: "sha256") {
                try Data(contentsOf: manifest).write(to: directory.appendingPathComponent("BuildInputs.sha256"))
            }
        } catch { failure = error.localizedDescription }
        let report: [String: Any] = ["status": failure == nil ? "passed" : "failed", "synthetic": true,
            "pid": ProcessInfo.processInfo.processIdentifier, "checks": checks, "images": images,
            "error": (failure as Any?) ?? NSNull(), "noAudioOrNetwork": true]
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("volume-smoke.json"))
        if let failure { FileHandle.standardError.write(Data((failure + "\n").utf8)) }
        return failure == nil ? 0 : 1
    }
}
