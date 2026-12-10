import AppKit

struct InstalledCallSource: Equatable {
    let bundle: String
    let name: String
    let url: URL

    static func discover(savedBundle:String?) -> [Self] {
        var bundles = MeetingDetector.supported
        if let savedBundle, !savedBundle.hasPrefix("local.vladimir.livecalltranslator") {
            bundles.insert(savedBundle)
        }
        return bundles.sorted().compactMap { bundle in
            guard let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle),
                  let app=Bundle(url:url),app.bundleIdentifier == bundle else { return nil }
            let name=bundle == "us.zoom.xos" ? "Zoom" :
                (app.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ??
                 app.object(forInfoDictionaryKey:"CFBundleName") as? String ??
                 url.deletingPathExtension().lastPathComponent)
            return Self(bundle:bundle,name:name,url:url)
        }
    }
}

/// The catalog can contain an installed application with no process yet.
/// Capture and meeting detection continue to use only actual running Sources.
enum SourceChoice: Identifiable, Equatable {
    enum ID: Hashable {
        case automatic
        case running(pid_t)
        case installed(String)
    }

    case running(Source)
    case installed(InstalledCallSource)

    var id: ID {
        switch self {
        case .running(let source): return .running(source.id)
        case .installed(let app): return .installed(app.bundle)
        }
    }
    var name: String {
        switch self {
        case .running(let source): return source.name
        case .installed(let app): return app.name
        }
    }
    var bundle: String {
        switch self {
        case .running(let source): return source.bundle
        case .installed(let app): return app.bundle
        }
    }
    var isInstalledOnly: Bool {
        if case .installed = self {return true}
        return false
    }
    var icon: NSImage? {
        switch self {
        case .running(let source): return NSRunningApplication(processIdentifier:source.id)?.icon
        case .installed(let app): return NSWorkspace.shared.icon(forFile:app.url.path)
        }
    }

    static func catalog(running:[Source],installed:[InstalledCallSource],selected:ID?) -> [Self] {
        let runningBundles=Set(running.map(\.bundle))
        let options=running.map(Self.running) + installed.filter { !runningBundles.contains($0.bundle) }.map(Self.installed)
        func rank(_ item:Self)->Int {
            if item.id == selected {return 0}
            if item.bundle == "us.zoom.xos" {return 1}
            if MeetingDetector.supported.contains(item.bundle) {return 2}
            return 3
        }
        return options.sorted { lhs,rhs in
            let a=rank(lhs),b=rank(rhs)
            if a != b {return a<b}
            let name=lhs.name.localizedStandardCompare(rhs.name)
            if name != .orderedSame {return name == .orderedAscending}
            return lhs.bundle<rhs.bundle
        }
    }
}
