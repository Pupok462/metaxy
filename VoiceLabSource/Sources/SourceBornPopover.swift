import AppKit
import SwiftUI

/// A source-born child keeps the button's real screen geometry, including
/// when its parent window moves. The marker never intercepts the button.
@MainActor private final class SourceBornPopoverAnchorView: NSView {
    var geometryChanged: (() -> Void)?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); geometryChanged?() }
    override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(point); geometryChanged?() }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); geometryChanged?() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    var screenRect: CGRect? {
        guard let window, window.isVisible, !window.isMiniaturized,
              !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty, !bounds.isEmpty else { return nil }
        return window.convertToScreen(convert(bounds, to: nil))
    }
}

enum SourceBornPopoverPlacement {
    static func frame(source: CGRect, size: CGSize, visibleFrame: CGRect) -> CGRect {
        let safe = visibleFrame.insetBy(dx: 8, dy: 8)
        let width = min(size.width, max(1, safe.width)), height = min(size.height, max(1, safe.height))
        let gap: CGFloat = 8
        let candidates = [
            CGRect(x: source.midX-width/2, y: source.minY-gap-height, width: width, height: height),
            CGRect(x: source.midX-width/2, y: source.maxY+gap, width: width, height: height),
            CGRect(x: source.maxX+gap, y: source.midY-height/2, width: width, height: height),
            CGRect(x: source.minX-gap-width, y: source.midY-height/2, width: width, height: height)
        ]
        return candidates.enumerated().map { rank, proposed -> (CGRect, CGFloat) in
            let rect = CGRect(x: min(max(proposed.minX,safe.minX),safe.maxX-width),
                              y: min(max(proposed.minY,safe.minY),safe.maxY-height),width: width,height: height)
            let overlap = rect.intersection(source)
            let area = overlap.isNull ? 0 : overlap.width*overlap.height
            return (rect, area*1000 + hypot(rect.minX-proposed.minX,rect.minY-proposed.minY)*0.2 + CGFloat(rank)*8)
        }.min { $0.1 < $1.1 }!.0
    }
}

@MainActor private final class SourceBornPopoverContent: ObservableObject {
    @Published var view = AnyView(EmptyView())
}

private struct SourceBornPopoverFace: View {
    @ObservedObject var content: SourceBornPopoverContent
    let size: CGSize
    var body: some View {
        content.view.frame(width:size.width,height:size.height)
            .modifier(PickerGlass(radius:14))
            .clipShape(RoundedRectangle(cornerRadius:14))
            .studioMonochrome()
    }
}

@MainActor private final class SourceBornPopoverCoordinator {
    weak var anchor: SourceBornPopoverAnchorView?
    private weak var parent: NSWindow?
    private weak var previousResponder: NSResponder?
    private var presented: Binding<Bool>?
    private var size = CGSize.zero
    private var nextContent = AnyView(EmptyView())
    private var contentNeedsUpdate = false
    private var childFrame = CGRect.zero
    private var title = ""
    private let content = SourceBornPopoverContent()
    private var presentation: HiddenOrbPresentation?
    private var observers: [NSObjectProtocol] = []
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var visibilityTimer: Timer?
    private var scheduled = false
    private var disposed = false

    func update(_ presented: Binding<Bool>, size: CGSize, content: AnyView, title: String) {
        self.presented=presented; self.size=size; nextContent=content; self.title=title
        contentNeedsUpdate=true
        schedule()
    }

    func schedule() {
        guard !disposed, !scheduled else { return }
        scheduled=true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.disposed else { return }
            self.scheduled=false; self.refresh()
        }
    }

    private func refresh() {
        guard presented?.wrappedValue == true else { hide(restoreFocus:true); return }
        guard let anchor, let source=anchor.screenRect, let window=anchor.window,
              size.width>0, size.height>0 else { dismiss(restoreFocus:false); return }
        if parent !== window { observe(window) }
        guard let screen=NSScreen.screens.first(where:{ $0.frame.contains(CGPoint(x:source.midX,y:source.midY)) }) ?? window.screen else {
            dismiss(restoreFocus:false); return
        }
        let frame=SourceBornPopoverPlacement.frame(source:source,size:size,visibleFrame:screen.visibleFrame)
        childFrame=frame
        if contentNeedsUpdate { content.view=nextContent; contentNeedsUpdate=false }
        if presentation == nil {
            presentation=HiddenOrbPresentation(contentSuppliesSurface:false) { [weak self] _, frame in
                guard let self else { return AnyView(EmptyView()) }
                return AnyView(SourceBornPopoverFace(content:self.content,size:frame.size))
            }
            presentation?.onCloseControls = { [weak self] in self?.dismiss(restoreFocus:true) }
        }
        presentation?.show(.controls,frame:frame,source:source)
        presentation?.setHitRegions([.init(rect:CGRect(origin:.zero,size:frame.size),corner:14)],for:.controls)
        presentation?.panel(.controls)?.title=title
        installInputObservation()
    }

    private func observe(_ window: NSWindow) {
        removeParentObservers()
        parent=window; previousResponder=window.firstResponder
        for name in [NSWindow.didMoveNotification,NSWindow.didResizeNotification,NSWindow.didChangeScreenNotification] {
            observers.append(NotificationCenter.default.addObserver(forName:name,object:window,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            })
        }
        for name in [NSWindow.willCloseNotification,NSWindow.didMiniaturizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName:name,object:window,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss(restoreFocus:false) }
            })
        }
    }

    private func installInputObservation() {
        guard localMonitor == nil else { return }
        localMonitor=NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.rightMouseDown,.keyDown]) { [weak self] event in
            let consumed=MainActor.assumeIsolated {
                guard let self, self.presented?.wrappedValue == true else { return false }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.dismiss(restoreFocus:true); return true }
                } else { self.dismissIfOutside(NSEvent.mouseLocation) }
                return false
            }
            return consumed ? nil : event
        }
        globalMonitor=NSEvent.addGlobalMonitorForEvents(matching:[.leftMouseDown,.rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissIfOutside(NSEvent.mouseLocation) }
        }
        // Parent orderOut and ancestor clipping have no single view callback.
        // The timer is only a lifecycle guard; motion has its shared display link.
        let timer=Timer(timeInterval:0.1,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.anchor?.screenRect == nil { self.dismiss(restoreFocus:false) }
                else { self.schedule() }
            }
        }
        visibilityTimer=timer; RunLoop.main.add(timer,forMode:.common)
    }

    private func dismissIfOutside(_ point: CGPoint) {
        guard presented?.wrappedValue == true else { return }
        if anchor?.screenRect?.contains(point) == true { return }
        if let panel=presentation?.panel(.controls), panel.isVisible,
           let face=presentation?.hitRegions(.controls).first {
            // The presentation's canvas may still include the source. Only
            // the native-size child face keeps an outside click inside.
            if HiddenOrbPresentation.containsScreenPoint(point,frame:childFrame,regions:[face]) { return }
        }
        dismiss(restoreFocus:false)
    }

    private func dismiss(restoreFocus: Bool) {
        if presented?.wrappedValue == true { presented?.wrappedValue=false }
        hide(restoreFocus:restoreFocus)
    }

    private func hide(restoreFocus: Bool) {
        let wasKey=presentation?.panel(.controls)?.isKeyWindow == true
        presentation?.hide(.controls)
        removeInputObservation()
        if restoreFocus, wasKey, let parent, parent.isVisible, parent.canBecomeKey {
            parent.makeKeyAndOrderFront(nil)
            if let previousResponder { parent.makeFirstResponder(previousResponder) }
        }
        removeParentObservers()
    }

    private func removeParentObservers() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
        parent=nil; previousResponder=nil
    }
    private func removeInputObservation() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }; localMonitor=nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }; globalMonitor=nil
        visibilityTimer?.invalidate(); visibilityTimer=nil
    }

    func dismantle() {
        disposed=true; anchor?.geometryChanged=nil
        removeParentObservers(); removeInputObservation()
        guard let presentation else { return }
        presentation.hideAll()
        self.presentation=nil
        // The parent disappearing does not cancel the shared closing spring.
        // Keep the small host alive until it retracts, then release its link.
        Task { @MainActor in
            for _ in 0..<20 {
                if presentation.panel(.controls)?.isVisible != true { break }
                try? await Task.sleep(for:.milliseconds(100))
            }
            presentation.close()
        }
    }
}

@MainActor private struct SourceBornPopoverAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let size: CGSize
    let title: String
    let content: Content
    @Environment(\.locale) private var locale
    func makeCoordinator() -> SourceBornPopoverCoordinator { SourceBornPopoverCoordinator() }
    func makeNSView(context: Context) -> SourceBornPopoverAnchorView {
        let view=SourceBornPopoverAnchorView()
        context.coordinator.anchor=view
        view.geometryChanged = { [weak coordinator=context.coordinator] in coordinator?.schedule() }
        return view
    }
    func updateNSView(_ view: SourceBornPopoverAnchorView,context: Context) {
        context.coordinator.update($isPresented,size:size,content:AnyView(content.environment(\.locale,locale)),title:title)
    }
    static func dismantleNSView(_ view: SourceBornPopoverAnchorView,coordinator: SourceBornPopoverCoordinator) {
        coordinator.dismantle()
    }
}

extension View {
    func sourceBornPopover<Content: View>(isPresented: Binding<Bool>, size: CGSize, title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        background(SourceBornPopoverAnchor(isPresented:isPresented,size:size,title:title,content:content()).allowsHitTesting(false))
    }
}
