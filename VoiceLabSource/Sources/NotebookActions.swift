import AppKit
import SwiftUI

@MainActor enum OwnVolumeAction {
    static func step(_ steps: Int, vm: Interpreter, hud: SystemHUD? = nil) {
        guard steps != 0 else { return }
        let hud = hud ?? .shared
        let value = vm.stepOwnTranslationVolume(steps)
        // An unavailable route is represented by the existing attention HUD.
        // Repeat at a boundary still refreshes the volume HUD's 1.2s lifetime.
        if vm.monitorUnavailable { hud.dismiss(.volume) }
        else { hud.showVolume(value, device: vm.monitorDevice?.name ?? "Выход не выбран") }
    }
}

/// Stable action mapping shared by the wheel and offline contract probes.
enum WheelAction: String, CaseIterable {
    case ownVoice, captions, language, dictation, settings
    init?(_ control: OrbControl) { self.init(rawValue: control.rawValue) }
    var title: String {
        switch self {
        case .ownVoice: return "Мой голос"
        case .captions: return "Субтитры"
        case .language: return "Язык"
        case .dictation: return "Диктовка"
        case .settings: return "Настройки"
        }
    }
    func hint(ownVoiceOn: Bool, captionsOn: Bool, dictating: Bool) -> String {
        switch self {
        case .ownVoice: return ownVoiceOn ? "Выключить перевод моего голоса" : "Включить перевод моего голоса"
        case .captions: return captionsOn ? "Скрыть субтитры" : "Показать субтитры"
        case .language: return "Выбрать языки"
        case .dictation: return dictating ? "Остановить диктовку" : "Начать диктовку"
        case .settings: return "Открыть настройки"
        }
    }
    @MainActor func perform(on vm: Interpreter, languages: () -> Void = {}, settings: () -> Void) {
        switch self {
        case .ownVoice: vm.toggleNotebookTranslation()
        case .captions: _ = vm.toggleIncomingMode(.captions)
        case .language: languages()
        case .dictation: vm.toggleDictation()
        case .settings: settings()
        }
    }
}

private final class NotebookPressState: ObservableObject { @Published var held = false }

/// The same surface receives both edges of a press, including a release outside
/// the button. Removing a drawer also ends its gesture.
struct NotebookHold<Content: View>: View {
    var enabled: Bool
    var title: String
    var hint: String
    var begin: () -> Void
    var end: () -> Void
    var onRelease: ((Bool) -> Void)? = nil
    @ViewBuilder var content: (Bool) -> Content
    @StateObject private var press = NotebookPressState()
    @FocusState private var keyboardFocus: Bool
    @GestureState private var tracking = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func start() {
        guard enabled && !press.held else { return }
        press.held = true
        begin()
    }

    private func release(completed: Bool = false) {
        guard press.held else { return }
        press.held = false
        if let onRelease { onRelease(completed) }
        else { end() }
    }

    var body: some View {
        content(press.held)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).updating($tracking) { _, value, _ in value = true }
                .onChanged { _ in
                    start()
                }.onEnded { _ in release(completed:true) })
            .onChange(of:tracking) { _, active in if !active { release() } }
            .focusable(enabled || press.held).focused($keyboardFocus)
            .onKeyPress(.space,phases:[.down,.up]) { key in
                if key.phase == .up { release(completed:true) }
                else { start() }
                return .handled
            }
            .onChange(of:keyboardFocus) { _, focused in if !focused { release() } }
            .onDisappear { release() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.willSleepNotification)) { _ in release() }
            .disabled(!enabled && !press.held)
            .help(L10n.text(hint))
            .animation(reduceMotion ? nil : .easeOut(duration:0.12),value:press.held)
            .accessibilityElement(children:.ignore).accessibilityLabel(L10n.text(title))
            .accessibilityAddTraits(.isButton).accessibilityValue(L10n.text(press.held ? "Удерживается" : "Отпущено"))
            .accessibilityHint(L10n.text(hint))
            .accessibilityAction {
                if press.held { release() }
                else { start(); release(completed:true) }
            }
    }
}

@MainActor
private struct ShortcutBadge: View {
    @ObservedObject var shortcuts: ShortcutConfiguration
    let action: ShortcutAction
    var body: some View {
        if let chord = shortcuts.display(action) {
            let unavailable = shortcuts.installed && !shortcuts.isAvailable(action)
            Text(chord)
                .font(.system(size:10,weight:.medium,design:.monospaced))
                .lineLimit(1).fixedSize()
                .foregroundStyle(.secondary)
                .strikethrough(unavailable)
                .padding(.horizontal,4).padding(.vertical,2)
                .background(.primary.opacity(0.055), in:RoundedRectangle(cornerRadius:4))
                .help(L10n.text(unavailable ? "Сочетание недоступно" : chord))
        }
    }
}

@MainActor
struct OwnTranslationControl: View {
    @ObservedObject var vm: Interpreter
    var shortcuts: ShortcutConfiguration?
    var compact = false
    var alwaysShowSlider = false
    private var showsSlider: Bool { alwaysShowSlider || vm.showsOwnMonitorSlider }
    private var routeHint: String {
        if vm.monitorUnavailable { return "Выход недоступен" }
        return vm.monitorDevice?.name ?? "Выбери аудиовыход"
    }
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Button(action:vm.toggleOwnMonitor) {
                HStack(spacing:7) {
                    Image(systemName:vm.monitorDucked && vm.ownTranslationVolume > 0 ? "speaker.wave.1" : vm.ownTranslationVolume > 0 ? "headphones" : "speaker.slash").frame(width:17)
                    Text(L10n.text(compact ? "Свой перевод" : "Слышать свой перевод"))
                        .font(compact ? .system(size:12,weight:.medium) : .callout)
                    Spacer(minLength:1)
                    if !showsSlider {
                        Text(L10n.text(vm.ownTranslationVolume.formatted(.percent))).font(.caption2.monospacedDigit())
                    }
                    if let shortcuts { ShortcutBadge(shortcuts:shortcuts,action:.ownMonitor) }
                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(L10n.text("Слышать свой перевод"))
            .accessibilityValue(L10n.text(vm.ownTranslationVolume.formatted(.percent)))
            .help(L10n.format("Нажми для тишины или возврата громкости. Держи горячую клавишу, чтобы временно приглушить звук. Выход: {0}", routeHint))
            if showsSlider {
                OwnMonitorLevel(vm:vm)
            }
        }.disabled(!vm.duplex)
    }
}

@MainActor
private struct OwnMonitorLevel: View {
    @ObservedObject var vm: Interpreter
    var body: some View {
        VStack(alignment:.leading, spacing:3) {
            HStack(spacing:6) {
                Slider(value:Binding(get:{ vm.ownTranslationVolume },set:{ vm.ownTranslationVolume = ($0*100).rounded()/100 }),in:0...1)
                    .labelsHidden().controlSize(.small)
                    .accessibilityLabel(L10n.text("Громкость своего перевода"))
                    .accessibilityValue(L10n.text(vm.ownTranslationVolume.formatted(.percent)))
                Text(L10n.text(vm.ownTranslationVolume.formatted(.percent)))
                    .font(.caption2.monospacedDigit()).frame(width:35,alignment:.trailing)
                    .accessibilityHidden(true)
            }.help(L10n.text("Громкость своего перевода в наушниках или динамиках"))
            if vm.ownTranslationVolume > 0 && (vm.monitorDevice == nil || vm.monitorUnavailable) {
                Text(L10n.text(vm.monitorUnavailable ? "Выход недоступен" : "Выбери аудиовыход")).font(.caption2).foregroundStyle(StudioGlassPalette.warning)
            }
        }
    }
}

/// Inline volume adjustment shares the card's visual grid. The complete track
/// is clickable and draggable, including when the outgoing translation is off.
private struct CallVolumeSlider: View {
    @Binding var value: Double
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool

    private func adjust(_ delta: Double) {
        guard enabled else { return }
        value = min(1, max(0, ((value + delta) * 100).rounded() / 100))
    }

    var body: some View {
        GeometryReader { geometry in
            let knob: CGFloat = 13
            let travel = max(1, geometry.size.width - knob)
            let current = CGFloat(min(1, max(0, value)))
            ZStack(alignment:.leading) {
                Capsule().fill(.white.opacity(0.18))
                    .frame(height:4).padding(.horizontal,knob/2)
                Capsule().fill(.white.opacity(value > 0 ? 0.82 : 0))
                    .frame(width:travel*current,height:4).offset(x:knob/2)
                Circle().fill(Color(white:value == 0 ? 0.72 : 0.96))
                    .overlay { Circle().strokeBorder(.white.opacity(focused ? 0.85 : 0.24),lineWidth:0.6) }
                    .shadow(color:.black.opacity(0.22),radius:1,y:1)
                    .frame(width:knob,height:knob).offset(x:travel*current)
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { gesture in
                guard enabled else { return }
                let fraction = min(1, max(0, (gesture.location.x-knob/2)/travel))
                value = (Double(fraction)*100).rounded()/100
            })
        }
        .frame(minWidth:44).frame(height:20)
        .focusable(enabled).focused($focused)
        .onKeyPress(.leftArrow) { adjust(-0.05); return .handled }
        .onKeyPress(.rightArrow) { adjust(0.05); return .handled }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(L10n.text("Громкость своего перевода"))
        .accessibilityValue(L10n.text(value.formatted(.percent)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(0.05)
            case .decrement: adjust(-0.05)
            @unknown default: break
            }
        }
    }
}

@MainActor
struct NotebookActions: View {
    @ObservedObject var vm: Interpreter
    @ObservedObject var shortcuts: ShortcutConfiguration
    let onCaptionSelection: () -> Void
    @ObservedObject var navigation: StudioInterfaceState

    private func symbol(_ name: String, size: CGFloat = 17) -> some View {
        Image(systemName:name).font(.system(size:size,weight:.regular))
            .frame(width:24).accessibilityHidden(true)
    }
    private func sectionTitle(_ title: String) -> some View {
        Text(L10n.text(title)).font(.system(size:12,weight:.semibold))
            .foregroundStyle(.secondary).padding(.leading,4)
            .frame(height:15,alignment:.leading).accessibilityAddTraits(.isHeader)
    }
    private var rule: some View {
        Rectangle().fill(.white.opacity(0.16)).frame(height:0.5).padding(.horizontal,10)
            .accessibilityHidden(true)
    }
    private func toggle(_ binding: ShortcutAction, icon: String, title: String, on: Bool,
                        enabled: Bool, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get:{ on },set:{ _ in action() })) {
            HStack(spacing:9) {
                symbol(icon)
                Text(L10n.text(title)).font(.system(size:12.5,weight:.medium)).lineLimit(1)
                Spacer(minLength:2)
                ShortcutBadge(shortcuts:shortcuts,action:binding)
            }
        }
        .toggleStyle(VoiceSettingSwitchStyle(compact:true))
        .frame(height:34)
        .disabled(!enabled)
        .modifier(SpeechRowHighlight(active:on))
        .accessibilityLabel(L10n.text(title))
        .accessibilityValue(L10n.text(on ? "Включено" : "Выключено"))
    }

    private var translationCard: some View {
        let active = vm.outgoingMode == .translation || vm.notebookInterrupting
        return VStack(spacing:0) {
            NotebookHold(enabled:vm.callTranslationGestureAvailable,
                         title:"Перевод моего голоса",hint:vm.callTranslationHint,
                         begin:{ navigation.modeFeedback = vm.beginCallTranslationPress() },
                         end:{},onRelease:{ completed in
                             if let feedback = vm.endCallTranslationPress(completed:completed) {
                                 navigation.modeFeedback = feedback
                             }
                         }) { held in
                HStack(spacing:8) {
                    symbol("waveform",size:20)
                    VStack(alignment:.leading,spacing:3) {
                        Text(L10n.format("Перевод → {0}", vm.outTarget.uppercased()))
                            .font(.system(size:14,weight:.semibold)).lineLimit(1)
                        Text(L10n.text(vm.callTranslationHint))
                            .font(.system(size:10.5)).foregroundStyle(.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength:1)
                    ShortcutBadge(shortcuts:shortcuts,action:.outgoing)
                    Text(L10n.text(vm.callTranslationStatus))
                        .font(.system(size:10,weight:.semibold))
                        .foregroundStyle(active ? .white : .secondary)
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .frame(width:60,height:18)
                        .background(.white.opacity(active ? 0.15 : 0.055),in:Capsule())
                }
                .padding(.horizontal,9)
                .frame(height:46)
                .modifier(SpeechRowHighlight(active:held || active))
            }
            rule
            HStack(spacing:7) {
                symbol(vm.ownTranslationVolume > 0 ? "speaker.wave.2" : "speaker.slash",size:15)
                Text(L10n.text("Слышать себя")).font(.system(size:11)).fixedSize()
                CallVolumeSlider(value: Binding(get:{ vm.ownTranslationVolume },
                    set:{ vm.ownTranslationVolume = $0 }))
                Text(L10n.text(String(Int((vm.ownTranslationVolume * 100).rounded())) + "%"))
                    .font(.system(size:11,weight:.medium).monospacedDigit())
                    .frame(width:32,alignment:.trailing)
            }
            .padding(.horizontal,9).frame(height:36)
            .disabled(!vm.duplex)
            .help(L10n.text(vm.monitorUnavailable ? "Выход прослушивания недоступен" : "Громкость своего перевода в наушниках. 0% — тишина."))
        }
        .modifier(SpeechGlassBlock(active:active,emphasized:true))
    }

    private var interruptCard: some View {
        let available = vm.notebookInterruptAvailable
        return NotebookHold(enabled:available,title:"Перебить",hint:"Постоянный перевод: удерживай для своего голоса. Ручной: нажми для сброса очереди.",
                            begin:{
                                navigation.modeFeedback = nil
                                vm.beginNotebookInterrupt()
                            },end:{ vm.endNotebookInterrupt() }) { held in
            HStack(spacing:9) {
                symbol("mic",size:18)
                VStack(alignment:.leading,spacing:2) {
                    Text(L10n.text("Перебить")).font(.system(size:13,weight:.medium))
                    if available {
                        Text(L10n.text(vm.callInterruptHint))
                            .font(.system(size:10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength:2)
                ShortcutBadge(shortcuts:shortcuts,action:.interruptOriginal)
                Image(systemName:"arrow.uturn.backward")
                    .font(.system(size:17,weight:.medium)).frame(width:24)
            }
            .padding(.horizontal,9).frame(height:41)
            .opacity(available ? 1 : 0.42)
            .modifier(SpeechRowHighlight(active:held || vm.notebookInterrupting))
        }
        .modifier(SpeechGlassBlock(active:vm.notebookInterrupting))
    }

    var body: some View {
        let incomingReady = !vm.translationPaused && !vm.switchingModels
        VStack(alignment:.leading,spacing:8) {
            VStack(alignment:.leading,spacing:4) {
                sectionTitle("Собеседник")
                VStack(spacing:0) {
                    toggle(.captions,icon:"captions.bubble",title:"Субтитры",on:vm.subtitlesEnabled,enabled:incomingReady) {
                        if vm.toggleIncomingMode(.captions) {
                            navigation.modeFeedback=nil
                            onCaptionSelection()
                        } else { navigation.modeFeedback=vm.notice }
                    }
                    rule
                    toggle(.incoming,icon:"headphones",title:"Перевод в наушниках",on:vm.listeningMode.playsAudio,enabled:incomingReady) {
                        navigation.modeFeedback = vm.toggleIncomingMode(.voice) ? nil : vm.notice
                    }
                }
                .modifier(SpeechGlassBlock())
            }
            VStack(alignment:.leading,spacing:4) {
                sectionTitle("Мой голос")
                translationCard
            }
            interruptCard
        }
    }
}
