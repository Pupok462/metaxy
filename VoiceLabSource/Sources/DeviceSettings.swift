import AVFoundation
import SwiftUI

enum DeviceRoute: Int, CaseIterable, Identifiable {
    case microphone, listening, call
    var id: Self { self }
    var title: String {
        switch self {
        case .microphone: return "Микрофон"
        case .listening: return "Звук"
        case .call: return "Голос в звонке"
        }
    }
    var icon: String {
        switch self {
        case .microphone: return "mic"
        case .listening: return "headphones"
        case .call: return "phone.arrow.up.right"
        }
    }
    @MainActor func devices(_ vm: Interpreter) -> [Device] {
        switch self {
        case .microphone: return vm.mics
        case .listening: return vm.speakers
        case .call: return vm.virtuals
        }
    }
    @MainActor func selected(_ vm: Interpreter) -> String {
        switch self {
        case .microphone: return vm.micUID
        case .listening: return vm.speakerUID
        case .call: return vm.virtualUID
        }
    }
    @MainActor func automatic(_ vm: Interpreter) -> Bool {
        self == .microphone ? vm.autoMic : (self == .listening && vm.autoSpeaker)
    }
    @MainActor func summary(_ vm: Interpreter) -> String {
        if self == .call && !vm.duplex { return L10n.text("Через приложение звонка") }
        let name = devices(vm).first { $0.uid == selected(vm) }?.name ?? L10n.text("Нет устройства")
        return automatic(vm) ? L10n.text("Авто · ") + name : name
    }
}

private final class SettingsRowHover: ObservableObject {
    @Published var active = false
}

struct SettingsGlassAction: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(prominent ? SettingsPanelStyle.bodyFont.weight(.semibold) : SettingsPanelStyle.fieldFont)
            .padding(.horizontal, prominent ? 12 : 16)
            .frame(minHeight: prominent ? SettingsPanelStyle.controlRow : 28)
            .background(StudioGlassPalette.icon.opacity(prominent ? (configuration.isPressed ? 0.25 : 0.15) : (configuration.isPressed ? 0.20 : 0.07)),
                        in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9).strokeBorder(StudioGlassPalette.icon.opacity(prominent ? 0.20 : 0.55), lineWidth: 0.8)
            }
            .opacity(!enabled && prominent ? 0.55 : 1)
    }
}

struct SettingsRow: View {
    let title: String
    let icon: String
    var value = ""
    var secondary = false
    var stacked = false
    var expanded = false
    var disclosure: Bool? = nil
    var guided = false
    var translateTitle = true
    var translateValue = true
    var displayTitle: String { translateTitle ? L10n.text(title) : title }
    var displayValue: String { translateValue ? L10n.text(value) : value }
    let action: () -> Void
    @StateObject private var hover = SettingsRowHover()
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 15, weight: .regular)).frame(width: 21).foregroundStyle(guided ? MetaxyIdentity.activeInk : StudioGlassPalette.icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle).font(SettingsPanelStyle.bodyFont).lineLimit(1)
                    if stacked {
                        Text(displayValue).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.layoutPriority(1)
                Spacer(minLength: 4)
                if !stacked && !value.isEmpty { Text(displayValue).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                Image(systemName: disclosure.map { $0 ? "chevron.up" : "chevron.down" } ?? "chevron.right")
                    .font(.caption2).foregroundStyle(.secondary)
            }.modifier(OrbPickerRow(height: stacked ? SettingsPanelStyle.stackedRow : SettingsPanelStyle.row,
                                    hovered: hover.active || expanded))
            .background(MetaxyIdentity.activeInk.opacity(guided ? 0.16 : 0),in:RoundedRectangle(cornerRadius:6))
        }.buttonStyle(.plain).foregroundStyle(guided ? MetaxyIdentity.activeInk : secondary ? Color.secondary : .primary)
            .uiSmokeTarget(title)
            .onHover { hover.active = $0 }.help([displayTitle, displayValue].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

struct SettingsIndex: View {
    @Environment(\.firstLaunchTarget) private var firstLaunchTarget
    @ObservedObject var vm: Interpreter
    var preview = false
    let open: (StudioSection) -> Void
    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(title: "Подключения", icon: "square.3.layers.3d", guided: firstLaunchTarget == .modelCenter) { open(.models) }
                .firstLaunchAnchor("settings.models")
                .disabled(firstLaunchTarget != nil && firstLaunchTarget != .modelCenter)
            rowSeparator
            SettingsRow(title: "Устройства", icon: "headphones") { open(.routes) }
                .firstLaunchAnchor("settings.devices").disabled(firstLaunchTarget != nil)
            rowSeparator
            SettingsRow(title: "Запись и обработка", icon: "waveform") { open(.records) }.disabled(firstLaunchTarget != nil)
            rowSeparator
            SettingsRow(title: "Горячие клавиши", icon: "keyboard") { open(.shortcuts) }.disabled(firstLaunchTarget != nil)
            rowSeparator
            SettingsRow(title: "Язык приложения", icon: "globe", value: L10n.language.nativeName, translateValue: false) { open(.appLanguage) }.disabled(firstLaunchTarget != nil)
            if !preview {
                Divider().padding(.horizontal, 8).padding(.vertical, 2)
                SettingsRow(title: "Готовность к звонку", icon: "checklist") { open(.readiness) }
                    .firstLaunchAnchor("settings.readiness").disabled(firstLaunchTarget != nil)
            }
        }.padding(.horizontal, preview ? 1 : SettingsPanelStyle.contentInset)
    }

    private var rowSeparator: some View {
        Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5)
            .padding(.leading, 38).padding(.trailing, 8)
    }
}

private final class DevicePickerState: ObservableObject {
    @Published var route: DeviceRoute?
    @Published var hovered: String?
    @Published var testedUID: String?
    @Published var outputStatus = ""
    @Published var heights: [DeviceRoute: CGFloat] = [:]
}

struct DeviceSettings: View {
    @ObservedObject var vm: Interpreter
    var activeRoute: DeviceRoute?
    var openAttached: ((DeviceRoute) -> Void)?
    var shortcuts: ShortcutConfiguration?
    @StateObject private var picker = DevicePickerState()

    private let routes: [DeviceRoute] = [.microphone, .listening]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(routes) { route in
                SettingsRow(title: route.title, icon: route.icon, value: route.shortSummary(vm), stacked: true,
                            expanded: route == (activeRoute ?? picker.route), translateValue: false) {
                    if let openAttached { openAttached(route) } else { picker.route = route }
                }
                .accessibilityValue(route.summary(vm))
                .sourceBornPopover(isPresented: Binding(get: { picker.route == route }, set: { if !$0 { picker.route = nil } }),
                                   size: CGSize(width: CallSourcePicker.width, height: picker.heights[route] ?? 300),
                                   title: L10n.text(route.title)) {
                    DeviceRoutePanel(vm: vm, route: route, close: { picker.route = nil },
                        reportHeight: { if picker.heights[route] != $0 { picker.heights[route] = $0 } },
                        shortcuts: shortcuts).frame(width: CallSourcePicker.width)
                }
                Divider().padding(.horizontal, 8)
            }
            if vm.active {
                Text(L10n.text("Микрофон можно сменить между репликами. Другие маршруты — после звонка."))
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
        }.padding(.horizontal, SettingsPanelStyle.contentInset)
    }
}

private extension DeviceRoute {
    @MainActor func shortSummary(_ vm: Interpreter) -> String {
        if automatic(vm) { return devices(vm).first { $0.uid == selected(vm) }?.name ?? L10n.text("Нет устройства") }
        if self == .call && !vm.duplex { return L10n.text("Выключен") }
        return summary(vm)
    }

    func symbol(for device: Device) -> String {
        if self == .call { return "square.3.layers.3d" }
        if device.name.localizedCaseInsensitiveContains("AirPods") { return "airpods" }
        if device.headphones { return "headphones" }
        return self == .microphone ? "mic" : "speaker.wave.2"
    }
}

struct DeviceRoutePanel: View {
    @ObservedObject var vm: Interpreter
    let route: DeviceRoute
    let close: () -> Void
    var reportHeight: ((CGFloat) -> Void)?
    var shortcuts: ShortcutConfiguration?
    @StateObject private var picker = DevicePickerState()

    private var devices: [Device] { route.devices(vm) }
    private var selectedUID: String { route.selected(vm) }
    private var selectedDevice: Device? { devices.first { $0.uid == selectedUID } }
    private var busy: Bool { route == .microphone ? !vm.canChooseMicrophone : vm.active || vm.diagnosticActivityInProgress || (route == .call && vm.openingSource != nil) }
    private var testIsCurrent: Bool { picker.testedUID == selectedUID }
    private var showMicStatus: Bool {
        guard !vm.micTestStatus.isEmpty else { return false }
        if vm.testingMic {
            return vm.micTestLevel == 0 && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
        }
        return testIsCurrent
    }

    private func choose(_ uid: String?) {
        guard !busy else { return }
        if let uid, !devices.contains(where: { $0.uid == uid }) { return }
        switch route {
        case .microphone:
            _ = vm.selectMicrophone(uid)
            return
        case .listening:
            vm.selectSpeaker(uid)
            return
        case .call:
            if let uid { _ = vm.selectVirtualMicrophone(uid) }
            return
        }
    }

    private func choice(title: String, icon: String, uid: String?, detail: String = "") -> some View {
        let automatic = route.automatic(vm)
        let selected = uid == nil ? automatic : (!automatic && uid == selectedUID)
        let key = uid ?? "automatic"
        let displayTitle = uid == nil ? L10n.text(title) : title
        let row = HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 18).foregroundStyle(StudioGlassPalette.icon)
            VStack(alignment: .leading, spacing: 1) {
                Text(displayTitle).font(SettingsPanelStyle.bodyFont).lineLimit(1)
                if !detail.isEmpty { Text(detail).lineLimit(1).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13)).foregroundStyle(selected ? StudioGlassPalette.selected : .secondary)
                .accessibilityHidden(true)
        }.modifier(OrbPickerRow(height: detail.isEmpty ? SettingsPanelStyle.row : SettingsPanelStyle.stackedRow, hovered: !busy && key == picker.hovered))
        return Group {
            if busy {
                row.accessibilityElement(children: .ignore)
            } else {
                Button {
                    choose(uid)
                } label: { row }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { picker.hovered = key } else if picker.hovered == key { picker.hovered = nil }
                }
            }
        }
        .help([displayTitle, detail].filter { !$0.isEmpty }.joined(separator: " · "))
        .accessibilityLabel(displayTitle)
        .accessibilityValue(detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var panelTitle: String {
        switch route {
        case .microphone: return "Микрофон"
        case .listening: return "Звук"
        case .call: return "Голос в звонке"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Button(action: close) {
                    Image(systemName: "chevron.left").frame(width: 22, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(L10n.text("Назад к устройствам")).help(L10n.text("Назад к устройствам"))
                Text(L10n.text(panelTitle)).font(SettingsPanelStyle.titleFont).accessibilityAddTraits(.isHeader)
                Spacer()
            }
            if route == .call {
                if devices.contains(where: { VirtualMicrophone.provider(for: $0) == .native }) {
                    deviceRows
                }
                if vm.canRestoreCallTransmission {
                    testButton("Восстановить передачу голоса", icon: "arrow.clockwise") { vm.restoreCallTransmission() }
                        .disabled(busy)
                } else {
                    Text(L10n.text(vm.callTransmissionDetail))
                        .font(SettingsPanelStyle.bodyFont).padding(.horizontal, 5).padding(.vertical, 4)
                }
            } else {
                choice(title: "Автоматически", icon: "laptopcomputer", uid: nil,
                       detail: route.automatic(vm) ? selectedDevice.map { L10n.text("Сейчас: ") + $0.name } ?? "" : "")
                if devices.count > ModelMenuLayout.maxRows {
                    ScrollView { deviceRows }.frame(height: (SettingsPanelStyle.row + 1) * CGFloat(ModelMenuLayout.maxRows))
                } else { deviceRows }
                if devices.isEmpty {
                    Text(L10n.text("Нет доступных устройств."))
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
                }
                Text(L10n.text("Если устройство звонка недоступно, используются настройки macOS."))
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
            }
            footer
        }
        .font(SettingsPanelStyle.bodyFont).controlSize(.small)
        .padding(.horizontal, 9).padding(.vertical, 7)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reportHeight?(ceil($0)) }
        .onAppear {
            if route == .microphone && vm.testingMic { picker.testedUID = selectedUID }
        }
        .onChange(of: selectedUID) { _, _ in
            picker.testedUID = nil
            picker.outputStatus = ""
        }
        .onChange(of: vm.testingOutput) { wasTesting, nowTesting in
            if wasTesting && !nowTesting && testIsCurrent {
                picker.outputStatus = route == .call ? vm.callProbeStatus : vm.notice
            }
        }
    }

    private var deviceRows: some View {
        VStack(spacing: 0) {
            ForEach(devices) { device in
                Divider().padding(.horizontal, 6)
                choice(title: device.name, icon: route.symbol(for: device), uid: device.uid,
                       detail: route == .call ? L10n.text(VirtualMicrophone.detail(for: device)) : "")
            }
        }
    }

    private func runOutputTest() {
        let isCall = route == .call
        picker.testedUID = selectedUID
        vm.testOutput(callProbe: isCall)
        picker.outputStatus = isCall && !vm.anotherVersionRunning ? vm.callProbeStatus : vm.notice
    }

    private var callHint: String {
        guard let selectedDevice else { return "" }
        let app = vm.sourceTitle ?? "приложении звонка"
        return "Выбери «" + selectedDevice.name + "» как микрофон в " + app + "."
    }

    private func testButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(L10n.text(title), systemImage: icon).frame(maxWidth: .infinity)
        }.buttonStyle(SettingsGlassAction())
    }

    @ViewBuilder private var footer: some View {
        if vm.active {
            Text(L10n.text(route == .microphone
                 ? (vm.canChooseMicrophone ? "Смени микрофон между репликами; дождись готовности." : "Дождись конца текущей реплики для смены микрофона.")
                 : "Маршрут можно изменить и проверить после звонка."))
                .font(.caption).foregroundStyle(.secondary)
        } else if vm.keysLoading || vm.checking || vm.testingModels {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L10n.text(vm.keysLoading ? "Загружаем подключения…" : "Идёт проверка подключения…")).font(.caption)
            }
        } else if vm.testingMic && route != .microphone {
            Text(L10n.text("Идёт проверка микрофона…")).font(.caption).foregroundStyle(.secondary)
        } else if vm.testingOutput && !testIsCurrent {
            Text(L10n.text("Идёт проверка аудиовыхода…")).font(.caption).foregroundStyle(.secondary)
        }
        if route == .microphone {
            if vm.testingMic {
                DeviceInputMeter(level: vm.micTestLevel).padding(.horizontal, 6)
            }
            if showMicStatus {
                Text(L10n.text(vm.micTestStatus)).font(.caption).foregroundStyle(.secondary)
            }
            testButton(vm.testingMic ? "Остановить проверку" : "Проверить микрофон", icon: vm.testingMic ? "stop.fill" : "mic") {
                if vm.testingMic { vm.cancelMicrophoneTest() }
                else { picker.testedUID = selectedUID; vm.testMicrophone() }
            }.disabled(!vm.testingMic && (vm.active || busy || selectedDevice == nil))
        } else {
            if route == .call && vm.duplex && selectedDevice != nil {
                Text(L10n.text(testIsCurrent && !picker.outputStatus.isEmpty ? picker.outputStatus : callHint))
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
            } else if route == .listening && testIsCurrent && !picker.outputStatus.isEmpty {
                Text(L10n.text(picker.outputStatus)).font(.caption).foregroundStyle(.secondary)
            }
            testButton(vm.testingOutput && testIsCurrent ? "Воспроизводится…" : route == .call ? "Отправить тестовую фразу" : "Проверить звук",
                       icon: route == .listening ? "speaker.wave.2" : "play", action: runOutputTest)
                .disabled(busy || selectedDevice == nil || (route == .call && !vm.duplex))
            if route == .listening {
                Divider().padding(.horizontal, 6)
                OwnTranslationControl(vm: vm, shortcuts: shortcuts, compact: true, alwaysShowSlider: true)
                    .padding(.horizontal, 5).padding(.vertical, 3)
            }
        }
    }
}

private struct DeviceInputMeter: View {
    let level: Double
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "mic").foregroundStyle(StudioGlassPalette.icon)
            Canvas { context, size in
                let count = 25
                let width = size.width / CGFloat(count)
                let filled = Int((min(1, max(0, level)) * Double(count)).rounded())
                for index in 0..<count {
                    let bar = CGRect(x: CGFloat(index) * width, y: 0, width: max(1, width - 2), height: size.height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 2),
                                 with: .color(index < filled ? StudioGlassPalette.icon : .secondary.opacity(0.22)))
                }
            }.frame(height: 8)
        }.frame(height: 19)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("Уровень микрофона"))
            .accessibilityValue(Text(L10n.text(level.formatted(.percent.precision(.fractionLength(0))))))
    }
}
