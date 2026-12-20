import Foundation

struct WebSocketHealthSample {
    let connection: UUID
    let evidenceAt: Double
}

/// Monotonic, connection-scoped liveness. Sending is not proof of a live peer.
/// Only received frames and successful pong completions extend the deadline.
struct WebSocketHeartbeat {
    static let deadSeconds = 20.0
    static let slowSeconds = 5.0
    enum Poll: Equatable { case idle, ping(UUID), slow(Double), dead }
    enum Completion: Equatable { case ignored, failed, pong(seconds: Double, late: Bool) }
    private(set) var connection: UUID?
    private var startedAt = 0.0
    private var evidenceAt: Double?
    private var pending: (id: UUID, started: Double, warned: Bool)?
    var health: WebSocketHealthSample? {
        guard let connection, let evidenceAt else { return nil }
        return .init(connection: connection, evidenceAt: evidenceAt)
    }
    mutating func begin(now: Double) -> UUID {
        let id = UUID()
        connection = id; startedAt = now; evidenceAt = nil; pending = nil
        return id
    }
    mutating func stop() { connection = nil; evidenceAt = nil; pending = nil }
    mutating func received(connection id: UUID, now: Double) {
        guard connection == id else { return }
        evidenceAt = max(evidenceAt ?? startedAt, now)
    }
    mutating func poll(connection id: UUID, now: Double) -> Poll {
        guard connection == id else { return .idle }
        if now - (evidenceAt ?? startedAt) >= Self.deadSeconds {
            stop()
            return .dead
        }
        if var pending {
            if !pending.warned && now - pending.started >= Self.slowSeconds {
                pending.warned = true; self.pending = pending
                return .slow(now - pending.started)
            }
            return .idle // At most one outstanding control frame, even during long streams.
        }
        let ping = UUID()
        pending = (ping, now, false)
        return .ping(ping)
    }
    mutating func completed(connection id: UUID, ping: UUID, succeeded: Bool, now: Double) -> Completion {
        guard connection == id, let pending, pending.id == ping else { return .ignored }
        self.pending = nil
        guard succeeded else { return .failed }
        received(connection: id, now: now)
        return .pong(seconds: max(0, now - pending.started), late: pending.warned)
    }
}

/// Structured provider fields only; never infer retryability from message text.
struct ProviderSessionFailure: LocalizedError {
    let message: String
    let recovery: RecoveryReason
    let diagnostic: DiagnosticFailure
    var underlyingError: Error? = nil
    var errorDescription: String? { message }

    static func event(_ event: [String: Any], engine: VoiceEngine) -> Self? {
        guard engine.isLive || engine == .translate || engine == .openAICaptions else { return nil }
        switch event["type"] as? String {
        case "session.closed":
            let reason = event["reason"] as? String
            // Live's closed event carries a reason. Translation's documented
            // closed event has none; an unsolicited one ends an active stream.
            let retry = reason == "connection_lost" || reason == "expired" || (reason == nil && engine == .translate)
            let detail: String
            switch reason {
            case "connection_lost": detail = "потеря соединения"
            case "expired": detail = "истёк срок сеанса"
            case "close_requested": detail = "закрытие по запросу"
            case "remote_hangup": detail = "сервер завершил разговор"
            case "content": detail = "ограничение содержимого"
            default: detail = "сервер завершил сеанс"
            }
            return .init(message: "Сеанс API завершился: \(detail).", recovery: retry ? .transientNetwork : .none, diagnostic: .providerClosed)
        case "error":
            let error = event["error"] as? [String: Any] ?? [:]
            let type = error["type"] as? String
            let code = error["code"] as? String ?? ""
            let terminal: Set<String> = ["insufficient_quota", "invalid_api_key", "authentication_error", "permission_denied", "billing_hard_limit_reached", "content_policy_violation", "billing_not_active", "account_deactivated", "payment_required", "insufficient_permissions", "missing_scope", "credit_balance_exhausted", "organization_usage_limit_exceeded", "organization_spend_limit_exceeded", "project_spend_limit_exceeded", "api_key_spend_limit_exceeded"]
            let retry = type == "server_error" && !terminal.contains(code)
            return .init(message: Wire.error(event), recovery: retry ? .transientNetwork : .none, diagnostic: .providerRejected, underlyingError: CallError(Wire.error(event), providerCode: code.isEmpty ? type : code))
        default: return nil
        }
    }

    static func transport(_ error: Error, closeCode: Int) -> RecoveryReason {
        switch closeCode {
        case 1001, 1006, 1011, 1012, 1013: return .transientNetwork
        case 1000, 1002, 1003, 1007, 1008, 1009, 1010: return .none
        default: return RecoveryReason.classify(error)
        }
    }

    static func transportFailure(_ error: Error, closeCode: Int, diagnostic: DiagnosticFailure, message: String? = nil) -> Self {
        if let failure = error as? Self { return failure }
        return .init(message: message ?? error.localizedDescription, recovery: transport(error, closeCode:closeCode),
                     diagnostic:diagnostic, underlyingError:error)
    }
}
