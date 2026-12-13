import SwiftUI

/// Shared «Metaxy» sign; only the inner voices move, leaving the glass steady.
struct NotebookOrbit: View {
    var level: Double = 0
    var live = false
    var paused = false
    var failed = false
    var outgoing = false
    var recording = false
    var markWidth: CGFloat = 26
    var activity: ActivityState? = nil
    var held = false
    var dictating = false
    var microphoneFeedback = false
    var reduceMotionPreview: Bool? = nil
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    private var reduced: Bool { reduceMotionPreview ?? systemReduced }

    var body: some View {
        let visual = ActivityOrbVisual(state: activity ?? ActivityState(.init(active: live, paused: paused,
            speaking: live && outgoing, ownVoiceOn: outgoing, recording: recording)),
            level: level, reduced: reduced, contrast: false, time: 0, held: held, dictating: dictating, microphoneFeedback: microphoneFeedback)
        ZStack {
            if (activity?.paused ?? paused) && activity?.interrupting != true {
                Image(systemName: "pause.fill")
                    .font(.system(size: markWidth * 0.60, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                MetaxyVoiceSymbol(enabled: visual.ownVoiceActive, speaking: visual.voiceSpeaking, reduced: reduced)
                .frame(width: markWidth, height: markWidth / OrbitMark.aspectRatio)
                .scaleEffect(x: activity?.interrupting == true ? 0.74 : 1,
                             y: activity?.interrupting == true ? 1.17 : 1)
                .opacity(visual.markOpacity)
            }
            if activity?.recording ?? recording {
                OrbRecordingDot(width: markWidth)
            }
        }
        .accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct OrbRecordingDot: View {
    let width: CGFloat
    var body: some View {
        Circle().fill(.white)
            .overlay(Circle().strokeBorder(.black.opacity(0.70), lineWidth: 0.9))
            .frame(width: width > 20 ? 7 : 4.5, height: width > 20 ? 7 : 4.5)
            .offset(x: width * 0.39, y: -width * 0.45)
    }
}

struct NotebookSignal: View {
    let level: Double
    let outgoing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        TimelineView(.animation(minimumInterval:1/24,paused:reduce)) { clock in
            Canvas { ctx,size in
                let t = reduce ? 0 : clock.date.timeIntervalSinceReferenceDate
                let color = outgoing ? StudioGlassPalette.mutedSignal : StudioGlassPalette.selected
                for i in 0..<11 {
                    let h = 2 + min(1,level) * (4+20*abs(sin(Double(i)*0.8+t*5)))
                    let w = size.width/12
                    let rect = CGRect(x:Double(i)*w,y:(size.height-h)/2,width:max(1,w*0.48),height:h)
                    ctx.fill(Path(roundedRect:rect,cornerRadius:w/3),with:.color(color.opacity(0.75)))
                }
            }
        }.accessibilityHidden(true)
    }
}

struct NotebookHitZones: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value.append(contentsOf:nextValue()) }
}

/// The same focused repair menu is reached from the bubble and the HUD.
struct ActivityRepairMenu: View {
    let attention: ActivityState.Attention
    let language: String
    let values: [ActivityState.Target: String]
    let action: (ActivityState.Target) -> Void
    let close: () -> Void
    private var targets: [ActivityState.Target] {
        var result: [ActivityState.Target] = [.callMicrophone, .ownMonitorOutput]
        if let target = attention.target, !result.contains(target) { result.append(target) }
        return result
    }
    static func title(_ target: ActivityState.Target) -> String {
        switch target {
        case .callMicrophone: return "Микрофон звонка"
        case .ownMonitorOutput: return "Наушники"
        case .incomingSource: return "Источник звонка"
        case .incomingTranslation: return "Перевод собеседника"
        case .ownTranslation: return "Мой перевод"
        }
    }
    static func displayValue(_ raw: String, target: ActivityState.Target) -> String {
        if target == .incomingTranslation || target == .ownTranslation,
           let failure = CallFailurePresentation(raw) { return failure.title }
        return Wire.redactSecrets(raw)
    }
    static func accessibleValue(_ raw: String, target: ActivityState.Target) -> String {
        let diagnostic = Wire.redactSecrets(raw)
        if target == .incomingTranslation || target == .ownTranslation,
           let failure = CallFailurePresentation(raw) { return failure.title + ". " + diagnostic }
        return diagnostic
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(L10n.text("Звонок")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).accessibilityLabel(L10n.text("Закрыть меню исправления"))
            }
            HStack { Text(L10n.text("Язык")); Spacer(); Text(language).foregroundStyle(.secondary) }
                .font(.system(size: 11))
            Divider().overlay(.white.opacity(0.2))
            ForEach(targets, id: \.rawValue) { target in
                let selected = target == attention.target
                Button { action(target) } label: {
                    HStack(spacing: 6) {
                        Text(L10n.text(Self.title(target))).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(L10n.text(Self.displayValue(values[target] ?? "Настроить", target: target))).foregroundStyle(.secondary).lineLimit(1)
                        if selected {
                            Image(systemName: {
                                if case .error = attention { return "exclamationmark.octagon.fill" }
                                return "exclamationmark.triangle.fill"
                            }()).foregroundStyle({ if case .error = attention { return Color.red }; return Color.yellow }())
                        }
                    }.font(.system(size: 11)).padding(.horizontal, 7).frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(selected ? 0.12 : 0)))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.white.opacity(selected ? 0.65 : 0), lineWidth: 1))
                }.buttonStyle(.plain)
                    .accessibilityLabel(L10n.text(Self.title(target)))
                    .accessibilityValue((selected ? "Требует исправления. " : "") + Self.accessibleValue(values[target] ?? "", target: target))
                    .help(L10n.text(Wire.redactSecrets(values[target] ?? "")))
            }
            Text(L10n.text(Wire.redactSecrets(attention.message ?? ""))).font(.system(size: 10)).foregroundStyle(.secondary)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }.padding(12).foregroundStyle(.white)
            .accessibilityElement(children: .contain).accessibilityLabel(L10n.text("Исправить подключение звонка"))
    }
}
extension View {
    func notebookHitZone(enabled: Bool = true) -> some View {
        background(GeometryReader { geo in
            Color.clear.preference(key:NotebookHitZones.self,value:enabled ? [geo.frame(in:.named("notebook-window"))] : [])
        })
    }
}
