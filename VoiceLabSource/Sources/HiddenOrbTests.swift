import AppKit

@MainActor enum HiddenOrbTests {
    static func run() {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "hidden orb: " + label) }
        let suite = "local.voicelab.hidden-unit." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = OrbSurface(defaults: defaults)
        check(!first.hidden, "existing users start with the original visible orb")
        first.showSettings(); first.history = true
        first.setHidden(true)
        check(first.hidden && first.drawer == nil && !first.expanded && !first.history,
              "hiding dismisses transient surfaces without stopping the session")
        let second = OrbSurface(defaults: UserDefaults(suiteName: suite)!)
        check(second.hidden, "new surface reads the persisted hidden preference")
        second.showSettings(); second.setCaptions(true)
        check(second.hidden, "explicit settings and captions cannot revoke hidden preference")
        second.setHidden(false)
        check(!OrbSurface(defaults: UserDefaults(suiteName: suite)!).hidden, "explicit show persists too")
        for screen in [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: -1366, y: 100, width: 1366, height: 768)] {
            var docking = CaptionDocking()
            let initial = docking.standaloneHeader(dock: .null, in: screen)
            check(screen.contains(initial) && initial.width == 380, "standalone fallback is bounded on offset displays")
            docking.move(by: CGPoint(x: 12, y: 3), dock: initial, screen: screen)
            docking.dropDetached()
            check(docking.floating == initial.offsetBy(dx: 12, dy: 3), "short hidden drag never magnetizes to the absent orb")
            docking.move(by: CGPoint(x: 9999, y: -9999), dock: initial, screen: screen); docking.dropDetached()
            let saved = CaptionDocking(floating: docking.floating).standaloneHeader(dock: .null, in: screen)
            check(screen.contains(saved), "persisted standalone header is clamped to its display")
            check(screen.contains(saved) && saved.height == CaptionStackLayout.headerHeight, "in-place history retains the bounded caption envelope")
        }
        let regions = [CGRect(x: 10, y: 10, width: 380, height: 40), CGRect(x: 10, y: 55, width: 380, height: 78)]
            .map { HiddenOrbHitRegion(rect: $0, corner: CaptionStackLayout.cornerRadius) }
        check(HiddenOrbPresentation.contains(CGPoint(x: 200, y: 90), regions: regions), "caption ink receives clicks")
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 200, y: 52), CGPoint(x: 200, y: 160)] {
            check(!HiddenOrbPresentation.contains(point, regions: regions), "transparent corner, gap, and empty stack pass through")
        }
        let box = CGRect(x: 0, y: 0, width: 380, height: 140)
        let oldMask = CGPath(roundedRect: box, cornerWidth: 14, cornerHeight: 14, transform: nil)
        let settings = HiddenOrbHitRegion(rect: box, corner: OrbPanelStyle.corner)
        let repair = HiddenOrbHitRegion(rect: box, corner: 13)
        let nested = HiddenOrbHitRegion(rect: box, corner: 11)
        let settingsCorner = CGPoint(x: 3, y: 7), repairCorner = CGPoint(x: 4, y: 4), nestedCorner = CGPoint(x: 3, y: 4)
        check(oldMask.contains(settingsCorner) && !settings.contains(settingsCorner), "settings/setup radius18 excludes the formerly intercepted transparent corner")
        check(!oldMask.contains(repairCorner) && repair.contains(repairCorner), "repair radius13 retains its painted corner")
        check(!oldMask.contains(nestedCorner) && nested.contains(nestedCorner), "nested radius11 retains its painted corner")
        let history = HiddenOrbHitRegion(rect: box.insetBy(dx: CaptionStackLayout.horizontalPadding, dy: 0), corner: CaptionStackLayout.cornerRadius)
        for x in [CGFloat(3), CGFloat(377)] {
            check(!history.contains(CGPoint(x: x, y: 70)), "open history horizontal padding is never interactive")
        }
        check(history.contains(CGPoint(x: 190, y: 70)), "open history painted body remains interactive")
    }
}
