import AppKit

/// Production layout and material against a changing native backdrop. Separate
/// defaults/process, no devices, audio capture, provider calls or user sessions.
@MainActor enum OrbStabilityUISmoke {
    private struct Report: Encodable {
        var status = "running"
        var checks: [String] = []
        var failures: [String] = []
        var canvasChanges: [String: Int] = [:]
        var releaseCanvasChanges: [String: Int] = [:]
        var releaseHubDrift: [String: Double] = [:]
        var backdropLuminance: [String: Double] = [:]
        var queuedDragError: Double = 0
    }
    private static func pause(_ milliseconds: Int = 100) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }
    private static func capture(_ rect: CGRect, to file: URL) async throws -> Double {
        let top = NSScreen.screens.first!.frame.maxY
        let region = "\(Int(rect.minX)),\(Int(top - rect.maxY)),\(Int(rect.width)),\(Int(rect.height))"
        try await Task.detached {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-R", region, file.path]
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw CallError("Native screenshot failed") }
        }.value
        guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: file)) else { throw CallError("Screenshot unreadable") }
        var light = 0.0, count = 0.0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) {
                    light += Double(c.redComponent * 0.2126 + c.greenComponent * 0.7152 + c.blueComponent * 0.0722)
                    count += 1
                }
            }
        }
        return light / max(1, count)
    }

    /// Compare the real compositor across keyboard focus and an attached page.
    /// A snapshot renderer cannot reproduce the inactive-window glass variant.
    static func glassAppearance(directory: URL) async -> Int32 {
        var report = Report()
        func check(_ passed: Bool, _ label: String) {
            if passed { report.checks.append(label) } else { report.failures.append(label) }
        }
        let originalPointer = NSEvent.mouseLocation
        let frontmost = NSWorkspace.shared.frontmostApplication
        var controls: HiddenOrbUISmoke.Controls?
        var backdrop: NSWindow?
        var keyboard: NSWindow?
        defer {
            controls?.cleanup(); keyboard?.close(); backdrop?.close()
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: originalPointer.x, y: top - originalPointer.y))
            frontmost?.activate(options: [])
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            let bounds = screen.visibleFrame
            let suite = "local.voicelab.glass-qa." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(NSStringFromPoint(CGPoint(x: bounds.minX + 360, y: bounds.maxY - 260)), forKey: "studio.panel.topRight")
            let vm = Interpreter(notebookReview: NotebookReview(archive: directory.appendingPathComponent("empty.json")), defaults: defaults)
            vm.active = true
            let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let fixture = application.hiddenOrbFixture(); controls = fixture
            let background = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            background.isReleasedWhenClosed = false; background.ignoresMouseEvents = true
            background.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            background.backgroundColor = NSColor(white: 0.09, alpha: 1)
            background.orderFrontRegardless(); backdrop = background
            let input = NSWindow(contentRect: CGRect(x: bounds.minX + 20, y: bounds.minY + 20, width: 180, height: 60),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            input.isReleasedWhenClosed = false; keyboard = input
            NSApp.activate(ignoringOtherApps: true); input.makeKeyAndOrderFront(nil)
            let top = NSScreen.screens.first!.frame.maxY
            func pointer(_ point: CGPoint) {
                CGWarpMouseCursorPosition(CGPoint(x: point.x, y: top - point.y))
            }
            let away = CGPoint(x: bounds.minX + 4, y: bounds.maxY - 4)
            pointer(away); fixture.show(); fixture.surface.captions = false
            await pause(600)
            guard let window = fixture.remote() else { throw CallError("Orb window missing") }
            check(!window.canBecomeKey && !window.isKeyWindow && NSApp.keyWindow === input,
                  "compact Orbiz leaves keyboard focus in the other window")
            if let p = fixture.surface.placement {
                _ = try await capture(StickyOrbGeometry.orbFrame(at: p.hub).insetBy(dx: -12, dy: -12),
                                      to: directory.appendingPathComponent("compact.png"))
            }
            fixture.surface.expanded = true; fixture.layout(); await pause(600)
            func shot(_ name: String) async throws -> Double {
                guard let p = fixture.surface.placement else { throw CallError("Wheel layout missing") }
                let hub = p.visibleHub(radial: true)
                // Inside the settings sector, away from the gear, dividers and rim.
                let sample = CGRect(x: hub.x - 58, y: hub.y + 2, width: 5, height: 5)
                let value = try await capture(sample, to: directory.appendingPathComponent(name + "-sample.png"))
                report.backdropLuminance[name] = value
                _ = try await capture(p.bounds.insetBy(dx: -12, dy: -12).intersection(bounds),
                                      to: directory.appendingPathComponent(name + ".png"))
                return value
            }
            let resting = try await shot("wheel")
            fixture.settings(.records, nil); await pause(700)
            check(window.isKeyWindow && NSApp.keyWindow === window, "settings can receive real keyboard focus")
            let settings = try await shot("settings-key")
            check(abs(resting - settings) < 0.015, "wheel and open settings use the same glass tone")
            input.makeKeyAndOrderFront(nil); await pause(600)
            let inactive = try await shot("settings-inactive")
            check(!window.isKeyWindow && NSApp.keyWindow === input && abs(settings - inactive) < 0.008,
                  "losing real keyboard focus keeps the glass unchanged")
            guard let gear = fixture.surface.placement?.symbols[.settings] else { throw CallError("Gear missing") }
            pointer(gear); await pause(450)
            let hovered = try await shot("settings-hover")
            check(fixture.surface.hoverSelection.pointer == .settings && hovered > inactive + 0.025,
                  "the gear responds to the physical pointer beside an open page")
            pointer(away); await pause(450)
            let released = try await shot("settings-released")
            check(fixture.surface.hoverSelection.pointer == nil && abs(released - inactive) < 0.008,
                  "the open page does not retain the gear highlight after pointer exit")
            fixture.surface.setCaptions(true); fixture.layout(); await pause(900)
            let captions = try await shot("settings-captions")
            check(abs(captions - inactive) < 0.015, "attached captions preserve the wheel glass tone")
            fixture.surface.drawer = nil; fixture.layout(); await pause(700)
            _ = try await shot("wheel-captions")
            check(!window.canBecomeKey && !window.isKeyWindow, "wheel and captions remain passive after closing settings")
            fixture.setHidden(true); await pause(800)
            guard let caption = fixture.panels.panel(.captions), caption.isVisible,
                  let tile = fixture.panels.hitZones(.captions).max(by: { $0.width < $1.width }) else {
                throw CallError("Independent captions missing")
            }
            func captionShot(_ name: String) async throws -> Double {
                let sample = CGRect(x: caption.frame.minX + tile.minX + 6,
                                    y: caption.frame.maxY - tile.midY, width: 4, height: 4)
                let value = try await capture(sample, to: directory.appendingPathComponent(name + "-sample.png"))
                report.backdropLuminance[name] = value
                _ = try await capture(caption.frame.insetBy(dx: -12, dy: -12).intersection(bounds),
                                      to: directory.appendingPathComponent(name + ".png"))
                return value
            }
            let standalone = try await captionShot("independent-captions")
            fixture.settings(.records, nil); await pause(800)
            let besideSettings = try await captionShot("independent-captions-settings")
            check(!caption.canBecomeKey && !caption.isKeyWindow && fixture.panels.panel(.controls)?.isKeyWindow == true,
                  "independent captions stay passive beside editable settings")
            check(abs(standalone - besideSettings) < 0.008, "independent captions keep the same glass when settings gain focus")
            report.status = report.failures.isEmpty ? "passed" : "failed"
        } catch { report.status = "failed"; report.failures.append(error.localizedDescription) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(report).write(to: directory.appendingPathComponent("orb-glass-smoke.json"), options: .atomic)
        print("Orb glass smoke: \(report.status); \(report.checks.count) checks, \(report.failures.count) failures")
        return report.status == "passed" ? 0 : 1
    }

    static func run(directory: URL) async -> Int32 {
        var report = Report()
        func check(_ passed: Bool, _ label: String) {
            if passed { report.checks.append(label) } else { report.failures.append(label) }
        }
        var controls: HiddenOrbUISmoke.Controls?
        var backdrop: NSWindow?
        let originalPointer = NSEvent.mouseLocation
        defer {
            controls?.cleanup(); backdrop?.close()
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: originalPointer.x, y: top - originalPointer.y))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard NativeUISmoke.hasWindowServer, let screen = NSScreen.main else { throw CallError(NativeUISmoke.unavailable) }
            NSApp.setActivationPolicy(.accessory)
            let bounds = screen.visibleFrame
            let suite = "local.voicelab.stability-qa." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(NSStringFromPoint(CGPoint(x: bounds.midX + 22, y: bounds.midY + 22)), forKey: "studio.panel.topRight")
            let vm = Interpreter(notebookReview: NotebookReview(archive: directory.appendingPathComponent("empty.json")), defaults: defaults)
            vm.active = true
            let application = StudioApplication(vm: vm, defaults: defaults, presentationFixture: true)
            let fixture = application.hiddenOrbFixture(); controls = fixture
            let background = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            background.isReleasedWhenClosed = false
            background.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            background.ignoresMouseEvents = true; background.backgroundColor = .black
            background.orderFrontRegardless(); backdrop = background
            fixture.show(); fixture.surface.captions = false

            for radial in [false, true] {
                fixture.surface.expanded = radial; fixture.surface.drawer = nil; fixture.layout(); await pause(400)
                guard let window = fixture.remote(), let placement = fixture.surface.placement else { throw CallError("Orb window missing") }
                let origin = placement.visibleHub(radial: radial)
                // Fast reversals, both walls and release from partial adhesion.
                let xs = stride(from: bounds.midX, through: bounds.maxX, by: 20).map { $0 }
                    + [bounds.maxX, bounds.maxX - 8, bounds.maxX - 50]
                    + stride(from: bounds.maxX - 50, through: bounds.minX, by: -30).map { $0 }
                    + [bounds.minX, bounds.minX + 8, bounds.minX + 50, bounds.midX]
                var canvas: CGRect?, changes = 0, synchronized = true
                for x in xs {
                    fixture.move(CGPoint(x: x - origin.x, y: 0), false)
                    await pause(8)
                    if let canvas, canvas != window.frame { changes += 1 }
                    canvas = window.frame
                    synchronized = synchronized && fixture.surface.panelFrame == window.frame
                }
                let name = radial ? "wheel" : "compact"
                report.canvasChanges[name] = changes
                check(changes == 0, "\(name): drag canvas stays fixed through both display edges and reversals")
                check(synchronized, "\(name): native and SwiftUI frames agree at every drag sample")
                fixture.move(CGPoint(x: bounds.midX - origin.x, y: 0), true)
                let releasedHub = fixture.surface.placement!.visibleHub(radial: radial)
                var releaseFrame = window.frame, releaseChanges = 0, hubDrift: CGFloat = 0
                var retainedCanvas = !fixture.surface.jelly.carryingPanels || window.frame == bounds
                for _ in 0..<120 {
                    await pause(16)
                    if releaseFrame != window.frame { releaseChanges += 1 }
                    releaseFrame = window.frame
                    retainedCanvas = retainedCanvas && (!fixture.surface.jelly.carryingPanels || window.frame == bounds)
                    synchronized = synchronized && fixture.surface.panelFrame == window.frame
                    if let hub = fixture.surface.placement?.visibleHub(radial: radial) {
                        hubDrift = max(hubDrift, hypot(hub.x - releasedHub.x, hub.y - releasedHub.y))
                    }
                }
                report.releaseCanvasChanges[name] = releaseChanges
                report.releaseHubDrift[name] = Double(hubDrift)
                check(retainedCanvas && releaseChanges <= 1,
                      "\(name): release keeps the native canvas fixed until carry rests, then compacts once")
                check(synchronized && hubDrift < 0.001,
                      "\(name): the hub stays fixed and native/SwiftUI frames agree after release")
                check(!fixture.surface.jelly.carryingPanels && !fixture.surface.jelly.moving,
                      "\(name): release stops the carry display link")
                check(!fixture.surface.dragging && !fixture.surface.panelFrame.isEmpty, "\(name): release completes and restores the resting host")
            }

            // A moving window must not reinterpret queued event coordinates
            // using its newer origin. Replay that AppKit condition directly.
            let w = NSWindow(contentRect: CGRect(x: bounds.midX - 50, y: bounds.midY - 50, width: 100, height: 100),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            let button = OrbInteraction.Button(frame: CGRect(x: 0, y: 0, width: 100, height: 100)); w.contentView = button
            defer { w.close() }
            let start = CGPoint(x: w.frame.midX, y: w.frame.midY)
            let top = NSScreen.screens.first!.frame.maxY
            CGWarpMouseCursorPosition(CGPoint(x: start.x, y: top - start.y))
            let down = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 50, y: 50), modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            button.mouseDown(with: down)
            let event = NSEvent.mouseEvent(with: .leftMouseDragged, location: CGPoint(x: 70, y: 50), modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
            CGWarpMouseCursorPosition(CGPoint(x: start.x + 20, y: top - start.y))
            w.setFrameOrigin(CGPoint(x: w.frame.minX + 12, y: w.frame.minY))
            var delta = CGPoint.zero
            button.move = { value, _ in delta = value }; button.edgeOvershootEnabled = false
            button.mouseDragged(with: event)
            report.queuedDragError = Double(abs(delta.x - 20))
            check(report.queuedDragError < 0.5, "queued native drag keeps screen coordinates after its window moves")

            // Real compositor capture, with the user's glass/transparency
            // settings intact. Probe inside the lens away from glyphs/rims.
            for atEdge in [false, true] {
                guard let p = fixture.surface.placement else { throw CallError("Wheel layout missing") }
                let start = p.visibleHub(radial: true)
                let x = atEdge ? bounds.maxX : bounds.midX
                fixture.move(CGPoint(x: x - start.x, y: 0), false)
                fixture.move(CGPoint(x: x - start.x, y: 0), true); await pause(700)
                let hub = fixture.surface.placement!.visibleHub(radial: true)
                let sample = CGRect(x: hub.x - 40, y: hub.y + 8, width: 6, height: 6)
                let name = atEdge ? "right-edge" : "free"
                for light in [false, true] {
                    background.backgroundColor = light ? .white : .black
                    background.contentView?.needsDisplay = true; background.displayIfNeeded(); await pause(500)
                    let key = "\(name)-\(light ? "white" : "black")"
                    report.backdropLuminance[key] = try await capture(sample, to: directory.appendingPathComponent(key + ".png"))
                    _ = try await capture(CGRect(x: hub.x - 95, y: hub.y - 95, width: atEdge ? 95 : 190, height: 190).intersection(bounds),
                                          to: directory.appendingPathComponent(key + "-orb.png"))
                }
                let difference = report.backdropLuminance[name + "-white"]! - report.backdropLuminance[name + "-black"]!
                let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency && UserDefaults.standard.object(forKey: WidgetReduceTransparency.preferenceKey) as? Bool != false
                check(opaque || difference > 0.02, "\(name): live glass follows the background (or respects Reduce Transparency)")
            }
            report.status = report.failures.isEmpty ? "passed" : "failed"
        } catch { report.status = "failed"; report.failures.append(error.localizedDescription) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(report).write(to: directory.appendingPathComponent("orb-stability-smoke.json"), options: .atomic)
        print("Orb stability smoke: \(report.status); \(report.checks.count) checks, \(report.failures.count) failures")
        return report.status == "passed" ? 0 : 1
    }
}
