import SwiftUI

/// The notification opens these details alongside the existing repair controls.
struct ActivityProblemDetails: View {
    let attention: ActivityState.Attention
    var reconnect: (() -> String)? = nil
    @State private var reconnectFeedback: String?
    var body: some View {
        if let item = SystemHUDItem.attention(attention) {
            VStack(alignment: .leading, spacing: 5) {
                Label(L10n.text(item.title), systemImage: item.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(item.tone == .error ? Color.red : .orange)
                Text(L10n.text(Wire.redactSecrets(attention.message ?? item.subtitle)))
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let reconnect {
                    Button(L10n.text("Переподключить перевод")) { reconnectFeedback = reconnect() }
                        .buttonStyle(.bordered)
                    if let reconnectFeedback {
                        Text(L10n.text(Wire.redactSecrets(reconnectFeedback)))
                            .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
