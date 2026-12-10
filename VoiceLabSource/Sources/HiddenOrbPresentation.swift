import AppKit
import SwiftUI

enum HiddenOrbPanelKind: Hashable { case captions, controls }

/// Each hidden face keeps the exact shape used to paint it. Control faces are
/// authoritative: legacy hit rectangles inside their content never widen them.
struct HiddenOrbHitRegion: Equatable {
    let rect: CGRect
    let corner: CGFloat
    func contains(_ point: CGPoint) -> Bool {
        RoundedRectangle(cornerRadius: corner).path(in: rect).contains(point)
    }
}

struct HiddenOrbHitRegions: PreferenceKey {
    static var defaultValue: [HiddenOrbHitRegion] = []
    static func reduce(value: inout [HiddenOrbHitRegion], nextValue: () -> [HiddenOrbHitRegion]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func hiddenOrbHitFace(corner: CGFloat) -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(key: HiddenOrbHitRegions.self,
                value: [HiddenOrbHitRegion(rect: geometry.frame(in: .named("notebook-window")), corner: corner)])
        })
    }
}

@MainActor final class HiddenOrbPanelFrame: ObservableObject {
    @Published var frame = CGRect.zero
    @Published var canvas = CGRect.zero
    @Published var sourceBorn = false
    @Published var interactive = false
    @Published var opacity: CGFloat = 0
    @Published var reduced = false
}

private struct HiddenOrbPanelRoot: View {
    @ObservedObject var state: HiddenOrbPanelFrame
    @ObservedObject var motion: SourceBornMotion
    let content: (CGRect) -> AnyView
    let contentSuppliesSurface: Bool
    var body: some View {
        ZStack(alignment:.topLeading) {
            if state.sourceBorn {
                let pose=motion.pose, viewport=pose.viewport
                if contentSuppliesSurface {
                    // The control scene paints its own joined path, using
                    // this exact host clock. No second glass crossfade.
                    content(state.frame)
                        .frame(width:state.frame.width,height:state.frame.height)
                        .environment(\.sourceBornHostPose,pose)
                        .position(x:state.frame.midX-state.canvas.minX,y:state.canvas.maxY-state.frame.midY)
                } else {
                if !viewport.isEmpty {
                    let local=CGRect(x:viewport.minX-state.canvas.minX,y:state.canvas.maxY-viewport.maxY,
                                     width:viewport.width,height:viewport.height)
                    let source=CGRect(x:pose.source.minX-state.canvas.minX,y:state.canvas.maxY-pose.source.maxY,
                                      width:pose.source.width,height:pose.source.height)
                    let shape=HiddenOrbControlSilhouette(parent:local,child:.zero,parentRadius:14,
                        launchSource:source,launchRadius:pose.sourceRadius)
                    OrbLens(shape:shape,gradientFrame:local,canvasSize:state.canvas.size)
                        .frame(width:state.canvas.width,height:state.canvas.height)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                SourceBornInk(motion:motion,canvas:state.canvas,interactive:state.interactive,
                              content:content(state.frame).environment(\.sourceBornManagedGlass,true))
                }
            } else {
                content(state.frame)
                    .frame(width:state.frame.width,height:state.frame.height)
                    .opacity(state.opacity)
                    .animation(state.reduced ? nil : .easeOut(duration:0.12),value:state.opacity)
            }
        }
        .frame(width:state.canvas.width,height:state.canvas.height,alignment:.topLeading)
        .disabled(!state.interactive).allowsHitTesting(state.interactive)
        .accessibilityHidden(!state.interactive)
        .preferredColorScheme(.dark)
    }
}

private final class HiddenOrbHostingView: NSHostingView<HiddenOrbPanelRoot> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Small, content-bounded hosts. Their transparent corners and gaps pass
/// through; neither host creates a replacement orb or a full-screen overlay.
@MainActor final class HiddenOrbPresentation {
    private final class Host {
        let kind: HiddenOrbPanelKind
        let panel: PassivePanel
        let state: HiddenOrbPanelFrame
        let motion: SourceBornMotion
        var regions: [HiddenOrbHitRegion] = []
        var source: CGRect?
        var wanted = false
        var focusWhenReady = false
        var hideNotified = false
        var completion: Task<Void,Never>?
        init(kind: HiddenOrbPanelKind,panel: PassivePanel,state: HiddenOrbPanelFrame,motion: SourceBornMotion) {
            self.kind=kind; self.panel=panel; self.state=state; self.motion=motion
        }
    }
    private var hosts: [HiddenOrbPanelKind: Host] = [:]
    private var monitor: Any?
    private var timer: Timer?
    let content: (HiddenOrbPanelKind, CGRect) -> AnyView
    let contentSuppliesSurface: Bool
    var onCloseControls: () -> Void = {}
    var onControlsHidden: () -> Void = {}

    init(contentSuppliesSurface: Bool = true, content: @escaping (HiddenOrbPanelKind, CGRect) -> AnyView) {
        self.contentSuppliesSurface=contentSuppliesSurface; self.content=content
    }

    /// A real parent gives the panel its bead trajectory. Shortcut/system
    /// callers omit it and get only a short native-size opacity transition.
    func show(_ kind: HiddenOrbPanelKind, frame: CGRect, source: CGRect? = nil) {
        guard !frame.isNull, frame.width > 0, frame.height > 0 else { hide(kind); return }
        if hosts[kind] == nil { createHost(kind,frame:frame) }
        guard let host = hosts[kind] else { return }
        let requestedSource=source.flatMap { !$0.isNull && !$0.isEmpty ? $0 : nil }
        // The launch event supplies its source once; later layout updates
        // omit it. Keep that real origin through an interrupted retraction.
        let continuing=host.wanted || (host.panel.isVisible && host.state.sourceBorn && host.motion.pose.retained)
        let source=requestedSource ?? (continuing ? host.source : nil)
        if host.wanted && host.state.frame == frame && host.source == source {
            updatePointer(); return
        }
        let wasVisible=host.panel.isVisible
        let newlyRequested = !host.wanted
        host.completion?.cancel(); host.completion=nil
        host.wanted=true; host.source=source
        host.hideNotified=false
        host.focusWhenReady = host.focusWhenReady || (kind == .controls && newlyRequested)
        host.state.reduced=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        host.state.frame=frame; host.state.sourceBorn=source != nil
        // Growing the existing canvas for an attached face is a layout
        // update, not another entrance. Disabling its parent here cancels
        // hover, retracts the face and starts an endless resize/reopen cycle.
        if newlyRequested { host.state.interactive=false }
        if let source {
            var canvas=frame.union(source).insetBy(dx:-12,dy:-12)
            if wasVisible { canvas=canvas.union(host.panel.frame) }
            if let screen=NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x:frame.midX,y:frame.midY)) }) {
                canvas=canvas.intersection(screen.frame)
            }
            setCanvas(canvas,for:host)
            if !wasVisible { host.panel.orderFrontRegardless() }
            if !host.motion.visible { host.motion.setVisible(true) }
            host.motion.configure(source:source,target:frame,content:frame,followDirectly:!newlyRequested && host.motion.pose.settled)
            // The reduced path settles synchronously and has no display-link
            // callback. Reopening the same body otherwise keeps its velocity.
            if host.motion.pose.settled { sourceDidRest(kind,host:host) }
        } else {
            if host.motion.visible { host.motion.setVisible(false) }
            setCanvas(frame,for:host)
            if !wasVisible {
                host.state.opacity=0
                host.panel.contentView?.layoutSubtreeIfNeeded()
                host.panel.orderFrontRegardless()
            }
            host.state.opacity=1
            completeFlat(kind,host:host,opening:true)
        }
        startPointerObservation(); updatePointer()
    }

    func attachMotion(_ motion: SourceBornMotion, to kind: HiddenOrbPanelKind) {
        if let view = hosts[kind]?.panel.contentView { motion.attach(to: view) }
    }

    func refreshLanguage() {
        for (kind, host) in hosts {
            host.panel.title = L10n.text(kind == .captions ? "Metaxy · Субтитры" : "Metaxy · Настройки")
        }
    }

    private func createHost(_ kind: HiddenOrbPanelKind,frame: CGRect) {
        let panel=PassivePanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.title=L10n.text(kind == .captions ? "Metaxy · Субтитры" : "Metaxy · Настройки")
        panel.isReleasedWhenClosed=false; panel.isOpaque=false; panel.backgroundColor = .clear
        panel.hasShadow=false; panel.level = .floating; panel.hidesOnDeactivate=false
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        panel.becomesKeyOnlyIfNeeded=true; panel.acceptsTextEntry=kind == .controls
        panel.acceptsMouseMovedEvents=true; panel.ignoresMouseEvents=true
        panel.onPointerMove = { [weak self] in self?.updatePointer() }
        panel.onEscape = { [weak self] in if kind == .controls { self?.onCloseControls() } }
        let state=HiddenOrbPanelFrame(); state.frame=frame; state.canvas=frame
        let motion=SourceBornMotion()
        let host=Host(kind:kind,panel:panel,state:state,motion:motion)
        let view=HiddenOrbHostingView(rootView:HiddenOrbPanelRoot(state:state,motion:motion,content:{ [weak self] rect in
            self?.content(kind,rect) ?? AnyView(EmptyView())
        },contentSuppliesSurface:contentSuppliesSurface))
        view.sizingOptions=[]; panel.contentView=view
        motion.attach(to:view)
        motion.onRest = { [weak self,weak host] in
            guard let host else { return }
            self?.sourceDidRest(kind,host:host)
        }
        hosts[kind]=host
    }

    private func setCanvas(_ canvas: CGRect,for host: Host) {
        if host.state.canvas != canvas { host.state.canvas=canvas }
        if host.panel.frame != canvas { host.panel.setFrame(canvas,display:false) }
    }

    private func sourceDidRest(_ kind: HiddenOrbPanelKind,host: Host) {
        guard host.state.sourceBorn else { return }
        if host.wanted && host.motion.visible {
            // Keep the native material backing stable across rest/reversal.
            // Transparent space passes through the existing face hit regions.
            host.state.interactive=true; focusIfNeeded(host)
        } else if !host.wanted && host.motion.pose.progress == 0 {
            host.panel.orderOut(nil); host.source=nil; stopObservationIfHidden(); controlsDidHide(host)
        }
        updatePointer()
    }

    private func completeFlat(_ kind: HiddenOrbPanelKind,host: Host,opening: Bool) {
        if host.state.reduced { finishFlat(host,opening:opening); return }
        host.completion=Task { [weak self,weak host] in
            try? await Task.sleep(for:.milliseconds(130))
            guard !Task.isCancelled, let host, host.wanted == opening, !host.state.sourceBorn else { return }
            self?.finishFlat(host,opening:opening)
        }
    }

    private func finishFlat(_ host: Host,opening: Bool) {
        host.completion=nil
        if opening { host.state.interactive=true; focusIfNeeded(host) }
        else { host.panel.orderOut(nil); stopObservationIfHidden(); controlsDidHide(host) }
        updatePointer()
    }

    private func focusIfNeeded(_ host: Host) {
        guard host.focusWhenReady else { return }
        host.focusWhenReady=false; host.panel.makeKeyAndOrderFront(nil)
    }

    private func controlsDidHide(_ host: Host) {
        guard host.kind == .controls, !host.wanted, !host.hideNotified else { return }
        host.hideNotified=true; onControlsHidden()
    }

    func hide(_ kind: HiddenOrbPanelKind) {
        guard let host=hosts[kind], host.wanted else { return }
        host.wanted=false; host.focusWhenReady=false
        host.completion?.cancel(); host.completion=nil
        host.state.interactive=false
        host.state.reduced=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if kind == .controls { host.panel.makeFirstResponder(nil) }
        if host.state.sourceBorn {
            // The retained canvas includes the source throughout retraction.
            host.motion.setVisible(false)
            if host.motion.pose.progress == 0 { sourceDidRest(kind,host:host) }
        } else {
            host.state.opacity=0; completeFlat(kind,host:host,opening:false)
        }
        updatePointer()
    }

    func hideAll() { hide(.captions); hide(.controls) }
    func close() {
        stopPointerObservation()
        for host in hosts.values {
            host.completion?.cancel(); host.motion.finish()
            host.panel.orderOut(nil); host.panel.close()
        }
        hosts.removeAll()
    }
    func setHitRegions(_ regions: [HiddenOrbHitRegion], for kind: HiddenOrbPanelKind) {
        hosts[kind]?.regions = regions
        updatePointer()
    }
    static func contains(_ point: CGPoint, regions: [HiddenOrbHitRegion]) -> Bool {
        regions.contains { $0.contains(point) }
    }
    static func containsScreenPoint(_ point: CGPoint, frame: CGRect, regions: [HiddenOrbHitRegion]) -> Bool {
        contains(CGPoint(x:point.x-frame.minX,y:frame.maxY-point.y),regions:regions)
    }
    func updatePointer() {
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let mouse = NSEvent.mouseLocation
        for host in hosts.values where host.panel.isVisible {
            // Preferences are local to the native-size content, not the
            // stationary source/flight envelope surrounding it.
            host.panel.ignoresMouseEvents = !host.state.interactive ||
                !Self.containsScreenPoint(mouse,frame:host.state.frame,regions:host.regions)
        }
    }
    private func startPointerObservation() {
        guard timer == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePointer() }
        }
        let timer = Timer(timeInterval: 1 / 45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePointer() }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func stopObservationIfHidden() {
        if !hosts.values.contains(where:{ $0.panel.isVisible }) { stopPointerObservation() }
    }
    private func stopPointerObservation() {
        timer?.invalidate(); timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
    }

    // Read-only observations used by the isolated native acceptance fixture.
    func panel(_ kind: HiddenOrbPanelKind) -> NSPanel? { hosts[kind]?.panel }
    func hitRegions(_ kind: HiddenOrbPanelKind) -> [HiddenOrbHitRegion] { hosts[kind]?.regions ?? [] }
    func hitZones(_ kind: HiddenOrbPanelKind) -> [CGRect] { hitRegions(kind).map(\.rect) }
}
