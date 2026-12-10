import SwiftUI

enum ControlHealth: Equatable {
    case normal, delayed, failed
    static func current(active: Bool, failed: Bool, queue: Double, sending: Double, original: Double) -> Self {
        guard active else { return .normal }
        if failed { return .failed }
        return CallDelayPolicy.isDelayed(outputQueue: queue, pendingSend: sending, originalQueue: original) ? .delayed : .normal
    }
    var color: Color { self == .delayed ? Color(white: 0.75) : .white }
    var symbol: String { self == .failed ? "exclamationmark.octagon.fill" : "clock.fill" }
    var hint: String { self == .failed ? "Сбой" : self == .delayed ? "Задержка" : "" }
}
