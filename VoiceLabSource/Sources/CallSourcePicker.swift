import AppKit
import SwiftUI

private final class SourcePickerInteraction: ObservableObject {
    @Published var pending: Source?
    var pendingChoice = SourceChoice.ID.automatic
    var pendingRecords = false
    @Published var hovered: SourceChoice.ID?
}

struct CallSourcePicker: View {
    @ObservedObject var vm: Interpreter
    let expanded: Bool
    let toggle: () -> Void
    let select: (SourceChoice.ID, Source?, Bool) -> Void
    @StateObject private var interaction = SourcePickerInteraction()
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    static let width: CGFloat = 258
    static let heading: CGFloat = 48
    static let row: CGFloat = OrbPanelStyle.row
    static let visibleRows = 4

    private var accent: Color { StudioGlassPalette.selected }

    @ViewBuilder private func icon(_ source: Source?, size: CGFloat) -> some View {
        if let source, let app = NSRunningApplication(processIdentifier: source.id), app.bundleIdentifier == source.bundle,
           let image = app.icon {
            Image(nsImage: image).renderingMode(.original).resizable().scaledToFit().frame(width: size, height: size)
        } else {
            Image(systemName: source == nil ? "waveform" : "macwindow")
                .foregroundStyle(.secondary).frame(width: size, height: size)
        }
    }

    private var meter: some View {
        let level = vm.active ? min(1, max(0, vm.inStats.inputLevel)) : 0
        return HStack(spacing: 2) {
            ForEach([7, 14, 19, 12, 6], id: \.self) { height in
                Capsule().fill(level > 0.05 ? accent : .secondary)
                    .frame(width: 2, height: 2 + CGFloat(height) * level)
            }
        }.frame(width: 22, height: 22)
            .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: level)
            .accessibilityHidden(true)
    }

    private var modeLabel: String {
        if vm.outboundHandoffBlocked { return "Голос на паузе" }
        if vm.awaitingLiveAutoSource {
            return vm.liveDetectedMeeting == nil ? "Ищу звонок" : "Звонок найден"
        }
        return vm.autoSource ? "Автоматически" : "Вручную"
    }

    // Before a session the radial selector can launch a supported client.
    // During a session only an actual running process is a valid handoff.
    static func options(running: [Source], installed: [InstalledCallSource], active: Bool,
                        selected: SourceChoice.ID?) -> [SourceChoice] {
        SourceChoice.catalog(running: running, installed: active ? [] : installed, selected: selected)
    }

    private var options: [SourceChoice] {
        Self.options(running: vm.sources, installed: vm.installedSources, active: vm.active,
                     selected: vm.sourceSelection)
    }

    private var header: some View {
        Button(action: toggle) {
            HStack(spacing: 9) {
                icon(vm.source, size: 27)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text(vm.sourceTitle ?? "Ждём звонок")).font(.system(size: 13, weight: .semibold))
                    Text(L10n.text(vm.sourceLaunchError ?? (vm.openingSource == nil ? modeLabel : "Открываю приложение…")))
                        .font(.system(size: 10.5))
                        .foregroundStyle(vm.sourceLaunchError == nil ? Color.secondary : .orange)
                        .help(L10n.text(vm.sourceLaunchError ?? (vm.outboundHandoffBlocked ? vm.outStatus : modeLabel)))
                }.lineLimit(1)
                Spacer(minLength: 2)
                // An idle meter is five flat dots that read as «…». Show the
                // level only while a session actually hears the call.
                if vm.active { meter }
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary).rotationEffect(.degrees(expanded ? 180 : 0))
            }.padding(.horizontal, 12).frame(height: Self.heading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint(L10n.text(expanded ? "Свернуть список приложений" : "Выбрать приложение"))
    }

    private func choose(_ id: SourceChoice.ID) {
        if let target = vm.orbSourceTarget(id), vm.needsSourceConsent(target) {
            interaction.pendingChoice = id
            interaction.pendingRecords = vm.isRecording
            interaction.pending = target
        } else { select(id, nil, false) }
    }

    private func appRow(_ option: SourceChoice) -> some View {
        let id = option.id
        let source = vm.orbSourceTarget(id)
        let detected = source.map { vm.awaitingLiveAutoSource && vm.liveDetectedMeeting == $0 } ?? false
        let selected = source.map { vm.source == $0 } ?? false
        return Button { choose(detected ? .automatic : id) } label: {
            HStack(spacing: 9) {
                if option.isInstalledOnly, let image = option.icon {
                    Image(nsImage: image).renderingMode(.original).resizable().scaledToFit()
                        .frame(width: 23, height: 23)
                } else { icon(source, size: 23) }
                Text(option.name).font(OrbPanelStyle.rowFont).lineLimit(1).layoutPriority(1)
                Spacer()
                if detected { Image(systemName: "waveform").foregroundStyle(accent) }
                if option.isInstalledOnly {
                    if vm.openingSource == option.bundle {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(L10n.text("Открыть")).font(.system(size: 10.5)).foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.forward.app").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                OrbSelectionMark(selected: selected)
            }.modifier(OrbPickerRow(height: Self.row, hovered: interaction.hovered == id))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(vm.active ? vm.switchingModels : !vm.canChooseSource).onHover { inside in
            if inside { interaction.hovered = id } else if interaction.hovered == id { interaction.hovered = nil }
        }.accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(L10n.text(option.isInstalledOnly ? "Запустить и выбрать источником" : "Выбрать источник"))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if expanded {
                Divider().padding(.horizontal, 12)
                if options.isEmpty {
                    Text(L10n.text("Нет доступных приложений")).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(options) { option in appRow(option) }
                        }
                    }.padding(.horizontal, 5)
                }
                if !vm.autoSource {
                    Divider().padding(.horizontal, 12)
                    Button { choose(.automatic) } label: {
                        Label(L10n.text("Вернуть автовыбор"), systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 13)
                            .frame(height: Self.row).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }.preferredColorScheme(.dark)
            .confirmationDialog(L10n.text("Переключить источник звонка?"), isPresented: Binding(
                get: { interaction.pending != nil }, set: { if !$0 { interaction.pending = nil } }
            ), presenting: interaction.pending) { target in
                Button(L10n.format("Переключить на {0}", target.name)) { select(interaction.pendingChoice, target, interaction.pendingRecords) }
                Button(L10n.text("Отмена"), role: .cancel) {}
            } message: { _ in
                Text(L10n.text((interaction.pendingRecords ? L10n.text("Подтверди согласие участников нового источника на перевод и локальную запись. ") : L10n.text("Подтверди согласие участников нового источника на перевод. ")) + L10n.text(vm.sourceHandoffConsentDescription)))
            }
    }
}
