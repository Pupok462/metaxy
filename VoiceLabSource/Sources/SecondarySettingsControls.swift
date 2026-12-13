import SwiftUI

/// Settings use a calmer, roomier rhythm than the compact orb menus.
enum SettingsPanelStyle {
    static let titleFont = Font.system(size: 14, weight: .semibold)
    static let bodyFont = Font.system(size: 13, weight: .regular)
    static let detailFont = Font.system(size: 11.5, weight: .regular)
    static let fieldFont = Font.system(size: 12.5, weight: .regular)
    static let row: CGFloat = 32
    static let stackedRow: CGFloat = 42
    static let controlRow: CGFloat = 36
    static let contentInset: CGFloat = 6
    static let headerTopInset: CGFloat = 5
    static let headerHeight = ModelMenuLayout.heading + headerTopInset
}

struct VoiceSettingSwitch: View {
    let title: String
    let icon: String
    @Binding var value: Bool

    var body: some View {
        Toggle(isOn: $value) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 16)).foregroundStyle(StudioGlassPalette.icon).frame(width: 21)
                Text(L10n.text(title)).font(SettingsPanelStyle.bodyFont)
            }
        }.toggleStyle(VoiceSettingSwitchStyle()).accessibilityLabel(L10n.text(title))
    }
}

struct VoiceSettingSwitchStyle: ToggleStyle {
    var tint = StudioGlassPalette.activeTrack
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 7) {
                configuration.label
                Spacer(minLength: 2)
                Capsule()
                    .fill(configuration.isOn ? tint : Color.primary.opacity(0.16))
                    .overlay { Capsule().strokeBorder(.white.opacity(configuration.isOn ? 0.23 : 0.34), lineWidth: 0.7) }
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: compact ? 13 : 15, height: compact ? 13 : 15)
                            .shadow(color: .black.opacity(0.22), radius: 1, y: 1).padding(.horizontal, 2)
                    }.frame(width: compact ? 30 : 34, height: compact ? 17 : 19)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: configuration.isOn)
            }.padding(.horizontal, 8).padding(.vertical, 3)
                .frame(minHeight: compact ? 30 : SettingsPanelStyle.controlRow).contentShape(Rectangle())
        }.buttonStyle(.plain).opacity(enabled ? 1 : 0.55)
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

private final class ChoiceHover: ObservableObject {
    @Published var active = false
}

struct VoiceSettingChoice: View {
    let title: String
    var symbol: String? = nil
    var badge: String? = nil
    var detail: String? = nil
    let selected: Bool
    var translateTitle = true
    let choose: () -> Void
    @StateObject private var hover = ChoiceHover()

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 10) {
                if let badge {
                    Text(badge).font(.system(size: 9, weight: .semibold)).foregroundStyle(StudioGlassPalette.icon)
                        .frame(width: 25, height: 18)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
                } else if let symbol {
                    Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(StudioGlassPalette.icon).frame(width: 21)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(translateTitle ? L10n.text(title) : title).lineLimit(1)
                    if let detail {
                        Text(verbatim: detail).font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                OrbSelectionMark(selected: selected)
            }.padding(.horizontal, 8).frame(height: detail == nil ? SettingsPanelStyle.row : SettingsPanelStyle.stackedRow)
                .background(Color.primary.opacity(hover.active ? 0.11 : selected ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.font(SettingsPanelStyle.bodyFont).buttonStyle(.plain)
            .accessibilityLabel(translateTitle ? L10n.text(title) : title)
            .accessibilityValue(detail ?? "")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onHover { hover.active = $0 }
    }
}

struct VoiceSettingNote: ViewModifier {
    func body(content: Content) -> some View {
        content.font(SettingsPanelStyle.detailFont).foregroundStyle(.secondary).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 6)
    }
}

struct VoiceSettingPickerRow: View {
    let title: String
    let icon: String?
    let value: String
    var fieldWidth: CGFloat = 108
    var expanded = false
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 9) {
                if let icon { Image(systemName: icon).font(.system(size: 16)).foregroundStyle(StudioGlassPalette.icon).frame(width: 21) }
                if !title.isEmpty { Text(L10n.text(title)); Spacer(minLength: 2) }
                HStack(spacing: 3) {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium)).rotationEffect(.degrees(expanded ? 180 : 0))
                }.font(SettingsPanelStyle.fieldFont).padding(.horizontal, 9).frame(width: title.isEmpty ? nil : fieldWidth)
                    .frame(minHeight: 26)
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.31), lineWidth: 0.7) }
            }.padding(.horizontal, 8).frame(minHeight: SettingsPanelStyle.controlRow).contentShape(Rectangle())
        }.font(SettingsPanelStyle.bodyFont).buttonStyle(.plain)
            .accessibilityLabel(L10n.text(title.isEmpty ? "Выбрать звонок" : title)).accessibilityValue(value)
    }
}

private final class LanguageSearch: ObservableObject {
    @Published var query = ""
}

struct MeetingLanguageChoices: View {
    let languages: [(String, String)]
    let selection: String
    let choose: (String) -> Void
    @StateObject private var search = LanguageSearch()

    var body: some View {
        let query = search.query
        let options = languages.filter { query.isEmpty || $0.0.localizedCaseInsensitiveContains(query) || $0.1.localizedCaseInsensitiveContains(query) }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L10n.text("Найти язык"), text: $search.query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { search.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel(L10n.text("Очистить поиск"))
                }
            }.font(.system(size: 12)).padding(.horizontal, 8).frame(height: 26)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.17), lineWidth: 0.65) }
            if options.isEmpty {
                Text(L10n.text("Язык не найден")).modifier(VoiceSettingNote())
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(options, id: \.0) { code, name in
                            VoiceSettingChoice(title: name, badge: code.uppercased(), selected: selection == code, translateTitle: false) { choose(code) }
                        }
                    }
                }.frame(height: CGFloat(min(6, options.count)) * SettingsPanelStyle.row)
            }
        }.padding(.horizontal, 7)
    }
}


// Both session launch and the preferences page use the same language pair.
enum MeetingLanguageDirection: String, CaseIterable {
    case mine, peer
    static var catalog: [(String, String)] { [("ru","Русский"),("en","Английский"),("es","Испанский"),("fr","Французский"),("de","Немецкий"),("it","Итальянский"),("pt","Португальский"),("ja","Японский"),("ko","Корейский"),("zh","Китайский"),("hi","Хинди"),("id","Индонезийский"),("vi","Вьетнамский")].map { ($0.0, L10n.languageName($0.0, russian: $0.1)) } }
    var title: String { self == .mine ? "Мой язык" : "Язык собеседника" }
    var icon: String { self == .mine ? "ellipsis.bubble" : "character.bubble" }

    @MainActor func value(in vm: Interpreter) -> String {
        self == .mine ? vm.target : vm.outTarget
    }

    @MainActor func name(in vm: Interpreter) -> String {
        let code = value(in: vm)
        return Self.catalog.first { $0.0 == code }?.1 ?? code
    }

    @MainActor @discardableResult func select(_ code: String, in vm: Interpreter) -> Bool {
        vm.selectLanguagePair(.init(mine: self == .mine ? code : vm.target,
                                    peer: self == .peer ? code : vm.outTarget))
    }
}

struct MeetingLanguageRows: View {
    @ObservedObject var vm: Interpreter
    var showIcons = true
    let open: (MeetingLanguageDirection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(MeetingLanguageDirection.allCases, id: \.self) { direction in
                VoiceSettingPickerRow(title: direction.title, icon: showIcons ? direction.icon : nil,
                                      value: direction.name(in: vm), fieldWidth: showIcons ? 112 : 132) {
                    open(direction)
                }.disabled(!vm.canChangeLanguages)
                if direction == .mine { Divider() }
            }
            if vm.active {
                Text(L10n.text("При смене языка перевод ненадолго переподключится. Запись продолжится.")).modifier(VoiceSettingNote())
            }
        }.padding(.horizontal, 6)
    }
}
