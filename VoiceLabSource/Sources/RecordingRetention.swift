import Foundation

/// Zero disables automatic removal. Existing installations keep their 30-day window.
enum RecordingRetention: Int, CaseIterable, Identifiable {
    case week = 7, fortnight = 14, month = 30, quarter = 90, year = 365, forever = 0
    static let storageKey = "voiceLab.recordings.retentionDays"
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .week: return "7 дней"
        case .fortnight: return "14 дней"
        case .month: return "30 дней"
        case .quarter: return "90 дней"
        case .year: return "1 год"
        case .forever: return "Не удалять"
        }
    }
    static func stored(in defaults: UserDefaults = .standard) -> Self {
        guard let value = defaults.object(forKey: storageKey) else { return .month }
        // An unreadable policy must not accidentally enable deletion.
        guard let days = value as? Int, let policy = Self(rawValue: days) else { return .forever }
        return policy
    }
    func persist(in defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.storageKey) }
}
