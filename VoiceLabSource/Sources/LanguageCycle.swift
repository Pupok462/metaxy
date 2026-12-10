import Foundation

struct MeetingLanguagePair: Codable, Equatable, Hashable {
    let mine: String
    let peer: String
    var reversed: Self { Self(mine: peer, peer: mine) }
    var isSupported: Bool {
        let codes = Set(MeetingLanguageDirection.catalog.map(\.0))
        return codes.contains(mine) && codes.contains(peer)
    }
}

enum FavoriteLanguagePairs {
    static let storageKey = "voiceLab.favoriteLanguagePairs.v1"

    static func normalized(_ pairs: [MeetingLanguagePair], current: MeetingLanguagePair) -> [MeetingLanguagePair] {
        var result: [MeetingLanguagePair] = []
        for pair in pairs where pair.isSupported && !result.contains(pair) { result.append(pair) }
        if result.isEmpty {
            for pair in [current, current.reversed] where pair.isSupported && !result.contains(pair) { result.append(pair) }
        }
        return result
    }

    static func load(from defaults: UserDefaults, current: MeetingLanguagePair) -> [MeetingLanguagePair] {
        let saved = defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode([MeetingLanguagePair].self, from: $0) } ?? []
        return normalized(saved, current: current)
    }

    static func save(_ pairs: [MeetingLanguagePair], to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(pairs) { defaults.set(data, forKey: storageKey) }
    }

    static func next(after current: MeetingLanguagePair, in favorites: [MeetingLanguagePair]) -> MeetingLanguagePair? {
        guard !favorites.isEmpty else { return nil }
        guard let index = favorites.firstIndex(of: current) else { return favorites[0] }
        return favorites[(index + 1) % favorites.count]
    }
}

/// Both old streams close before either replacement can send audio. The
/// recording capture is independent and deliberately absent from this driver.
@MainActor struct LanguageStreamDriver {
    var closeIncoming: () -> Void
    var closeOutgoing: () -> Void
    var openOutgoing: () -> Void
    var openIncoming: () -> Void
    var canSwitchLive: ((Direction) -> Bool)? = nil

    func replace(incoming: Bool, outgoing: Bool, apply: () -> Void) {
        if incoming { closeIncoming() }
        if outgoing { closeOutgoing() }
        apply()
        if outgoing { openOutgoing() }
        if incoming { openIncoming() }
    }
}
