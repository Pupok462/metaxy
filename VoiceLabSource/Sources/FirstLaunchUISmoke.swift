import AppKit
import ApplicationServices
import CoreAudio
import Carbon.HIToolbox

/// A separate offline process: real birth/tour windows and production Orbiz
/// presentation handlers, isolated preferences, no Interpreter.initialize().
@MainActor enum FirstLaunchUISmoke {
    /// Fixture registration only. No Carbon hotkeys, event taps, OS input
    /// monitors or live-action callbacks are installed by this backend.
    final class LocalShortcutBackend: ShortcutRegistrationBackend {
        private(set) var installed = false
        private(set) var registrations: [UInt32:ShortcutChord] = [:]
        private(set) var installCount = 0
        private(set) var registerCount = 0
        private(set) var unregisterCount = 0

        func install(receive: @escaping (UInt32,Bool) -> Void) -> Bool {
            guard !installed else { return true }
            installed=true; installCount+=1
            return true
        }
        func register(_ chord: ShortcutChord, id: UInt32) -> Bool {
            guard installed, registrations[id] == nil, !registrations.values.contains(chord) else { return false }
            registrations[id]=chord; registerCount+=1
            return true
        }
        func unregister(_ id: UInt32) -> Bool {
            if registrations.removeValue(forKey:id) != nil { unregisterCount+=1 }
            return true
        }
        func stop() { installed=false; registrations.removeAll() }
        var evidence: [String:Any] {
            ["kind":"in-memory fixture registration","osGlobalHotkeys":false,"installed":installed,
             "installs":installCount,"registrations":registerCount,"unregistrations":unregisterCount,
             "active":registrations.count]
        }
    }
    struct Controls {
        let flow: FirstLaunchFlow
        let surface: OrbSurface
        let pages: PreferencesNavigation
        let start: () -> Void
        let remote: () -> NSWindow?
        let settings: (StudioSection) -> Void
        let attemptSettingsMenu: () -> Void
        let move: (CGPoint,Bool) -> Void
        let attemptUnrelated: () -> Void
        let cleanup: () -> Void
    }
    private static var previewOwner: StudioApplication?
    private static var previewLifecycle: PreviewLifecycle?
    private final class PreviewLifecycle: NSObject, NSApplicationDelegate {
        var cleanup: (() -> Void)?
        func applicationWillTerminate(_ notification: Notification) { cleanup?() }
    }
    @MainActor private final class MainLoopProbe {
        var intervals: [Double]=[]
        private var previous=ProcessInfo.processInfo.systemUptime
        private var timer: Timer?
        init() {
            let timer=Timer(timeInterval:1.0/60,repeats:true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now=ProcessInfo.processInfo.systemUptime
                    self.intervals.append((now-self.previous)*1000); self.previous=now
                }
            }
            self.timer=timer; RunLoop.main.add(timer,forMode:.common)
        }
        func finish() -> [String:Double] {
            timer?.invalidate(); timer=nil
            let sorted=intervals.sorted()
            guard !sorted.isEmpty else { return [:] }
            return ["samples":Double(sorted.count),"medianMs":sorted[sorted.count/2],
                    "p95Ms":sorted[min(sorted.count-1,Int(Double(sorted.count)*0.95))],"maxMs":sorted.last!]
        }
    }
    static func preview() {
        let suite="local.voicelab.qa.birth-preview.\(UUID().uuidString)", defaults=UserDefaults(suiteName:suite)!
        let vm=Interpreter(defaults:defaults), owner=StudioApplication(vm:vm,defaults:defaults,presentationFixture:true,shortcutBackend:LocalShortcutBackend())
        // Initialize fresh first-run progress before synthetic consent would
        // identify this otherwise empty profile as an existing installation.
        let ui=owner.firstLaunchFixture(), lifecycle=PreviewLifecycle()
        if ProcessInfo.processInfo.environment["METAXY_FIRST_LAUNCH_RECORDING_FIXTURE"] == "1" {
            prepareConfiguration(vm)
        }
        lifecycle.cleanup={ ui.cleanup(); defaults.removePersistentDomain(forName:suite) }
        previewOwner=owner; previewLifecycle=lifecycle; NSApp.delegate=lifecycle
        let delay=max(0,min(15,Double(ProcessInfo.processInfo.environment["METAXY_FIRST_LAUNCH_PREVIEW_DELAY"] ?? "0") ?? 0))
        if delay>0 { DispatchQueue.main.asyncAfter(deadline:.now()+delay) { ui.start() } }
        else { ui.start() }
    }
    /// Recording-only, offline data. Never initializes audio, Keychain or a
    /// provider; the resulting video demonstrates a prepared test profile.
    private static func prepareConfiguration(_ vm: Interpreter) {
        vm.key="synthetic-video-fixture"; vm.inEngine = .live; vm.outEngine = .live
        vm.devices=[
            Device(id:8101,uid:"fixture-mic",name:"Микрофон MacBook Pro",input:1,output:0,transport:kAudioDeviceTransportTypeBuiltIn),
            Device(id:8102,uid:"fixture-speaker",name:"Динамики MacBook Pro",input:0,output:2,transport:kAudioDeviceTransportTypeBuiltIn),
            Device(id:8103,uid:"fixture-virtual",name:"BlackHole 2ch",input:2,output:2,transport:kAudioDeviceTransportTypeVirtual)]
        vm.micUID="fixture-mic"; vm.speakerUID="fixture-speaker"; vm.virtualUID="fixture-virtual"
        vm.microphoneAuthorization={ .authorized }
        vm.setRecordingEnabled(false); vm.acceptAutomaticCallConsent()
    }
    private static func settle(_ ms: Int = 320) async { try? await Task.sleep(for:.milliseconds(ms)) }
    private static func waitUntil(_ milliseconds: Int = 1800, _ condition: () -> Bool) async -> Bool {
        let deadline=ProcessInfo.processInfo.systemUptime+Double(milliseconds)/1000
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { await settle(25) }
        return condition()
    }
    private struct AccessibilitySnapshot: Decodable, Sendable {
        struct Row: Decodable, Sendable { let role: String; let label: String; let value: String }
        let trusted: Bool
        let rows: [Row]
        var captureVisible: Bool { rows.contains { $0.role == kAXTextFieldRole && $0.label == "Нажми сочетание клавиш" } }
    }
    private static func accessibilitySnapshot() async throws -> AccessibilitySnapshot {
        let executable=Bundle.main.executableURL!, pid=getpid()
        return try await Task.detached {
            let process=Process(), output=Pipe()
            process.executableURL=executable
            process.arguments=["--v2-orb-ax",String(pid)]
            process.standardOutput=output
            try process.run()
            let data=output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CallError("Native AX snapshot failed") }
            return try JSONDecoder().decode(AccessibilitySnapshot.self,from:data)
        }.value
    }
    private static func waitForCapture(visible: Bool) async throws -> AccessibilitySnapshot {
        let deadline=ProcessInfo.processInfo.systemUptime+3
        var snapshot=try await accessibilitySnapshot()
        while (!snapshot.trusted || snapshot.captureVisible != visible), ProcessInfo.processInfo.systemUptime<deadline {
            await settle(100)
            snapshot=try await accessibilitySnapshot()
        }
        return snapshot
    }
    private static func waitForBinding(_ action: ShortcutAction, value: String) async throws -> AccessibilitySnapshot {
        let deadline=ProcessInfo.processInfo.systemUptime+3
        var snapshot=try await accessibilitySnapshot()
        while (!snapshot.trusted || !snapshot.rows.contains { $0.label == "Изменить: "+action.title && $0.value == value }),
              ProcessInfo.processInfo.systemUptime<deadline {
            await settle(100)
            snapshot=try await accessibilitySnapshot()
        }
        return snapshot
    }
    private static func press(_ title: String, window: NSWindow?) async -> Bool {
        guard let window else { return false }
        // SwiftUI exports virtual AX elements outside the in-process NSView
        // tree. Use the same external AX bridge as the existing native suite.
        let executable=Bundle.main.executableURL!, pid=getpid()
        let snapshot = try? await accessibilitySnapshot()
        let label = snapshot?.rows.first { $0.role == kAXButtonRole &&
            ($0.label == title || $0.label.hasPrefix(title + ",")) }?.label ?? title
        let pressed=await Task.detached {
            let process=Process(), output=Pipe()
            process.executableURL=executable
            process.arguments=["--v2-orb-ax",String(pid),label]
            process.standardOutput=output
            do {
                try process.run()
                let data=output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let result=try JSONSerialization.jsonObject(with:data) as? [String:Any]
                return process.terminationStatus == 0 && (result?["pressStatus"] as? Int) == 0
            } catch { return false }
        }.value
        if pressed { await settle(120); return true }
        var queue: [AnyObject]=[window], seen=Set<ObjectIdentifier>()
        while !queue.isEmpty {
            let item=queue.removeFirst()
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if let node=item as? NSAccessibilityProtocol {
                if node.accessibilityRole() == .button && node.isAccessibilityEnabled(),
                   node.accessibilityLabel() == title || node.accessibilityTitle() == title {
                    return node.accessibilityPerformPress()
                }
                queue.append(contentsOf:(node.accessibilityChildren() ?? []).map { $0 as AnyObject })
            }
            if let view=item as? NSView { queue.append(contentsOf:view.subviews) }
            if let window=item as? NSWindow, let view=window.contentView { queue.append(view) }
        }
        return false
    }
    private static func postMouse(_ type: CGEventType, at point: CGPoint) {
        guard let event=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left) else { return }
        // Do not inherit a synthetic shortcut's modifier state: Control-click
        // intentionally follows the product's context-menu path instead.
        event.flags=[]
        event.post(tap:.cghidEventTap)
    }
    private static func click(_ point: CGPoint) async {
        let top=NSScreen.screens.first?.frame.maxY ?? 0
        let p=CGPoint(x:point.x,y:top-point.y)
        postMouse(.mouseMoved,at:p)
        await settle(80)
        postMouse(.leftMouseDown,at:p)
        await settle(60)
        postMouse(.leftMouseUp,at:p)
        await settle(500)
    }
    private static func dragInputState(window: NSWindow?, at point: CGPoint) -> [String:Any] {
        let actual=NSEvent.mouseLocation, top=NSScreen.screens.first?.frame.maxY ?? 0
        var state: [String:Any]=[
            "pointerNS":[Double(actual.x),Double(actual.y)],"pressedButtons":NSEvent.pressedMouseButtons,
            "modifiers":NSEvent.modifierFlags.rawValue,
            "sessionFlags":CGEventSource.flagsState(.combinedSessionState).rawValue,
            "hidFlags":CGEventSource.flagsState(.hidSystemState).rawValue]
        if let window {
            state["window"]=window.windowNumber; state["ignoresMouseEvents"]=window.ignoresMouseEvents
            state["visible"]=window.isVisible
            if let host=window.contentView {
                let local=window.convertPoint(fromScreen:point)
                let parentPoint=host.superview?.convert(local,from:nil) ?? local
                state["hitView"]=host.hitTest(parentPoint).map { String(describing:type(of:$0)) } ?? "nil"
            }
        }
        let cgPoint=CGPoint(x:actual.x,y:top-actual.y)
        let windows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
        // Window identifiers only; no unrelated app titles or user content.
        state["windowsAtPointer"]=Array(windows.compactMap { row -> [String:Any]? in
            guard let bounds=row[kCGWindowBounds as String] as? [String:Any],
                  let frame=CGRect(dictionaryRepresentation:bounds as CFDictionary),frame.contains(cgPoint) else { return nil }
            return ["window":row[kCGWindowNumber as String] ?? -1,"pid":row[kCGWindowOwnerPID as String] ?? -1,
                    "layer":row[kCGWindowLayer as String] ?? -1]
        }.prefix(5))
        return state
    }
    private static func drag(from: CGPoint, to: CGPoint, window: NSWindow?) async -> [String:Any] {
        let top=NSScreen.screens.first?.frame.maxY ?? 0
        func screen(_ p: CGPoint) -> CGPoint { CGPoint(x:p.x,y:top-p.y) }
        var received: [String:Int]=[:], receivedDownFlags: [UInt]=[]
        let monitor=NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.leftMouseDragged,.leftMouseUp]) { event in
            MainActor.assumeIsolated {
                if event.window === window {
                    received[String(describing:event.type),default:0]+=1
                    if event.type == .leftMouseDown { receivedDownFlags.append(event.modifierFlags.rawValue) }
                }
            }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        var diagnostics: [String:Any]=["from":[Double(from.x),Double(from.y)],"to":[Double(to.x),Double(to.y)],
                                       "postedMouseFlags":0,"before":dragInputState(window:window,at:from)]
        postMouse(.mouseMoved,at:screen(from))
        await settle(100)
        diagnostics["beforeDown"]=dragInputState(window:window,at:from)
        postMouse(.leftMouseDown,at:screen(from))
        await settle(100)
        diagnostics["afterDown"]=dragInputState(window:window,at:from)
        for i in 1...24 {
            let t=CGFloat(i)/24, p=CGPoint(x:from.x+(to.x-from.x)*t,y:from.y+(to.y-from.y)*t)
            postMouse(.leftMouseDragged,at:screen(p))
            await settle(16)
        }
        postMouse(.leftMouseUp,at:screen(to))
        await settle(500)
        diagnostics["after"]=dragInputState(window:window,at:to)
        diagnostics["receivedEvents"]=received; diagnostics["receivedDownFlags"]=receivedDownFlags
        return diagnostics
    }
    static func run(directory: URL) async -> Int32 {
        var checks: [String]=[], frames: [String:[Double]]=[:], metrics: [String:Any]=[:]
        func check(_ passed: Bool, _ text: String) throws {
            guard passed else { throw CallError(text) }
            checks.append(text); print("PASS: first launch UI: "+text)
        }
        let suite="local.voicelab.qa.birth.\(UUID().uuidString)", defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        var cleanup: (() -> Void)?
        defer { cleanup?() }
        let pointer=NSEvent.mouseLocation, screenTop=NSScreen.screens.first?.frame.maxY ?? 0
        defer { CGWarpMouseCursorPosition(CGPoint(x:pointer.x,y:screenTop-pointer.y)) }
        do {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            guard NativeUISmoke.hasWindowServer else { throw CallError(NativeUISmoke.unavailable) }
            let vm=Interpreter(defaults:defaults)
            let shortcutBackend=LocalShortcutBackend()
            let owner=StudioApplication(vm:vm,defaults:defaults,presentationFixture:true,shortcutBackend:shortcutBackend)
            let ui=owner.firstLaunchFixture(); cleanup=ui.cleanup
            try check(shortcutBackend.installed && shortcutBackend.installCount == 1 && !shortcutBackend.registrations.isEmpty,
                      "fixture shortcuts register only in the isolated in-memory backend")
            metrics["shortcutBackend"]=shortcutBackend.evidence
            func readableCoach() async -> Bool {
                // Model changes coalesce onto the next main-loop turn. Let
                // that turn invalidate the old pose before checking readiness.
                await settle(80)
                return await waitUntil(4200) { !ui.flow.transitioning && ui.surface.firstLaunchMotion.pose.interactive }
            }
            func capture(_ name: String, _ window: NSWindow?) throws {
                guard let window else { throw CallError("Missing window "+name) }
                let process=Process(); process.executableURL=URL(fileURLWithPath:"/usr/sbin/screencapture")
                let file=directory.appendingPathComponent(name+".png")
                process.arguments=["-x","-o","-l",String(window.windowNumber),file.path]
                try process.run(); process.waitUntilExit()
                try check(process.terminationStatus == 0 && NSImage(contentsOf:file) != nil,"native pixels "+name)
                frames[name]=[window.frame.minX,window.frame.minY,window.frame.width,window.frame.height].map(Double.init)
            }
            let initialMode=vm.firstLaunchConfiguration.mode
            let initialSubtitles=vm.subtitlesEnabled, initialDuplex=vm.duplex
            var anchors=[[String:Any]]()
            func connected(_ step: FirstLaunchStep) async throws {
                try check(await readableCoach() && ui.flow.progress.step == step,"readable native coach for "+step.rawValue)
                guard let placement=ui.surface.placement, let coach=ui.surface.firstLaunchCoach,
                      let target=coach.target else { throw CallError("Orphan coach at "+step.rawValue) }
                let expected: CGRect?
                switch step {
                case .orb,.dock:
                    let hub=placement.visibleHub(radial:ui.surface.wheelOpen)
                    expected=ui.surface.wheelOpen ? placement.ringFrame : CGRect(x:hub.x-22,y:hub.y-22,width:44,height:44)
                case .languages:
                    expected=ui.surface.callLanguagePickerOpen ? placement.otherPreviews[.language] : placement.faces[.language]?.boundingRect
                case .modelCenter:
                    expected=FirstLaunchAnchorView.frame("settings.models",in:ui.remote())
                case .modelConnections:
                    expected=FirstLaunchAnchorView.frame("models.connections",in:ui.remote())
                case .models:
                    expected=ui.surface.drawer == .settings && ui.pages.page == .modelConnections ? placement.capsule : nil
                case .voice,.captions,.dictation,.settings:
                    expected=step.control.flatMap { placement.faces[$0]?.boundingRect }
                }
                let finite=[target.minX,target.minY,target.width,target.height].allSatisfy(\.isFinite)
                let matches=expected.map { abs($0.minX-target.minX)<1 && abs($0.minY-target.minY)<1 && abs($0.width-target.width)<1 && abs($0.height-target.height)<1 } ?? false
                if !matches || ui.surface.firstLaunchTarget != step {
                    metrics["anchorMismatch"]=["step":step.rawValue,"identity":coach.identity,
                        "target":[target.minX,target.minY,target.width,target.height].map(Double.init),
                        "expected":expected.map { [$0.minX,$0.minY,$0.width,$0.height].map(Double.init) } ?? [],
                        "highlight":ui.surface.firstLaunchTarget?.rawValue ?? "nil",
                        "page":String(describing:ui.pages.page),"updates":ui.flow.updateCount]
                }
                try check(finite && !target.isEmpty && !target.isNull && matches && ui.surface.firstLaunchTarget == step,
                          "coach remains connected to its visible real target at "+step.rawValue)
                try check(ui.flow.card === ui.remote(),"coach shares the production input and glass tree at "+step.rawValue)
                anchors.append(["step":step.rawValue,"target":[target.minX,target.minY,target.width,target.height].map(Double.init),
                                "identity":coach.identity,"sameWindow":true])
                metrics["anchors"]=anchors
            }
            func unrelatedInputCannotReplaceAnchor(_ step: FirstLaunchStep) async throws {
                let drawer=ui.surface.drawer, pinned=ui.surface.pinned, preview=ui.surface.preview
                let page=ui.pages.page, expanded=ui.surface.expanded, hidden=ui.surface.hidden
                let hub=ui.surface.placement!.visibleHub(radial:ui.surface.wheelOpen)
                let forbidden: OrbControl = step.control == .dictation ? .ownVoice : .dictation
                _ = await press(WheelAction(forbidden)!.title,window:ui.remote())
                ui.surface.trackPointer(inMenu:false,sector:forbidden,now:ProcessInfo.processInfo.systemUptime)
                ui.attemptUnrelated()
                if step != .dock {
                    ui.move(CGPoint(x:45,y:12),false); ui.move(CGPoint(x:45,y:12),true)
                }
                (ui.remote() as? PassivePanel)?.performClose(nil)
                (ui.remote() as? PassivePanel)?.performMiniaturize(nil)
                await settle(180)
                let current=ui.surface.placement!.visibleHub(radial:ui.surface.wheelOpen)
                try check(ui.flow.progress.step == step && ui.surface.firstLaunchTarget == step &&
                          ui.surface.drawer == drawer && ui.surface.pinned == pinned && ui.surface.preview == preview &&
                          ui.pages.page == page && ui.surface.expanded == expanded && ui.surface.hidden == hidden &&
                          !ui.surface.dragging && hypot(current.x-hub.x,current.y-hub.y)<0.1 && ui.remote()?.isVisible == true,
                          "unrelated controls, shortcuts, navigation, hover and dismissal preserve the "+step.rawValue+" anchor")
                try check(vm.firstLaunchConfiguration.mode == initialMode && vm.subtitlesEnabled == initialSubtitles && vm.duplex == initialDuplex &&
                          !vm.active && !vm.isRecording && !vm.dictation.state.isActive && !vm.dictation.state.isBusy && !vm.notebookSpeaking,
                          "blocked actions do not start audio, recording, speech or dictation at "+step.rawValue)
                try await connected(step)
            }
            let birthProbe=MainLoopProbe()
            ui.start(); await settle(140)
            try check(ui.flow.birthVisible && ui.remote()?.isVisible != true,"new profile shows only birth before activation")
            try check(ui.flow.birth?.isOpaque == false && ui.flow.birth?.backgroundColor == .clear && ui.flow.birth?.ignoresMouseEvents == true,"birth has no background and passes clicks to other applications during flight")
            try check(ui.flow.birth?.level == .statusBar && ui.flow.birth?.hidesOnDeactivate == false && ui.flow.birth?.collectionBehavior.contains(.canJoinAllSpaces) == true && ui.flow.birth?.collectionBehavior.contains(.fullScreenAuxiliary) == true,"birth stays above other applications across Spaces")
            try check((ui.flow.birth?.contentView as? OrbizBirthView)?.pressStart() == false,"early activation is blocked")
            await settle(1500); try capture("birth-flight",ui.flow.birth)
            let birthReady=await waitUntil(Int((OrbizBirthPose.duration+1)*1000)) {
                (ui.flow.birth?.contentView as? OrbizBirthView)?.ready == true
            }
            metrics["birthMainRunLoop"]=birthProbe.finish()
            try check(birthReady,"birth reaches ready state within its native motion duration")
            try capture("birth-ready",ui.flow.birth)
            let bitmap=NSBitmapImageRep(data:try Data(contentsOf:directory.appendingPathComponent("birth-ready.png")))!
                .converting(to:.sRGB,renderingIntent:.default)!
            let expectedInk=NSColor.white.withAlphaComponent(0.98).usingColorSpace(.sRGB)!
            var idleInk=0
            for x in (bitmap.pixelsWide/2-24)..<(bitmap.pixelsWide/2+24) {
                for y in (bitmap.pixelsHigh/2-24)..<(bitmap.pixelsHigh/2+24) {
                    if let color=bitmap.colorAt(x:x,y:y), color.alphaComponent>0.99,
                       abs(color.redComponent-expectedInk.redComponent)<0.04 &&
                       abs(color.greenComponent-expectedInk.greenComponent)<0.04 &&
                       abs(color.blueComponent-expectedInk.blueComponent)<0.04 { idleInk += 1 }
                }
            }
            try check(idleInk>100,"ready birth renders the shared idle production mark above the native glass")
            let center=CGPoint(x:ui.flow.birth!.frame.midX,y:ui.flow.birth!.frame.midY)
            await click(center)
            try check(await waitUntil(2400) { ui.flow.birth == nil },"physical start click absorbs the prompt and opens onboarding")
            try check(await readableCoach() && ui.flow.progress.step == .orb && !ui.surface.wheelOpen,
                      "birth activation presents step one with the compact real Orbiz")
            try capture("tour-first",ui.flow.card)
            try await connected(.orb)
            try await unrelatedInputCannotReplaceAnchor(.orb)
            try check(await press("Дальше",window:ui.remote()),"first onboarding card continues without another mandatory Orbiz click")
            try await connected(.languages)
            try check(await press("Язык",window:ui.remote()),"real language control opens the pair")
            try check(ui.surface.callLanguagePickerOpen,"language picker uses the production panel")
            try await connected(.languages)
            try await unrelatedInputCannotReplaceAnchor(.languages)
            try capture("real-languages",ui.remote())
            try check(await press("Дальше",window:ui.flow.card),"language pair continues to real wheel explanations")
            var inlineBindings=[[String:Any]]()
            for step in [FirstLaunchStep.voice,.captions,.dictation] {
                try await connected(step)
                try await unrelatedInputCannotReplaceAnchor(step)
                guard let action=step.shortcut, let control=step.control else { throw CallError("Missing wheel binding for "+step.rawValue) }
                let visibleWindows=Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
                try check(await press(WheelAction(control)!.title,window:ui.remote()),"real "+step.rawValue+" sector opens its inline shortcut editor")
                let wheelBinding=try await waitForCapture(visible:true)
                try check(wheelBinding.trusted && wheelBinding.captureVisible,"the "+step.rawValue+" wheel reveals the shared native capture field inside its coach")
                try await connected(step)
                try check(Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber)) == visibleWindows && ui.flow.card === ui.remote(),
                          "inline "+step.rawValue+" editing retains the same native window without a floating popover")
                try await unrelatedInputCannotReplaceAnchor(step)
                let guardedBinding=try await waitForCapture(visible:true)
                try check(guardedBinding.trusted && guardedBinding.captureVisible,"unrelated input cannot replace or close the inline "+step.rawValue+" editor")
                try check(!vm.active && !vm.isRecording && !vm.dictation.state.isActive && !vm.dictation.state.isBusy && !vm.notebookSpeaking && vm.firstLaunchConfiguration.mode == initialMode,
                          "explaining "+step.rawValue+" never executes its live action")
                try capture("tour-inline-"+step.rawValue,ui.remote())
                inlineBindings.append(["step":step.rawValue,"windows":visibleWindows.sorted(),"sameWindow":true,"captureVisible":true])
                metrics["inlineBindings"]=inlineBindings
                try check(await press("Отмена",window:ui.flow.card),"inline shortcut cancel returns from "+step.rawValue+" capture")
                let canceled=try await waitForCapture(visible:false)
                try check(canceled.trusted && !canceled.captureVisible && ui.flow.progress.step == step,"cancel returns to the same connected "+step.rawValue+" explanation")
                try await connected(step)
                try check(await press("Изменить: "+action.title,window:ui.flow.card),"the "+step.rawValue+" card uses the same binding control as preferences")
                let cardBinding=try await waitForCapture(visible:true)
                try check(cardBinding.trusted && cardBinding.captureVisible,"card binding exposes the real native capture field at "+step.rawValue)
                try await connected(step)
                try check(Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber)) == visibleWindows,"card binding also stays inside the existing "+step.rawValue+" window")
                try check(await press("Назад к знакомству",window:ui.flow.card),"inline header returns to the same "+step.rawValue+" explanation")
                let closed=try await waitForCapture(visible:false)
                try check(closed.trusted && !closed.captureVisible && ui.flow.progress.step == step,"inline "+step.rawValue+" editor returns without advancing the tour")
                try await connected(step)
                if step == .voice {
                    let assigned=ShortcutChord(keyCode:UInt16(kVK_ANSI_K),modifiers:UInt32(controlKey | optionKey | shiftKey))
                    guard let standard=action.defaultChord, let window=ui.remote() else { throw CallError("Missing voice default or native capture window") }
                    try check(await press("Изменить: "+action.title,window:window),"voice binding opens for a real native key assignment")
                    let input=try await waitForCapture(visible:true)
                    try check(input.trusted && input.captureVisible,"real voice assignment exposes its native AX input")
                    try await connected(.voice)
                    let focused=await waitUntil(2200) {
                        guard NSApp.isActive, NSApp.keyWindow === window, window.canBecomeKey, window.isKeyWindow,
                              let field=window.firstResponder as? NSView else { return false }
                        return field.window === window && field.accessibilityRole() == .textField
                            && field.accessibilityLabel() == "Нажми сочетание клавиш"
                    }
                    let responderView = window.firstResponder as? NSView
                    metrics["inlineFocusPredicates"] = [
                        "active":NSApp.isActive,"keyWindow":NSApp.keyWindow?.windowNumber ?? -1,
                        "remoteWindow":window.windowNumber,"canBecomeKey":window.canBecomeKey,"isKeyWindow":window.isKeyWindow,
                        "responderType":String(describing:type(of:window.firstResponder)),
                        "responderWindow":responderView?.window?.windowNumber ?? -1,
                        "responderRole":responderView?.accessibilityRole()?.rawValue ?? "nil",
                        "responderLabel":responderView?.accessibilityLabel() ?? "nil"]
                    try check(focused,"the inline voice field is first responder in the actual key-capable fixture window")
                    let responder=String(describing:type(of:window.firstResponder!))
                    guard let down=CGEvent(keyboardEventSource:nil,virtualKey:CGKeyCode(kVK_ANSI_K),keyDown:true),
                          let up=CGEvent(keyboardEventSource:nil,virtualKey:CGKeyCode(kVK_ANSI_K),keyDown:false) else { throw CallError("Cannot create native shortcut input") }
                    let flags: CGEventFlags=[.maskControl,.maskAlternate,.maskShift]
                    // Capture reads the chord on keyDown and commits that
                    // stored chord on keyUp. End the synthetic modifiers with
                    // the release, rather than leaking Control into later input.
                    down.flags=flags; up.flags=[]
                    down.post(tap:.cghidEventTap); await settle(60); up.post(tap:.cghidEventTap)
                    let committed=try await waitForCapture(visible:false)
                    try check(committed.trusted && !committed.captureVisible && ui.flow.progress.step == .voice,"native key down/up commits the voice chord and returns to the same explanation")
                    try await connected(.voice)
                    let assignedAX=try await waitForBinding(action,value:assigned.label)
                    try check(assignedAX.trusted && assignedAX.rows.contains { $0.label == "Изменить: "+action.title && $0.value == assigned.label },
                              "the real voice binding AX value equals the newly typed control-option-shift K chord")
                    try check(shortcutBackend.registrations.values.contains(assigned),"the native voice assignment commits to the fixture's local registration backend")
                    try check(await press("Изменить: "+action.title,window:window),"the assigned voice binding reopens for default restoration")
                    let resetInput=try await waitForCapture(visible:true)
                    try check(resetInput.trusted && resetInput.captureVisible,"default restoration uses the same native inline editor")
                    try await connected(.voice)
                    try check(await press("По умолчанию",window:window),"the real default button restores the voice shortcut")
                    let restored=try await waitForCapture(visible:false)
                    try check(restored.trusted && !restored.captureVisible && ui.flow.progress.step == .voice,"restoring the voice default retains its onboarding step")
                    try await connected(.voice)
                    let restoredAX=try await waitForBinding(action,value:standard.label)
                    try check(standard == ShortcutChord(keyCode:UInt16(kVK_ANSI_Period),modifiers:UInt32(cmdKey))
                              && restoredAX.trusted && restoredAX.rows.contains { $0.label == "Изменить: "+action.title && $0.value == standard.label },
                              "default restoration publishes command-period as the real voice binding AX value")
                    try check(shortcutBackend.registrations.values.contains(standard) && !shortcutBackend.registrations.values.contains(assigned)
                              && shortcutBackend.unregisterCount >= 2,"default restoration replaces the temporary chord only inside the fixture backend")
                    try check(!vm.active && !vm.isRecording && !vm.dictation.state.isActive && !vm.dictation.state.isBusy && !vm.notebookSpeaking && vm.firstLaunchConfiguration.mode == initialMode,
                              "real shortcut assignment and reset never execute an audio action")
                    metrics["voiceShortcutAssignment"]=["assigned":assigned.label,"restored":standard.label,
                                                        "canBecomeKey":window.canBecomeKey,"firstResponder":responder,"nativeKeyDownUp":true]
                    metrics["shortcutBackend"]=shortcutBackend.evidence
                }
                try capture("tour-"+step.rawValue,ui.remote())
                try check(await press("Дальше",window:ui.flow.card),"plain Next continues after optional "+step.rawValue+" binding")
            }
            try await connected(.settings)
            try check(ui.surface.wheelOpen && ui.surface.firstLaunchTarget == .settings,"settings step colors the real gear sector")
            ui.attemptSettingsMenu()
            try check(ui.flow.progress.step == .settings && !ui.flow.transitioning && ui.surface.drawer == nil,"app and status menu commands cannot substitute for the guided gear click")
            try await unrelatedInputCannotReplaceAnchor(.settings)
            try check(await waitUntil(2400) { ui.surface.firstLaunchMotion.body.phase == .resting },"the settings card reaches physical rest before idle work is measured")
            let idleUpdates=ui.flow.updateCount, idleMeasurements=ui.flow.measurementCount
            await settle(700)
            try check(ui.flow.updateCount == idleUpdates && ui.flow.measurementCount == idleMeasurements,"stationary onboarding has no polling or repeated SwiftUI measurement")
            try check(hypot(ui.surface.placement!.hub.x-center.x,ui.surface.placement!.hub.y-center.y)<0.5,"handoff and all explanations retain the exact screen center")
            try capture("tour-settings",ui.flow.card); try capture("real-wheel",ui.remote())
            guard let setting=ui.surface.placement?.symbols[.settings] else { throw CallError("Missing real settings sector") }
            let oldCoach=ui.surface.firstLaunchMotion.presentation!, oldWindow=ui.remote()!.frame
            let transitionProbe=Task { @MainActor in
                var rows=[[String:Any]](), sawTransition=false, absorbed=true, fixedCanvas=true, movedInward=false
                var previousDistance=CGFloat.infinity
                for _ in 0..<300 {
                    let motion=ui.surface.firstLaunchMotion, rect=motion.renderedFrame
                    sawTransition = sawTransition || ui.flow.transitioning
                    if motion.presentation?.identity == oldCoach.identity && !rect.isEmpty && motion.body.phase == .closing {
                        let parent=motion.body.target
                        let distance=hypot(rect.midX-parent.midX,rect.midY-parent.midY)
                        absorbed = absorbed && distance<=previousDistance+1
                        previousDistance=distance
                        movedInward = movedInward || hypot(rect.midX-oldCoach.frame.midX,rect.midY-oldCoach.frame.midY)>20
                        if min(rect.width,rect.height)<8 { absorbed = absorbed && parent.contains(rect) }
                    }
                    fixedCanvas = fixedCanvas && ui.remote()?.frame == oldWindow
                    rows.append(["identity":motion.presentation?.identity ?? "hidden","transitioning":ui.flow.transitioning,
                                 "rect":[rect.minX,rect.minY,rect.width,rect.height].map(Double.init),
                                 "parent":[motion.body.target.minX,motion.body.target.minY,motion.body.target.width,motion.body.target.height].map(Double.init),
                                 "neckWidth":Double(motion.pose.neckWidth),
                                 "interactive":motion.pose.interactive,"panelOpen":ui.surface.drawer == .settings])
                    if sawTransition && !ui.flow.transitioning && motion.pose.interactive { break }
                    await settle(16)
                }
                return (rows,sawTransition,absorbed && movedInward,fixedCanvas)
            }
            await click(setting)
            if ui.flow.progress.step == .settings {
                try check(await press("Настройки",window:ui.remote()),"AX activates the real settings sector when CG click is not delivered")
            }
            if ui.flow.transitioning {
                let before=ui.surface.drawer
                ui.settings(.records); ui.attemptUnrelated()
                try check(ui.surface.drawer == before,"unrelated input cannot mutate the surface during withdrawal")
            }
            try await connected(.modelCenter)
            let trace=await transitionProbe.value
            try JSONSerialization.data(withJSONObject:trace.0,options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent("settings-transition.json"))
            try check(trace.1 && trace.2,"the outgoing settings card and neck retract into the actual parent before disappearing")
            try check(trace.3,"the native canvas stays fixed throughout settings reconfiguration")
            try check(ui.surface.drawer == .settings && ui.pages.page == .home,"gear activation opens settings home and does not jump to models")
            await settle(450)
            ui.settings(.keys)
            try check(ui.flow.progress.step == .modelCenter && ui.pages.page == .home,"waiting and a direct shortcut to connections cannot skip the model-center row")
            try await unrelatedInputCannotReplaceAnchor(.modelCenter)
            try capture("tour-model-center",ui.remote())
            try check(await press("Подключения",window:ui.remote()),"the user opens the actual model-center row")
            try await connected(.modelConnections)
            try check(ui.surface.drawer == .settings && ui.pages.page == .models,"the row opens connections with tasks and waits for the speech row")
            await settle(450)
            _ = await press("Диктовка",window:ui.remote())
            ui.settings(.routes)
            try check(ui.flow.progress.step == .modelConnections && ui.pages.page == .models,"waiting and unrelated settings cannot skip or replace the connections-tab target")
            try await unrelatedInputCannotReplaceAnchor(.modelConnections)
            try capture("tour-connections-tab",ui.remote())
            try check(await press("Перевод речи",window:ui.remote()),"the user selects the actual speech connection row")
            ui.settings(.keys)
            try await connected(.models)
            try check(ui.pages.page == .modelConnections,"repeated tab activation during folding retains the destination explanation")
            try check(ui.flow.events.filter { $0 == "tour.navigate.home" }.count == 1 &&
                      ui.flow.events.filter { $0 == "tour.navigate.models" }.count == 1 &&
                      ui.flow.events.filter { $0 == "tour.navigate.keys" }.count == 1,
                      "each of the three real route clicks is recorded exactly once")
            // Returning rehearses the same path, including pause/resume and
            // Reduce Motion. The destination remains user-gated after restore.
            ui.surface.firstLaunchMotion.reducedMotionOverride=true
            try check(await press("Назад",window:ui.remote()),"Back returns from connections to its real navigation step")
            try await connected(.modelConnections)
            try check(ui.pages.page == .models,"Back restores connections and the speech row")
            try check(await press("Продолжить обучение позже",window:ui.remote()),"the connections navigation step can pause")
            try check(FirstLaunchProgress(defaults:defaults).step == .modelConnections,"the pending user click survives saved progress")
            _ = await readableCoach()
            try check(await press("Продолжить знакомство",window:ui.remote()),"resume restores the pending connections-tab click")
            try await connected(.modelConnections)
            try check(await press("Назад",window:ui.remote()),"Back returns to the model-center row")
            try await connected(.modelCenter)
            try check(ui.pages.page == .home,"Back restores real settings home")
            try check(await press("Подключения",window:ui.remote()),"the model-center row can be rehearsed after Back")
            try await connected(.modelConnections)
            try check(await press("Перевод речи",window:ui.remote()),"the speech connection row can be rehearsed after Back")
            try await connected(.models)
            ui.surface.firstLaunchMotion.reducedMotionOverride=nil
            try await unrelatedInputCannotReplaceAnchor(.models)
            let restoreCount=ui.flow.events.filter { $0 == "tour.restore.models" }.count
            let beforeFault=ui.surface.firstLaunchMotion.renderedFrame
            // Deliberately bypass user-input guards to model an internal panel
            // dismissal. The missing real source must trigger normal recovery.
            ui.surface.dismissPanels()
            ui.flow.update()
            try check(ui.flow.transitioning && ui.flow.progress.step == .models && ui.surface.firstLaunchTarget == nil && !ui.surface.firstLaunchMotion.pose.interactive,
                      "losing the model target locks input and withdraws its connected coach")
            try await connected(.models)
            let afterFault=ui.surface.firstLaunchMotion.renderedFrame
            let restoredCount=ui.flow.events.filter { $0 == "tour.restore.models" }.count
            metrics["modelTargetRecovery"]=["eventCountBefore":restoreCount,"eventCountAfter":restoredCount,
                "before":[beforeFault.minX,beforeFault.minY,beforeFault.width,beforeFault.height].map(Double.init),
                "after":[afterFault.minX,afterFault.minY,afterFault.width,afterFault.height].map(Double.init)]
            try check(restoredCount>restoreCount && ui.surface.drawer == .settings && ui.pages.page == .modelConnections,
                      "the same models step restores the actual connections page and records tour.restore.models")
            try capture("tour-models",ui.flow.card); try capture("real-connections",ui.remote())
            try check(!vm.firstLaunchConfiguration.ready,"connections explanation accepts an honestly unfinished test profile")
            try check(vm.firstLaunchSetupActive,"the tour input gate remains active on model connections")
            try check(await press("Продолжить обучение позже",window:ui.flow.card),"native close action pauses the tour")
            try check(ui.flow.card == nil && !ui.flow.progress.completed,"dismissal pauses without completion")
            try check(FirstLaunchProgress(defaults:defaults).step == .models,"the actual connections step survives controller reconstruction")
            try check(ui.surface.firstLaunchCoach?.identity == "resume","pause capsule uses the same native glass and input tree")
            _ = await readableCoach()
            try check(await press("Продолжить знакомство",window:ui.remote()),"native attached pause capsule resumes the tour")
            try await connected(.models)
            try check(vm.firstLaunchSetupActive && !vm.firstLaunchConfiguration.ready,"resume preserves informational model setup without requiring keys or a readiness repair")
            try check(await press("Дальше",window:ui.flow.card),"plain Next leaves connections without configuring a model")
            try check(ui.flow.transitioning,"Next begins withdrawal before changing real panels")
            ui.flow.pause()
            try check(await readableCoach() && ui.surface.firstLaunchMotion.presentation?.identity == "resume","pause halfway through withdrawal preserves the native resume capsule")
            try check(await press("Продолжить знакомство",window:ui.remote()),"interrupted transition resumes through the real capsule")
            try await connected(.dock)
            var rapidContinuous=true
            for forward in [false,true,false,true] {
                await settle(25)
                let before=ui.surface.firstLaunchMotion.renderedFrame
                if forward { ui.flow.advance() } else { ui.flow.back() }
                let after=ui.surface.firstLaunchMotion.renderedFrame
                rapidContinuous = rapidContinuous && hypot(before.midX-after.midX,before.midY-after.midY)<0.01 && abs(before.width-after.width)<0.01 && abs(before.height-after.height)<0.01
            }
            try check(rapidContinuous,"rapid step reversals preserve currently rendered body geometry")
            ui.surface.firstLaunchMotion.reducedMotionOverride=true
            _ = await waitUntil(4200) { !ui.flow.transitioning && ui.surface.firstLaunchMotion.pose.interactive && !ui.surface.firstLaunchMotion.clockRunning }
            let reducedFrame=ui.surface.firstLaunchMotion.renderedFrame, destination=ui.surface.firstLaunchMotion.body.destination
            try check(reducedFrame == destination && !ui.surface.firstLaunchMotion.clockRunning,"Reduce Motion during transition resolves the latest card and stops the clock")
            ui.surface.firstLaunchMotion.reducedMotionOverride=nil
            try check(await readableCoach() && ui.flow.progress.step == .dock && !vm.active && !vm.isRecording,"final placement has no capture or recording")
            try check(!ui.surface.wheelOpen && ui.surface.firstLaunchCoach?.usesRoot == true,"placement joins the card to the actual compact body")
            let compactCenter=ui.surface.placement!.visibleHub(radial:false)
            await click(compactCenter)
            try check(!ui.surface.wheelOpen,"release click in placement cannot expand the wheel")
            let area=ui.remote()!.screen!.visibleFrame
            ui.move(CGPoint(x:12,y:0),false)
            try check(ui.surface.dragging,"optional placement marks an actual active drag")
            ui.flow.advance()
            try check(!ui.flow.progress.completed && !ui.flow.transitioning,"Done is blocked only while the body is actively dragged")
            ui.move(CGPoint(x:12,y:0),true)
            try await connected(.dock)
            func compactDragStart(_ direction: String) throws -> CGPoint {
                guard let placement=ui.surface.placement else { throw CallError("Missing compact body for "+direction+" drag") }
                let hub=placement.visibleHub(radial:false), pose=ui.surface.edgePose
                let peek=ui.surface.hovered == .voice && !ui.surface.dragging || ui.surface.expanded
                let jelly=ui.surface.jelly.pose(peek:peek)
                // At a wall the hub is on the clipped boundary. Grab the real
                // visible mark inside its current glass, using production geometry.
                let point=OrbHubInkLayout.make(hub:hub,pose:pose,radial:false,peek:peek,
                                               screen:placement.captionScreen,jelly:jelly).center
                let path=OrbHubHitRegion.clickPath(at:hub,pose:pose,radial:false,peek:peek,jelly:jelly)
                let inside=path.contains(point) && placement.captionScreen.contains(point)
                metrics[direction+"DragGrip"]=["hub":[Double(hub.x),Double(hub.y)],
                    "point":[Double(point.x),Double(point.y)],"insideActualHitPath":inside,
                    "glyphInset":Double(pose?.glyphInset(peek:jelly.peek) ?? 0)]
                try check(inside,"physical "+direction+" drag starts inside the actual visible compact body")
                return point
            }
            func compactDragResult() -> [String:Any] {
                var result: [String:Any]=["dragging":ui.surface.dragging,"wheelOpen":ui.surface.wheelOpen]
                if let hub=ui.surface.placement?.visibleHub(radial:false) {
                    result["hub"]=[Double(hub.x),Double(hub.y)]
                }
                if let pose=ui.surface.edgePose {
                    result["edgePose"]=["side":pose.side.rawValue,"spread":Double(pose.spread),"pull":Double(pose.pull)]
                } else { result["edgePose"]=NSNull() }
                return result
            }
            let origin=try compactDragStart("left")
            let beforeDragMeasurements=ui.flow.measurementCount, beforeDragUpdates=ui.flow.updateCount
            let probe=MainLoopProbe()
            metrics["leftDragInput"]=await drag(from:origin,to:CGPoint(x:area.minX+1,y:origin.y),window:ui.remote())
            metrics["leftDragResult"]=compactDragResult()
            metrics["dragMainRunLoop"]=probe.finish()
            metrics["dragCoachMeasurements"]=ui.flow.measurementCount-beforeDragMeasurements
            metrics["dragCoachUpdates"]=ui.flow.updateCount-beforeDragUpdates
            try check(ui.flow.measurementCount-beforeDragMeasurements <= 2,"physical drag measures only the disabled and enabled completion states")
            try check(ui.flow.updateCount-beforeDragUpdates <= 240,"physical drag has no pending-pose layout feedback loop")
            try check(ui.surface.edgePose?.side == .left && !ui.surface.dragging,"physical pointer drag reaches the left wall through the click-through focus")
            try await connected(.dock)
            try capture("tour-left",ui.flow.card); try capture("real-left",ui.remote())
            let fromLeft=try compactDragStart("right")
            metrics["rightDragInput"]=await drag(from:fromLeft,to:CGPoint(x:area.maxX-1,y:fromLeft.y),window:ui.remote())
            metrics["rightDragResult"]=compactDragResult()
            try check(ui.surface.edgePose?.side == .right && !ui.surface.dragging,"physical pointer drag also detaches from the left body and reaches the right wall")
            try await connected(.dock)
            try capture("tour-right",ui.flow.card)
            let right=ui.surface.placement!.visibleHub(radial:false)
            ui.move(CGPoint(x:0,y:area.maxY-right.y),true); await settle(500)
            if ui.flow.card != nil {
                let target=CGRect(x:ui.surface.placement!.visibleHub(radial:false).x-22,y:ui.surface.placement!.visibleHub(radial:false).y-22,width:44,height:44)
                try check(area.insetBy(dx:16,dy:16).contains(ui.flow.coachFrame) && !ui.flow.coachFrame.intersects(target),"native corner card slides inward and stays clear of the orb")
            } else { throw CallError("Missing corner card") }
            try check(await readableCoach(),"corner body settles into readable controls before explicit completion")
            try check(await press("Готово",window:ui.flow.card),"explicit native done action completes")
            _ = await waitUntil(3000) { ui.surface.firstLaunchCoach == nil }
            try check(ui.flow.progress.completed && ui.flow.card == nil && ui.surface.firstLaunchCoach == nil && FirstLaunchProgress(defaults:defaults).completed,"completion persists and removes overlays")
            try check(vm.firstLaunchConfiguration.mode == initialMode && vm.subtitlesEnabled == initialSubtitles && vm.duplex == initialDuplex && !vm.active && !vm.isRecording,
                      "Done preserves the original call mode and finishes without model setup or capture")
            try check(!vm.firstLaunchSetupActive && !ui.surface.firstLaunchActive,"explicit Done releases the unified input policy")
            // Caption regression starts only after the tour; it is independent
            // of onboarding and never initializes a provider or audio capture.
            prepareConfiguration(vm); vm.applyPreset(.captionsOnly); vm.objectWillChange.send()
            try check(await waitUntil(3000) { ui.surface.captions && ui.surface.captionMotion.pose.settled },"prepared post-tour captions settle without starting audio")
            try check(await press("Развернуть Metaxy",window:ui.remote()),"real Orbiz opens the wheel for caption controls")
            await settle(700)
            try check(await press("Субтитры",window:ui.remote()),"real caption sector withdraws the caption window")
            try check(await waitUntil(2200) { !ui.surface.captionMotion.pose.retained },"caption window and connection fully absorb together")
            try check(await press("Субтитры",window:ui.remote()),"real caption sector grows the window from the visible Orbiz")
            await settle(80)
            try capture("captions-emerging-right",ui.remote())
            try check(await press("Субтитры",window:ui.remote()),"caption appearance can reverse before settling")
            try check(await press("Субтитры",window:ui.remote()),"caption withdrawal can reverse through the same sector")
            try check(await waitUntil(3000) { ui.surface.captionMotion.pose.settled },"interrupted caption birth reaches readable native size")
            try capture("captions-right",ui.remote())
            let dragHost = ui.remote()?.contentView as? OrbGroupDragHost<StudioRemote>
            try check(ui.surface.placement!.symbols.values.allSatisfy { dragHost?.canStartGroupDrag($0) == true },
                      "corner captions leave every real wheel sector available for group drag")
            try check(await press("Свернуть Metaxy",window:ui.remote()),"caption body follows compact Orbiz")
            await settle(700)
            let captionHub=ui.surface.placement!.visibleHub(radial:false)
            ui.move(CGPoint(x:area.minX+22-captionHub.x,y:area.midY-captionHub.y),true)
            try check(await waitUntil(3000) { ui.surface.captionMotion.pose.settled },"caption window retargets to the left screen edge")
            try capture("captions-left",ui.remote())
            try check(ui.surface.captionMotion.pose.source.midX<area.midX && area.contains(ui.surface.captionMotion.pose.content),"left source and complete caption content remain on screen")
            ui.surface.firstLaunchMotion.reducedMotionOverride=true
            _=vm.toggleIncomingMode(.captions); await settle(100)
            try check(!ui.surface.captionMotion.pose.retained,"Reduce Motion removes captions without residual glass")
            _=vm.toggleIncomingMode(.captions); await settle(100)
            try check(ui.surface.captionMotion.pose.settled && !vm.active,"Reduce Motion restores readable captions immediately without capture")
            ui.surface.firstLaunchMotion.reducedMotionOverride=nil
            ui.flow.start(); try check(!ui.flow.birthVisible && ui.flow.card == nil,"completed profile does not replay on launch")
            ui.surface.firstLaunchMotion.reducedMotionOverride=true
            ui.flow.start(replay:true); await settle()
            try check(ui.flow.progress.step == .orb,"manual replay begins with the real orb")
            try check(!ui.surface.firstLaunchMotion.clockRunning && ui.surface.firstLaunchMotion.pose.interactive,"Reduce Motion from the start gives immediate native card controls without an idle clock")
            ui.flow.progress.go(.dock); ui.flow.update(); await settle()
            let replayHub=ui.surface.placement!.visibleHub(radial:false)
            ui.move(CGPoint(x:area.midX-replayHub.x,y:area.midY-replayHub.y),true)
            try await connected(.dock)
            try check(ui.surface.edgePose == nil && !ui.surface.dragging,"the final explanation also accepts an undocked body")
            let freeDone=await press("Готово",window:ui.flow.card)
            _ = await waitUntil(3000) { ui.surface.firstLaunchCoach == nil }
            try check(freeDone && ui.flow.progress.completed,"plain Done explicitly completes without mandatory docking")
            ui.surface.firstLaunchMotion.reducedMotionOverride=nil
            ui.cleanup(); cleanup=nil
            do {
                let interruptedSuite="local.voicelab.qa.birth-interrupted.\(UUID().uuidString)"
                let interruptedDefaults=UserDefaults(suiteName:interruptedSuite)!
                let interruptedVM=Interpreter(defaults:interruptedDefaults)
                let interruptedOwner=StudioApplication(vm:interruptedVM,defaults:interruptedDefaults,presentationFixture:true)
                let interrupted=interruptedOwner.firstLaunchFixture()
                defer { interrupted.cleanup(); interruptedDefaults.removePersistentDomain(forName:interruptedSuite) }
                interrupted.start(); await settle(140)
                let initialBirth=interrupted.flow.birth
                interrupted.start()
                try check(initialBirth != nil && interrupted.flow.birth === initialBirth,"repeated launch during entry keeps the original native birth body")
                interrupted.flow.pause(); await settle(80)
                try check(interrupted.flow.birth === initialBirth,"interrupting appearance continues the current body instead of removing it")
                interrupted.start()
                let resumed=await waitUntil(3000) { (interrupted.flow.birth?.contentView as? OrbizBirthView)?.ready == true }
                try check(resumed && interrupted.flow.birth === initialBirth && !interrupted.flow.paused,"resuming interrupted birth keeps the current transition and cancels the stale pause continuation")
                withExtendedLifetime(interruptedOwner) {}
            }
            let reduced=OrbizBirthView(frame:CGRect(x:0,y:0,width:800,height:560),reducedMotion:true)
            try check(reduced.ready,"reduce motion offers immediate activation")
            let data: [String:Any]=["status":"passed","mode":"isolated native fixture; production adapters and CG/AX input; no audio/network initialization","checks":checks,"frames":frames,"metrics":metrics,"events":ui.flow.events,"pid":getpid()]
            try JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent("ui-smoke.json"),options:.atomic)
            withExtendedLifetime(owner) {}
            return 0
        } catch {
            let data: [String:Any]=["status":"failed","error":error.localizedDescription,"checks":checks,"frames":frames,"metrics":metrics]
            try? JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent("ui-smoke.json"),options:.atomic)
            print("FAIL: first launch UI: "+error.localizedDescription); return 1
        }
    }
}
