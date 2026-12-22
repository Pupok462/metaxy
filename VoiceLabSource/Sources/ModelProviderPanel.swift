import SwiftUI

extension StudioCredential {
    var provider: Connection {
        switch self {
        case .openAI, .responses: return .openAI
        case .eleven: return .eleven
        case .qwen: return .qwen
        case .pinch: return .pinch
        case .soniox: return .soniox
        case .deepl: return .deepL
        case .byteplus: return .bytePlus
        }
    }

    var displayName: String { self == .responses ? "OpenAI · Responses" : provider.rawValue }

    static func used(by engine: VoiceEngine) -> [Self] {
        if engine.isCascade { return [.eleven, .responses] }
        if let expansion = engine.expansion, let slot = Self(rawValue: expansion.credential) { return [slot] }
        return engine == .qwen ? [.qwen] : [.openAI]
    }
}

extension Connection {
    var providerIcon: String {
        switch self {
        case .openAI: return "circle.hexagongrid"
        case .eleven: return "waveform"
        case .pinch: return "arrow.triangle.2.circlepath"
        case .qwen: return "cloud"
        case .soniox: return "waveform.path"
        case .deepL: return "square.3.layers.3d"
        case .bytePlus: return "bolt"
        }
    }

    var slots: [StudioCredential] {
        switch self {
        case .openAI: return [.openAI, .responses]
        case .eleven: return [.eleven]
        case .pinch: return [.pinch]
        case .qwen: return [.qwen]
        case .soniox: return [.soniox]
        case .deepL: return [.deepl]
        case .bytePlus: return [.byteplus]
        }
    }
}

enum ModelProviderPage: Hashable, Identifiable {
    case providers
    case ownVoice
    case actions(VoiceEngine)
    case manage(Connection)
    case revalidate(StudioCredential)
    case key(StudioCredential, VoiceEngine? = nil)
    case disconnect(StudioCredential)

    var id: Self { self }
    var size: CGSize {
        switch self {
        case .actions(let engine): return CGSize(width: 238, height: CGFloat(StudioCredential.used(by: engine).count * 87 + 10 + (engine == .cascade ? 29 : 0)))
        case .ownVoice: return CGSize(width: 330, height: 240)
        case .manage(let provider): return CGSize(width: 296, height: CGFloat(38 + provider.slots.count * 82))
        case .revalidate(let slot): return CGSize(width: 296, height: CGFloat(112 + slot.capabilities.count * 33))
        case .providers: return CGSize(width: 188, height: 32 + 27 * Connection.allCases.count + 8)
        case .key(let slot, _):
            _ = slot
            return CGSize(width: 316, height: 240)
        case .disconnect: return CGSize(width: 248, height: 115)
        }
    }
}

@MainActor extension Interpreter {
    func providerDestination(_ provider: Connection) -> ModelProviderPage {
        // Credential management is independent of the visible model catalog.
        if provider.slots.count > 1 || provider.slots.contains(where: { !self[keyPath: $0.field].isEmpty }) {
            return .manage(provider)
        }
        return provider.slots.first.map { .key($0) } ?? .providers
    }
}

struct ProviderCredentialActions: View {
    let engine: VoiceEngine
    let navigate: (ModelProviderPage) -> Void
    var attached = false

    @ViewBuilder private func action(_ title: String, icon: String, destination: ModelProviderPage, destructive: Bool = false) -> some View {
        if attached {
            Button { navigate(destination) } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).foregroundStyle(StudioGlassPalette.icon).frame(width: 18)
                    Text(L10n.text(title)).lineLimit(1)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 7).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain)
        } else {
            Button(role: destructive ? .destructive : nil) { navigate(destination) } label: {
                Label(L10n.text(title), systemImage: icon)
            }
        }
    }

    var body: some View {
        let slots = StudioCredential.used(by: engine)
        if engine == .cascade {
            action("Голос ElevenLabs", icon: "person.wave.2", destination: .ownVoice)
            if attached { Divider() }
        }
        ForEach(slots, id: \.self) { slot in
            if attached && slot != slots.first { Divider() }
            action(slots.count == 1 ? "Заменить ключ" : "Заменить ключ " + slot.displayName,
                   icon: "key", destination: .key(slot, engine))
            if attached { Divider() }
            action(slots.count == 1 ? "Проверить ключ" : "Проверить " + slot.displayName,
                   icon: "checkmark.shield", destination: .revalidate(slot))
            if attached { Divider() }
            action(slots.count == 1 ? "Отключить провайдера" : "Отключить " + slot.displayName,
                   icon: "power", destination: .disconnect(slot), destructive: true)
        }
    }
}

private final class ModelKeyDraft: ObservableObject {
    @Published var key = ""
    @Published var workspace = ""
    @Published var voiceID = ""
    @Published var voiceName = ""
    @Published var message = ""
    @Published var verifying = false
    @Published var probeResults: [CredentialCapability: CredentialProbeResult] = [:]
    @Published var hover: Connection?
    @Published var revealKey = false
}

@MainActor
struct ModelProviderPanel: View {
    var lifecycleDefaults: UserDefaults = .standard
    @ObservedObject var vm: Interpreter
    let page: ModelProviderPage
    let navigate: (ModelProviderPage?) -> Void
    var embedded = false
    @StateObject private var draft = ModelKeyDraft()
    @FocusState private var focusKey: Bool

    private var busy: Bool {
        !vm.canManageCredentials
    }

    @ViewBuilder private func heading(_ title: String, back: Bool = true) -> some View {
        if !embedded { HStack(spacing: 6) {
            if back {
                Button { navigate(.providers) } label: {
                    Image(systemName: "chevron.left").frame(width: 20, height: 23)
                }.buttonStyle(.plain).accessibilityLabel(L10n.text("К списку провайдеров"))
            }
            Text(L10n.text(title)).font(.system(size: 13, weight: .semibold))
            Spacer()
        } }
    }

    private var providers: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Провайдер", back: false).padding(.horizontal, 8).frame(height: 31)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Connection.allCases) { provider in
                        Button { navigate(vm.providerDestination(provider)) } label: {
                            HStack(spacing: 9) {
                                Image(systemName: provider.providerIcon).font(.system(size: 14))
                                    .foregroundStyle(StudioGlassPalette.icon).frame(width: 18)
                                Text(provider.rawValue)
                                Spacer()
                                if provider.slots.contains(where: { !vm[keyPath: $0.field].isEmpty }) {
                                    // This mark means "stored key", never "all models verified".
                                    Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary)
                                }
                            }.modifier(OrbPickerRow(height: 27, hovered: draft.hover == provider))
                             .overlay(alignment: .bottom) {
                                 if provider != Connection.allCases.last {
                                     Divider().padding(.horizontal, 6).allowsHitTesting(false)
                                 }
                             }
                        }.buttonStyle(.plain).onHover { inside in
                            if inside { draft.hover = provider } else if draft.hover == provider { draft.hover = nil }
                        }
                        .accessibilityValue(L10n.text(provider.slots.map { $0.title + ": " + vm.capabilityStatus($0) }.joined(separator: "; ")))
                        .help(L10n.text(provider.slots.map { $0.title + ": " + vm.capabilityStatus($0) }.joined(separator: "\n")))
                    }
                }
            }
        }.font(.system(size: 13)).padding(.horizontal, 5).padding(.bottom, 5)
    }

    @ViewBuilder private func unlockButton(_ slot: StudioCredential) -> some View {
        if vm.lockedCredentials.contains(slot) {
            Button(L10n.text("Разблокировать ключ")) {
                Task { await vm.unlockCredential(slot) }
            }.disabled(busy)
        }
    }

    private func keyForm(_ slot: StudioCredential, target: VoiceEngine?) -> some View {
        let installed = !vm[keyPath: slot.field].isEmpty
        let action = !draft.message.isEmpty ? "Повторить" : installed ? "Заменить" : "Подключить"
        return VStack(alignment: .leading, spacing: 8) {
            heading(slot.provider.rawValue + (installed ? " · Новый ключ" : ""))
            if slot.provider == .openAI {
                Picker(L10n.text("Назначение"), selection: Binding(get: { slot }, set: { navigate(.key($0)) })) {
                    Text(L10n.text("Голос и субтитры")).tag(StudioCredential.openAI)
                    Text(L10n.text("Текст для ElevenLabs")).tag(StudioCredential.responses)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).disabled(draft.verifying)
            }
            HStack(spacing: 6) {
                Group {
                    if draft.revealKey {
                        TextField(L10n.text("API-ключ"), text: $draft.key)
                    } else {
                        SecureField(L10n.text("API-ключ"), text: $draft.key)
                    }
                }.textFieldStyle(.plain)
                 .font(.system(size: 13, design: .monospaced))
                 .focused($focusKey)
                 .accessibilityLabel(L10n.format("API-ключ {0}", slot.displayName))
                 .onSubmit { submit() }
                Button {
                    draft.revealKey.toggle()
                    Task { @MainActor in await Task.yield(); focusKey = true }
                } label: {
                    Image(systemName: draft.revealKey ? "eye.slash" : "eye")
                        .frame(width: 23, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain)
                 .accessibilityLabel(L10n.text(draft.revealKey ? "Скрыть введённый ключ" : "Показать введённый ключ"))
            }.padding(.horizontal, 9).frame(height: 30)
             .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
             .overlay {
                 RoundedRectangle(cornerRadius: 8)
                     .strokeBorder(focusKey ? StudioGlassPalette.icon.opacity(0.65) : .primary.opacity(0.2), lineWidth: 1)
                     .allowsHitTesting(false)
             }
             .disabled(draft.verifying)
            if installed {
                let key = vm[keyPath: slot.field]
                let scope = slot.rawValue + "/" + (slot == .qwen ? vm.qwenWorkspace : "")
                Text(L10n.text("Срок сохранённого ключа")).font(.caption).foregroundStyle(.secondary)
                CredentialLifecycleControls(metadata: Binding(get: {
                    CredentialLifecycleMetadata.load(slot: slot.rawValue, key: key, scope: scope, defaults: lifecycleDefaults)
                }, set: { value in
                    value?.save(slot: slot.rawValue, defaults: lifecycleDefaults)
                    draft.objectWillChange.send()
                }), fingerprint: CredentialLifecycleMetadata.fingerprint(key: key, scope: scope))
                .disabled(busy || draft.verifying || !draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if slot == .qwen {
                TextField(L10n.text("Workspace ID · Singapore"), text: $draft.workspace)
                    .textFieldStyle(.roundedBorder).onSubmit { submit() }.disabled(draft.verifying)
            }
            HStack(alignment: .center, spacing: 8) {
                if draft.key.isEmpty { unlockButton(slot) }
                if draft.verifying {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("Проверяем…")).font(.caption)
                } else if !draft.message.isEmpty {
                    Text(L10n.text(draft.message)).font(.caption).foregroundStyle(StudioGlassPalette.critical).lineLimit(2)
                        .help(L10n.text(draft.message))
                } else if vm.active {
                    Text(L10n.text("Изменить ключ можно после звонка.")).font(.caption)
                }
                Spacer(minLength: 2)
                if draft.verifying {
                    Button(L10n.text("Отменить")) {
                        draft.verifying = false
                        draft.message = "Проверка отменена."
                    }.buttonStyle(.bordered).controlSize(.regular)
                } else {
                    Button(action) { submit() }
                        .buttonStyle(.borderedProminent).tint(StudioGlassPalette.controlTint).controlSize(.regular)
                        .disabled(busy || draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(embedded ? 6 : 13)
        .task {
            draft.workspace = vm.qwenWorkspace
            await Task.yield()
            focusKey = true
        }
        .task(id: draft.verifying) {
            guard draft.verifying else { return }
            do {
                try await vm.connectModelCredential(slot, candidate: draft.key, workspace: draft.workspace, target: target)
                if !Task.isCancelled {
                    if vm.capabilityState(slot).map({ !$0.passed.isSuperset(of: slot.capabilities) }) == true { navigate(.manage(slot.provider)) }
                    else { navigate(nil) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                draft.message = error.localizedDescription
                draft.verifying = false
                focusKey = true
            }
        }
    }

    private func submit() {
        guard !busy, !draft.verifying, !draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft.message = ""
        draft.verifying = true
    }

    private func manage(_ provider: Connection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(provider.rawValue)
            ForEach(provider.slots, id: \.self) { slot in
                let installed = !vm[keyPath: slot.field].isEmpty
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.text(slot.title)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text(L10n.text(vm.capabilityStatus(slot))).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack(spacing: 5) {
                        unlockButton(slot)
                        Button(L10n.text(installed ? "Заменить" : "Добавить")) { navigate(.key(slot)) }
                        if installed {
                            Button(L10n.text("Проверить")) { navigate(.revalidate(slot)) }
                            Spacer(minLength: 2)
                            Button(role: .destructive) { navigate(.disconnect(slot)) } label: {
                                Image(systemName: "power").frame(width: 15)
                            }.help(L10n.text("Отключить ключ")).accessibilityLabel(L10n.format("Отключить {0}", slot.displayName))
                        }
                    }.buttonStyle(.bordered).controlSize(.small).disabled(busy)
                }
                if slot != provider.slots.last { Divider() }
            }
        }.padding(10)
    }

    private func revalidation(_ slot: StudioCredential) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            heading("Проверка · " + slot.displayName, back: false)
            Text(L10n.text("Тест может отправить сервису короткий синтетический текст и речь."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(slot.capabilities, id: \.self) { capability in
                capabilityRow(capability, saved: vm.capabilityState(slot))
            }
            if !draft.message.isEmpty {
                Text(L10n.text(draft.message)).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(L10n.text(draft.message))
            }
            HStack {
                Button(L10n.text("Назад")) { navigate(.manage(slot.provider)) }
                Spacer(minLength: 4)
                Button(L10n.text(draft.verifying ? "Отменить" : "Проверить")) {
                    draft.probeResults.removeAll()
                    draft.message = draft.verifying ? "Проверка отменена." : ""
                    draft.verifying.toggle()
                }
                .buttonStyle(.borderedProminent).tint(StudioGlassPalette.controlTint)
                .disabled(!draft.verifying && (busy || vm[keyPath: slot.field].isEmpty))
            }.controlSize(.small)
        }.padding(10)
            .task(id: draft.verifying) {
                guard draft.verifying else { return }
                do {
                    try await vm.revalidateModelCredential(slot, onResult: { capability, result in
                        guard !Task.isCancelled, draft.verifying else { return }
                        draft.probeResults[capability] = result
                    })
                    guard !Task.isCancelled else { return }
                    draft.verifying = false
                } catch {
                    guard !Task.isCancelled else { return }
                    draft.message = error.localizedDescription
                    draft.verifying = false
                }
            }
    }

    private func capabilityRow(_ capability: CredentialCapability, saved: CredentialCapabilityState?) -> some View {
        let result = draft.probeResults[capability]
        let pending = result == nil && draft.verifying
        let icon: String
        let status: String
        switch result {
        case .passed:
            icon = "checkmark.circle"
            status = L10n.text("Проверено")
        case .issue(let failure):
            icon = failure.isDefinitiveDenial ? "xmark.circle" : "exclamationmark.triangle"
            status = failure.status
        case nil:
            if pending {
                icon = "circle"
                status = L10n.text("Идёт проверка.")
            } else if saved?.passed.contains(capability) == true {
                icon = "checkmark.circle"
                status = L10n.text("Проверено")
            } else if saved?.failed.contains(capability) == true {
                icon = "xmark.circle"
                status = L10n.text("Доступ отклонён")
            } else {
                icon = "circle"
                status = L10n.text("Не проверено")
            }
        }
        return HStack(spacing: 7) {
            Group {
                if pending { ProgressView().controlSize(.mini) }
                else { Image(systemName: icon).foregroundStyle(StudioGlassPalette.icon) }
            }.frame(width: 16, height: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.text(capability.title)).font(.system(size: 11.5)).lineLimit(1)
                Text(L10n.text(status)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }.frame(height: 28).help(L10n.text(status)).accessibilityElement(children: .combine)
    }

    private func disconnect(_ slot: StudioCredential) -> some View {
        let affected = SelectableModel.catalog.filter { StudioCredential.used(by: $0.engine).contains(slot) && vm.hasCredential($0.engine) }
        return VStack(alignment: .leading, spacing: 7) {
            heading("Отключить " + slot.displayName + "?", back: false)
            if !affected.isEmpty {
                Text(L10n.text(affected.map(\.name).joined(separator: ", "))).font(.caption)
                    .foregroundStyle(.secondary).lineLimit(2)
            }
            Text(L10n.text(draft.message.isEmpty ? "Ключ будет удалён из Metaxy." : draft.message)).font(.caption)
            HStack {
                Spacer()
                Button(L10n.text("Отмена")) { navigate(.manage(slot.provider)) }
                Button(L10n.text("Отключить"), role: .destructive) {
                    do {
                        try vm.updateCredential(slot, value: nil, workspace: vm.qwenWorkspace)
                        navigate(nil)
                    } catch { draft.message = error.localizedDescription }
                }.buttonStyle(.borderedProminent).tint(StudioGlassPalette.controlTint).disabled(busy)
            }.buttonStyle(.bordered)
        }.padding(13)
    }

    private var ownVoiceForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Голос ElevenLabs")
            Text(L10n.text("Свой голос используется для твоего перевода. Голос собеседника остаётся стандартным."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(L10n.text("Название голоса"), text: $draft.voiceName)
                .textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("Название голоса"))
            TextField("Voice ID", text: $draft.voiceID)
                .textFieldStyle(.roundedBorder).accessibilityLabel("Voice ID")
            Text(L10n.text("Voice ID — в My Voices на ElevenLabs. Пустое поле возвращает стандартный голос."))
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(L10n.text(draft.message)).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button(L10n.text("Сохранить")) {
                    do {
                        try vm.saveElevenVoice(id: draft.voiceID, name: draft.voiceName)
                        draft.message = "Голос сохранён"
                    } catch { draft.message = error.localizedDescription }
                }.buttonStyle(.borderedProminent).tint(StudioGlassPalette.controlTint)
            }
        }.padding(embedded ? 6 : 13).disabled(busy)
         .onAppear {
             draft.voiceID = vm.elevenVoiceSettings.id
             draft.voiceName = vm.elevenVoiceSettings.name
         }
    }

    @ViewBuilder var body: some View {
        switch page {
        case .providers: providers
        case .ownVoice: ownVoiceForm
        case .actions(let engine):
            VStack(spacing: 0) {
                ProviderCredentialActions(engine: engine, navigate: { navigate($0) }, attached: true)
            }.font(.system(size: 12)).padding(5).disabled(busy)
        case .manage(let provider): manage(provider)
        case .revalidate(let slot): revalidation(slot)
        case .key(let slot, let target): ScrollView(.vertical) { keyForm(slot, target: target) }
        case .disconnect(let slot): disconnect(slot)
        }
    }
}

extension View {
    func modelProviderPopover(vm: Interpreter, page: Binding<ModelProviderPage?>) -> some View {
        // Keep the popover presented while its list changes into the editor.
        popover(isPresented: Binding(get: { page.wrappedValue != nil }, set: { if !$0 { page.wrappedValue = nil } }), arrowEdge: .trailing) {
            if let current = page.wrappedValue {
                ModelProviderPanel(vm: vm, page: current, navigate: { page.wrappedValue = $0 })
                    .id(current).frame(width: current.size.width, height: current.size.height, alignment: .topLeading)
            }
        }
    }
}
