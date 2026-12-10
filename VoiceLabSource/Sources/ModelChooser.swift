import SwiftUI

private final class ModelMenuState: ObservableObject {
    @Published var showing = false
    @Published var hovered: VoiceEngine?
    @Published var providerPage: ModelProviderPage?
}

enum ModelMenuLayout {
    static let width: CGFloat = 220
    // A pick list stays dense like a macOS menu (five models must fit a
    // compact menu, NotebookTests); command rows elsewhere use OrbPanelStyle.row.
    static let row: CGFloat = 24
    static let heading: CGFloat = 31
    static let footer: CGFloat = 25
    static let sourceWidth: CGFloat = 175
    static var sourcesHeight: CGFloat { CGFloat(1 + SelectableModel.choices(for: .captionTranscription).count) * row + 8 }
    static let maxRows = 5

    static func bodyHeight(rows: Int) -> CGFloat {
        CGFloat(min(rows, maxRows)) * row + footer + 14
    }
}

/// Shared row metrics and hover treatment for the orb's attached menus.
struct OrbPickerRow: ViewModifier {
    var height = ModelMenuLayout.row
    var hovered: Bool
    func body(content: Content) -> some View {
        content.padding(.horizontal, 8).frame(height: height)
            .background(Color.primary.opacity(hovered ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

struct PickerGlass: ViewModifier {
    var radius: CGFloat = 13
    @WidgetReduceTransparency private var reduced: Bool
    @Environment(\.sourceBornManagedGlass) private var managed

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if managed {
                    Color.clear
                } else if reduced {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    OrbLens(shape: shape)
                }
            }
            .foregroundStyle(.primary)
    }
}

enum ModelSubmenu: Equatable {
    case captions, connectionHint
    case speech(height: CGFloat)
    case provider(ModelProviderPage)

    var settingsChoiceTitle: String? {
        switch self {
        case .speech: return "Перевод речи"
        case .captions: return "Источник субтитров"
        default: return nil
        }
    }

    var size: CGSize {
        switch self {
        case .captions: return CGSize(width: ModelMenuLayout.sourceWidth, height: ModelMenuLayout.sourcesHeight)
        case .speech(let height): return CGSize(width: ModelMenuLayout.width, height: height)
        case .connectionHint: return CGSize(width: 175, height: 36)
        case .provider(let page): return page.size
        }
    }
}

struct ConnectionHint: View {
    var body: some View {
        Text(L10n.text("Подключить провайдера")).font(.system(size: 12, weight: .medium))
            .frame(width: ModelSubmenu.connectionHint.size.width, height: ModelSubmenu.connectionHint.size.height)
    }
}

struct AddProviderButton: View {
    let action: () -> Void
    var onHint: ((Bool) -> Void)?
    @StateObject private var hint = ModelMenuState()

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                .frame(width: 19, height: 19)
                .background(.primary.opacity(hint.showing ? 0.15 : 0.07), in: Circle())
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("Подключить провайдера"))
        .accessibilityHint(L10n.text("Открывает выбор сервиса для добавления API-ключа."))
        .onHover { inside in
            hint.showing = inside
            onHint?(inside)
        }
        .sourceBornPopover(isPresented: Binding(get: { onHint == nil && hint.showing }, set: { hint.showing = $0 }),
                           size: ModelSubmenu.connectionHint.size, title: L10n.text("Подключить провайдера")) {
            ConnectionHint()
        }
    }
}

@MainActor
struct CaptionSourceChoices: View {
    @ObservedObject var vm: Interpreter
    let dismiss: () -> Void
    var standaloneGlass = true
    var fillsSettingsPage = false
    @StateObject private var menu = ModelMenuState()

    private func choice(_ name: String, engine: VoiceEngine?) -> some View {
        let selected = vm.captionRecognizer == engine
        return Button {
            vm.captionRecognizer = engine
            dismiss()
        } label: {
            HStack {
                Text(L10n.text(name)).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 2)
                OrbSelectionMark(selected: selected)
            }.padding(.horizontal, fillsSettingsPage ? 10 : 7)
             .frame(height: fillsSettingsPage ? SettingsPanelStyle.row : ModelMenuLayout.row).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(menu.hovered == (engine ?? vm.inEngine) ? 0.08 : 0)))
        .onHover { menu.hovered = $0 ? (engine ?? vm.inEngine) : nil }
        .disabled(vm.active || vm.diagnosticActivityInProgress || engine.map { !vm.credentialReady($0) } == true)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            choice("Из модели перевода", engine: nil)
            ForEach(SelectableModel.choices(for: .captionTranscription)) { model in
                if fillsSettingsPage { Divider().padding(.horizontal, 5) }
                choice(model.name, engine: model.engine)
            }

        }
        .font(fillsSettingsPage ? SettingsPanelStyle.bodyFont : .system(size: 12.5)).padding(4)
        .frame(width: fillsSettingsPage ? nil : ModelMenuLayout.sourceWidth)
        .frame(maxWidth: fillsSettingsPage ? .infinity : nil, alignment: .leading)
        .modifier(CaptionMenuGlass(enabled: standaloneGlass))
    }
}

private struct CaptionMenuGlass: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.modifier(PickerGlass(radius: 11)) } else { content }
    }
}

@MainActor
struct ModelChooser: View {
    @ObservedObject var vm: Interpreter
    var orbPicker = false
    var settingsList = false
    var onPick: () -> Void = {}
    var sourcesOpen = false
    var showSources: (() -> Void)?
    var reportHeight: ((CGFloat) -> Void)?
    var showProvider: ((ModelProviderPage) -> Void)?
    @StateObject private var menu = ModelMenuState()

    private func openProvider(_ page: ModelProviderPage) {
        if let showProvider { showProvider(page) } else { menu.providerPage = page }
    }

    static func availableModels(_ vm: Interpreter) -> [SelectableModel] {
        SelectableModel.choices(for: .voiceTranslation).filter {
            vm.credentialReady($0.engine) && vm.modelAvailableForLiveSwitch($0.engine)
        }
    }

    private var available: [SelectableModel] { Self.availableModels(vm) }

    private var blocked: Bool {
        vm.switchingModels || vm.translationPaused || vm.diagnosticActivityInProgress
    }

    static func fittedHeight(_ vm: Interpreter) -> CGFloat {
        let available = availableModels(vm)
        let rows = vm.keysLoading || available.isEmpty ? 2 : available.count
        let blocked = vm.switchingModels || vm.translationPaused || vm.diagnosticActivityInProgress
        let statusHeight: CGFloat = vm.switchingModels || (vm.active && !vm.modelSwitchStatus.isEmpty) ? 45 : blocked && !vm.keysLoading ? 20 : 0
        return ModelMenuLayout.bodyHeight(rows: rows) + statusHeight
    }

    private var fittedHeight: CGFloat { Self.fittedHeight(vm) }

    private func row(_ model: SelectableModel) -> some View {
        let split = vm.duplex && vm.inEngine != vm.outEngine
        let selected = !split && vm.inEngine == model.engine
        return HStack(spacing: 3) {
            Button {
                guard !selected else { onPick(); return }
                vm.selectTranslationModel(model.engine)
                if !vm.active { onPick() }
            } label: {
                HStack {
                    if !settingsList, let provider = StudioCredential.used(by: model.engine).first?.provider {
                        Image(systemName: provider.providerIcon)
                            .foregroundStyle(StudioGlassPalette.icon).frame(width: 18)
                    }
                    Text(model.name).font(settingsList ? SettingsPanelStyle.bodyFont : OrbPanelStyle.rowFont).lineLimit(1).layoutPriority(1)
                    Spacer(minLength: 2)
                    if split && vm.inEngine == model.engine {
                        Text(L10n.text("Мне")).font(.caption).foregroundStyle(.secondary)
                    } else if split && vm.outEngine == model.engine {
                        Text(L10n.text("В звонок")).font(.caption).foregroundStyle(.secondary)
                    }
                    if settingsList { OrbSelectionMark(selected: selected) }
                }.frame(maxHeight: .infinity).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(blocked)
                .accessibilityAddTraits(selected ? .isSelected : [])
            if !settingsList {
                let showActions = selected || menu.hovered == model.engine
                Button { openProvider(.actions(model.engine)) } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 23, height: 18).background(.white.opacity(0.1), in: Capsule())
                }.buttonStyle(.plain).accessibilityLabel(L10n.format("Действия с моделью {0}", model.name))
                    .disabled(!vm.canManageCredentials || blocked)
                    // Reserve the layout width even before hover. Only paint
                    // and expose the action when the row reveals it.
                    .opacity(showActions ? 1 : 0)
                    .allowsHitTesting(showActions)
                    .accessibilityHidden(!showActions)
                OrbSelectionMark(selected: selected)
            }
        }
        .modifier(OrbPickerRow(height: settingsList ? SettingsPanelStyle.row : ModelMenuLayout.row, hovered: menu.hovered == model.engine))
        .background(StudioGlassPalette.selected.opacity(vm.connectedModel == model.engine ? 0.18 : 0),
                    in: RoundedRectangle(cornerRadius: 6))
        .onHover { inside in
            if inside { menu.hovered = model.engine } else if menu.hovered == model.engine { menu.hovered = nil }
        }
        .contextMenu {
            ProviderCredentialActions(engine: model.engine, navigate: openProvider)
                .disabled(!vm.canManageCredentials || blocked)
        }
        .help(L10n.text(model.engine.model + "\n" + vm.modelCredentialStatus(model.engine)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !orbPicker {
                HStack {
                    Text(L10n.text("Модели перевода")).font(OrbPanelStyle.titleFont)
                    Spacer()
                    AddProviderButton(action: { openProvider(.providers) })
                }.padding(.leading, 8)
            }
            if vm.keysLoading {
                ProgressView("Проверяю подключения…").controlSize(.small)
            } else if available.isEmpty {
                if settingsList && !vm.active {
                    Button { openProvider(.providers) } label: {
                        Label(L10n.text("Подключить провайдера"), systemImage: "plus.circle")
                            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).padding(.horizontal, 8)
                } else {
                    Text(L10n.text(vm.active ? "Для этого звонка нет доступных моделей." : "Нажми «+», чтобы подключить провайдера."))
                        .font(.callout).foregroundStyle(.secondary).padding(8)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(available) { model in
                                row(model).id(model.engine)
                                    .overlay(alignment: .bottom) {
                                        if settingsList && model.id != available.last?.id {
                                            Divider().padding(.horizontal, 7).allowsHitTesting(false)
                                        }
                                    }
                            }
                        }
                    }
                    .onChange(of: vm.connectedModel) { _, engine in
                        if let engine { proxy.scrollTo(engine, anchor: .center) }
                    }
                }
                .frame(height: CGFloat(min(available.count, ModelMenuLayout.maxRows)) * (settingsList ? SettingsPanelStyle.row : ModelMenuLayout.row))
            }
            if vm.switchingModels {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L10n.text(vm.modelSwitchStatus)).font(.caption)
                    Spacer()
                    Button(L10n.text("Отменить"), action: vm.cancelModelSwitch)
                }
            } else if vm.active && !vm.modelSwitchStatus.isEmpty {
                Text(L10n.text(vm.modelSwitchStatus)).font(.caption).foregroundStyle(.secondary)
            } else if blocked && !vm.keysLoading {
                Text(L10n.text(vm.translationPaused ? "Для смены модели возобнови перевод." : "Идёт проверка.")).font(.caption)
            }
            if !settingsList { subtitleButton }
        }
        .padding(orbPicker ? 0 : 10)
        .frame(width: orbPicker ? nil : ModelMenuLayout.width, alignment: .leading)
        .modelProviderPopover(vm: vm, page: $menu.providerPage)
        .fixedSize(horizontal: false, vertical: settingsList)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if settingsList { reportHeight?(ceil(height) + 10) }
        }
        .onChange(of: fittedHeight, initial: true) { _, height in
            if !settingsList { reportHeight?(height) }
        }
    }

    @ViewBuilder private var subtitleButton: some View {
            Divider().padding(.vertical, 3)
            Button {
                if let showSources { showSources() } else { menu.showing.toggle() }
            } label: {
                HStack {
                    Image(systemName: "square.3.layers.3d").foregroundStyle(StudioGlassPalette.icon)
                    Text(L10n.text("Источник субтитров"))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .medium))
                }
                .font(.system(size: 13)).padding(.horizontal, 8).frame(height: ModelMenuLayout.footer)
                .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(sourcesOpen || menu.showing ? 0.13 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(L10n.text(vm.captionRecognizer?.chooserName ?? "Из модели перевода"))
            .help(L10n.text("Выбери источник до звонка. При озвучке текст даёт голосовая модель."))
            .sourceBornPopover(isPresented: $menu.showing,
                               size: CGSize(width: ModelMenuLayout.sourceWidth, height: ModelMenuLayout.sourcesHeight),
                               title: L10n.text("Источник субтитров")) {
                CaptionSourceChoices(vm: vm, dismiss: { menu.showing = false })
            }
    }
}
