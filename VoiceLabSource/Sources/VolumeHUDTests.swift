import AppKit
import SwiftUI

@MainActor enum VolumeHUDTests {
    static func run() {
        func check(_ result: Bool, _ name: String) { SelfTests.assert(result, "own volume: " + name) }
        let suite = "local.voicelab.volume-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".json")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: archive) }
        func make() -> Interpreter { Interpreter(notebookReview: NotebookReview(archive: archive), defaults: defaults) }
        let vm = make()
        vm.ownTranslationVolume = 0.30
        check(vm.stepOwnTranslationVolume(1) == 0.35 && vm.stepOwnTranslationVolume(-1) == 0.30, "each key/wheel step changes saved level by five percentage points")
        vm.ownTranslationVolume = 0.37
        check(vm.stepOwnTranslationVolume(1) == 0.42, "existing arbitrary slider level retains exact five-point step")
        check(vm.stepOwnTranslationVolume(Int.max) == 1 && vm.stepOwnTranslationVolume(1) == 1, "upper boundary clamps without overflow")
        check(vm.stepOwnTranslationVolume(Int.min) == 0 && vm.stepOwnTranslationVolume(-1) == 0, "lower boundary clamps without overflow")
        vm.ownTranslationVolume = 0.30
        for _ in 0..<14 { _ = vm.stepOwnTranslationVolume(1) }
        check(vm.ownTranslationVolume == 1, "repeated steps reach one without floating-point drift")
        vm.ownTranslationVolume = 0.60
        vm.setMonitorDucked(true)
        check(abs(Interpreter.monitorOutputGain(vm.ownTranslationVolume, ducked: vm.monitorDucked) - 0.15) < 0.00001, "M hold remains 25 percent of saved volume")
        check(vm.stepOwnTranslationVolume(1) == 0.65 && defaults.double(forKey: "studio.monitor.volume") == 0.65, "step during M hold persists full level")
        vm.setMonitorDucked(false)
        check(vm.ownTranslationVolume == 0.65 && !vm.monitorDucked && make().ownTranslationVolume == 0.65, "release and fresh Interpreter restore saved full level")
        vm.duplex = true
        vm.toggleOwnMonitor()
        check(vm.ownTranslationVolume == 0 && make().ownTranslationVolume == 0, "M tap saves silence")
        vm.toggleOwnMonitor()
        check(vm.ownTranslationVolume == 0.65, "M tap restores previous audible level")
        vm.devices = [Device(id: 42, uid: "synthetic-output", name: "Synthetic Headphones", input: 0, output: 2, transport: 0)]
        vm.speakerUID = "synthetic-output"
        let item = SystemHUDItem.ownVolume(vm.ownTranslationVolume, device: vm.monitorDevice!.name)
        check(item.title == "Мой перевод · Synthetic Headphones" && item.subtitle.isEmpty && item.volume == 0.65 && !item.title.contains("%"), "HUD title uses selected output without visible numeric level")
        let bounds = NSRect(x: 0, y: 0, width: 390, height: 76)
        let silent = SystemHUDView.volumeBar(in: bounds, value: 0)
        let half = SystemHUDView.volumeBar(in: bounds, value: 0.5)
        let full = SystemHUDView.volumeBar(in: bounds, value: 1)
        check(silent.fill.isEmpty && half.fill.width == half.track.width / 2 && full.fill == full.track, "production bar geometry is empty at zero, half at half, full at one")
        var tracker = ActivityEventTracker(initial: vm.activitySnapshot)
        check(tracker.update(vm.activitySnapshot).isEmpty, "initial saved volume emits no startup HUD")
        _ = vm.stepOwnTranslationVolume(1)
        check(tracker.update(vm.activitySnapshot).contains(.volumeChanged(value: vm.ownTranslationVolume, device: "Synthetic Headphones")), "saved-volume event carries actual selected device")
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800)
        for side in [OrbEdge.left, .right] {
            let hub = CGPoint(x: side.wall(in: screen), y: screen.midY)
            let path = OrbHubHitRegion.clickPath(at: hub, pose: OrbEdgePose(side: side), radial: false, peek: false)
            let inside = CGPoint(x: hub.x + side.inward * 5, y: hub.y)
            let outside = CGPoint(x: hub.x + side.inward * 60, y: hub.y)
            var scroll = OrbVolumeScroll()
            func step(_ delta: CGFloat, _ point: CGPoint, visible: Bool = true, precise: Bool = false, momentum: Bool = false) -> Int {
                scroll.steps(delta: delta, precise: precise, momentum: momentum, at: 1, point: point, path: path, visible: visible)
            }
            check(step(1, inside) == 1 && step(-1, inside) == -1, side.rawValue + " real orb accepts coarse wheel both directions")
            check(step(1, outside) == 0 && step(1, inside, visible: false) == 0, side.rawValue + " transparent area and hidden orb reject scroll")
            check(step(5, inside, precise: true) == 0 && step(7, inside, precise: true) == 1, side.rawValue + " trackpad accumulates deliberate movement")
            check(step(36, inside, precise: true, momentum: true) == 0, side.rawValue + " trackpad momentum does not run away")
        }
    }
}
