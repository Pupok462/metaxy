import SwiftUI

struct OrbitVoiceMark: Shape {
    var first: Double
    var second: Double
    var animatableData: AnimatablePair<Double, Double> {
        get { .init(first, second) }
        set { first = newValue.first; second = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        Path(OrbitMark.geometry(in: rect, first: first, second: second))
    }
}

/// A speech gesture, not an audio meter or an acknowledgement of delivery.
/// The answering contour follows the same gesture 380 ms later.
struct OrbitVoiceMotion {
    static let delay = 0.38
    static let release = 0.32
    static let tail = delay + release
    private(set) var began: TimeInterval?
    private(set) var ended: TimeInterval?
    mutating func begin(at time: TimeInterval) {
        guard time.isFinite else { return }
        if began == nil || ended != nil { began = time; ended = nil }
    }
    mutating func end(at time: TimeInterval) {
        guard let began, ended == nil, time.isFinite else { return }
        ended = max(began, time)
    }
    func amount(at time: TimeInterval, lobe: Int) -> Double {
        guard let began, time.isFinite else { return 0 }
        let t = time-began-(lobe == 1 ? Self.delay : 0)
        guard t >= 0 else { return 0 }
        var envelope = 1.0
        if let ended {
            let p = min(1, max(0, (t-(ended-began))/Self.release))
            envelope = 1-p*p*(3-2*p)
        }
        // Unequal gestures make a phrase rather than a regular breathing loop.
        let local = t.truncatingRemainder(dividingBy: 4.6)
        func pulse(_ start: Double, _ duration: Double) -> Double {
            let p = (local-start)/duration
            return p > 0 && p < 1 ? pow(sin(.pi*p), 2) : 0
        }
        return envelope * (0.92*pulse(0.08, 1.2) + 0.72*pulse(1.53, 0.94) + pulse(2.68, 1.42))
    }
}

struct MetaxyVoiceSymbol: View {
    let enabled: Bool
    let speaking: Bool
    let reduced: Bool
    @State private var motion = OrbitVoiceMotion()
    @State private var running = false
    private var phase: Int { reduced ? 0 : speaking ? 2 : 1 }
    var body: some View {
        Group {
            if running {
                TimelineView(.animation(minimumInterval: 1.0/30)) { clock in
                    let t = clock.date.timeIntervalSinceReferenceDate
                    OrbitVoiceMark(first: motion.amount(at: t, lobe: 0), second: motion.amount(at: t, lobe: 1))
                        .fill(enabled ? MetaxyIdentity.activeInk : .white.opacity(0.98))
                }
            } else { OrbitMark().fill(enabled ? MetaxyIdentity.activeInk : .white.opacity(0.98)) }
        }
        .animation(reduced ? nil : .easeInOut(duration: 0.22), value: enabled)
        .task(id: phase) {
            if phase == 0 { running = false; motion = OrbitVoiceMotion(); return }
            if phase == 2 {
                motion.begin(at: Date.timeIntervalSinceReferenceDate); running = true
            } else if running {
                // Bridge brief VAD gaps; an actual phrase end still settles fully.
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                motion.end(at: Date.timeIntervalSinceReferenceDate)
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                running = false; motion = OrbitVoiceMotion()
            }
        }
    }
}

/// The idle production symbol also owns the birth and onboarding handoff.
struct OrbizHubSymbol: View {
    var width: CGFloat = 26
    var body: some View {
        MetaxyVoiceSymbol(enabled:false,speaking:false,reduced:true).frame(width:width,height:width)
            .accessibilityHidden(true).allowsHitTesting(false)
    }
}
