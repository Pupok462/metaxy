import SwiftUI

struct CredentialLifecycleControls: View {
    @Binding var metadata: CredentialLifecycleMetadata?
    let fingerprint: String
    @State private var date = Date().addingTimeInterval(30 * 86400)
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.text(statusTitle)).font(.caption)
                .foregroundStyle(metadata?.status() == .expired ? .red : .secondary)
            if let expiry = metadata?.expiresAt {
                Text(expiry.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                Text(L10n.text(metadata?.source == .provider ? "Источник: провайдер" : "Источник: пользователь")).font(.caption2).foregroundStyle(.secondary)
            }
            if let checked = metadata?.checkedAt {
                Text(L10n.text("Последняя проверка") + ": " + checked.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                DatePicker(L10n.text("Срок действия"), selection: $date, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden().controlSize(.small)
                HStack {
                Button(L10n.text("Указать срок")) {
                    var next = metadata ?? CredentialLifecycleMetadata(fingerprint: fingerprint)
                    next.expiresAt = date; next.source = .user; next.observedAt = Date(); metadata = next
                }.accessibilityIdentifier("credential.expiry.set")
                Button(L10n.text("Очистить срок")) {
                    var next = metadata ?? CredentialLifecycleMetadata(fingerprint: fingerprint)
                    next.expiresAt = nil; next.source = nil; next.observedAt = nil; metadata = next
                }.disabled(metadata?.expiresAt == nil).accessibilityIdentifier("credential.expiry.clear")
                }
            }.buttonStyle(.borderless)
        }.onAppear { if let expiry = metadata?.expiresAt { date = expiry } }
    }
    private var statusTitle: String {
        switch metadata?.status() ?? .unknown {
        case .unknown: return "Срок действия неизвестен"
        case .future: return "Срок действия указан"
        case .soon: return "Срок скоро истекает"
        case .expired: return "Указанный срок истёк"
        }
    }
}
