import SwiftUI

/// Pure visual projection. Feature state lives in the hub and controls, never in floating beads.
struct ActivityOrbVisual: Equatable {
    enum Tone: Equatable { case normal, warning, error }
    enum Drop: String, CaseIterable { case captions, peerVoice, ownVoice, dictation
        var symbol: String {
            switch self { case .captions: return "captions.bubble"; case .peerVoice: return "speaker.wave.2.fill"; case .ownVoice: return "waveform"; case .dictation: return "mic.fill" }
        }
    }
    let state: ActivityState
    let level: Double
    let reduced: Bool
    let contrast: Bool
    let time: TimeInterval
    var held = false
    var dictating = false
    var microphoneFeedback = false
    func symbol(for drop: Drop) -> String { held && drop == .ownVoice ? "command" : drop.symbol }
    var tone: Tone {
        switch state.attention { case .none: return .normal; case .needsAction: return .warning; case .error: return .error }
    }
    var color: Color { tone == .error ? .red : tone == .warning ? .yellow : .white }
    var symbol: String { tone == .error ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill" }
    var amplitude: CGFloat { !reduced && state.speaking && level.isFinite ? CGFloat(min(1, max(0, level))) : 0 }
    var scale: CGSize {
        let squeeze: CGFloat = state.interrupting ? (reduced ? 0.28 : 0.28 + 0.025 * sin(time * 9)) : tone == .error ? 0.06 : 0
        return CGSize(width: 1 - squeeze, height: 1 + squeeze * 0.6)
    }
    var ownVoiceActive: Bool {
        guard state.ownVoiceOn, !state.paused, !state.interrupting else { return false }
        if case .error(let reason, _) = state.attention,
           reason == .outgoingFailed || reason == .sharedLoopbackBlocked { return false }
        return true
    }
    // Local motion and translation readiness are independent; only readiness turns the sign blue.
    var markOpacity: Double { ownVoiceActive || dictating || microphoneFeedback ? 1 : 0.7 }
    /// Level gates own speech only; it never sets deformation or gesture speed.
    var voiceSpeaking: Bool {
        !reduced && !state.paused && !state.interrupting && level.isFinite && level > 0.02 &&
            (microphoneFeedback || (ownVoiceActive && state.speaking))
    }
    var voiceInk: Color { ownVoiceActive ? MetaxyIdentity.activeInk : .white.opacity(0.98) }
    // Kept as an empty projection for geometry/fixture compatibility.
    var bob: CGFloat { 0 }
    var drops: [Drop] { [] }
    var accessibilityValue: String {
        var values: [String] = []
        if let message = state.attention.message { values.append(message) }
        if state.interrupting { values.append("Перебивание, перевод на паузе") }
        else if state.speaking { values.append("Говорю") }
        if state.captionsOn { values.append("Субтитры включены") }
        if state.peerVoiceOn { values.append("Голос собеседника включён") }
        if state.ownVoiceOn { values.append(held ? "Мой перевод, пока удерживаю команду" : "Мой перевод включён") }
        if dictating { values.append("Диктовка включена") }
        if state.recording { values.append("Идёт запись") }
        return values.isEmpty ? (state.active ? "Звонок идёт" : "Остановлен") : values.joined(separator: ". ")
    }
}

enum ActivityOrbGeometry {
    struct Layout: Equatable {
        var attention = CGRect.null
        var drops: [CGRect] = []
        var envelope: CGRect {
            drops.reduce(attention) { $0.union($1) }.insetBy(dx: -5, dy: -5)
        }
    }
    static let menuSize = CGSize(width: 292, height: 226)
    /// All coordinates are screen/AppKit, including near physical display corners.
    static func layout(hub: CGPoint, radius: CGFloat, screen: CGRect, visual: ActivityOrbVisual,
                       menu: Bool, avoiding: [CGRect] = []) -> Layout {
        let source = CGRect(x: hub.x-radius, y: hub.y-radius, width: radius*2, height: radius*2)
        var result = Layout()
        if menu && visual.state.attention != .none {
            result.attention = StickyOrbGeometry.panel(size: menuSize, around: source, in: screen, gap: 12, avoiding: avoiding)
        }
        return result
    }
    static func deform(_ rect: CGRect, scale: CGSize) -> CGRect {
        CGRect(x: rect.midX-rect.width*scale.width/2, y: rect.midY-rect.height*scale.height/2,
               width: rect.width*scale.width, height: rect.height*scale.height)
    }
}
