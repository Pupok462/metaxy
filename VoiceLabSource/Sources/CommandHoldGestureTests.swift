import Foundation

enum CommandHoldGestureTests {
    static func run() {
        let check = SelfTests.assert
        var gesture = CommandHoldGesture()
        check(gesture.update(command: true, now: 1) == nil && gesture.update(command: false, now: 1.1) == .tap,
              "command hold: short bare Command release toggles continuous translation")
        check(gesture.update(command: false, now: 1.2) == nil,
              "command hold: repeated release never duplicates a tap")
        _ = gesture.update(command: true, now: 2)
        check(gesture.update(command: true, now: 2.25) == .begin && gesture.isHeld, "command hold: bare Command starts after dwell")
        check(gesture.update(command: true, now: 2.5) == nil, "command hold: repeated flag samples do not duplicate start")
        check(gesture.update(command: false, now: 3) == .end && !gesture.isHeld, "command hold: physical release ends hold")
        _ = gesture.update(command: true, now: 4)
        _ = gesture.update(command: true, keyDown: true, now: 4.1)
        check(gesture.update(command: true, now: 4.8) == nil, "command hold: ordinary Command chord cannot start a late hold")
        check(gesture.update(command: false, now: 5) == nil,
              "command hold: Command chord release never toggles continuous translation")
        _ = gesture.update(command: true, otherModifier: true, now: 6)
        check(gesture.update(command: true, now: 7) == nil, "command hold: modified chords remain suppressed until Command release")
        check(gesture.update(command: false, now: 8) == nil,
              "command hold: modified chord release never emits a tap")
        _ = gesture.update(command: true, now: 9)
        _ = gesture.update(command: true, now: 9.25)
        check(gesture.update(command: true, keyDown: true, now: 9.3) == .end, "command hold: a chord during hold ends temporary translation")
        _ = gesture.update(command: false, now: 10)
        _ = gesture.update(command: true, now: 11)
        _ = gesture.update(command: true, now: 11.25)
        check(gesture.cancel() == .end && gesture.cancel() == nil && gesture.update(command: true, now: 12) == nil,
              "command hold: focus or sleep cancellation ends once and cannot restart until release")
        check(gesture.update(command: false, now: 12.1) == nil,
              "command hold: cancelled hold release cannot become a tap")
        _ = gesture.update(command: true, now: 13)
        check(gesture.cancel() == nil && gesture.update(command: false, now: 13.1) == nil,
              "command hold: focus or sleep cancellation suppresses a pending tap")
        _ = gesture.update(command: true, now: 14)
        check(gesture.update(command: false, now: 14.3) == nil,
              "command hold: delayed event loop cannot misclassify a long press as a tap")
        _ = gesture.update(command: true, now: 15)
        check(gesture.update(command: false, keyDown: true, now: 15.1) == nil,
              "command hold: key event at release cannot toggle translation")
        _ = gesture.update(command: true, now: 16)
        _ = gesture.cancel() // A registered Carbon shortcut may consume keyDown.
        check(gesture.update(command: true, now: 16.3) == nil && gesture.update(command: false, now: 16.4) == nil,
              "command hold: registered shortcut cancels pending Command without a second action on release")
    }
}
