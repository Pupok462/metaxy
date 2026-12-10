import SwiftUI

/// The call pair stays visible while either direction is chosen from the list.
struct CallLanguagePicker: View {
    @ObservedObject var vm: Interpreter
    @Binding var direction: MeetingLanguageDirection
    let close: () -> Void
    var allowsClose = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(L10n.text("Языки звонка")).font(OrbPanelStyle.titleFont)
                Spacer(minLength: 2)
                Button {
                    vm.selectLanguagePair(vm.languagePair.reversed)
                } label: {
                    Image(systemName: "arrow.left.arrow.right").font(.system(size: 12, weight: .medium))
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(StudioGlassPressStyle())
                    .disabled(!vm.canChangeLanguages || vm.target == vm.outTarget)
                    .opacity(vm.canChangeLanguages && vm.target != vm.outTarget ? 1 : 0.4)
                    .accessibilityLabel(L10n.text("Поменять языки местами"))
                    .help(L10n.text("Поменять языки местами"))
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                        .frame(width: 26, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!allowsClose).accessibilityLabel(L10n.text("Закрыть раздел"))
            }.padding(.horizontal, 12).frame(height: 35)
            HStack(spacing: 6) {
                ForEach(MeetingLanguageDirection.allCases, id: \.self) { item in
                    CallLanguageCard(direction: item, value: item.name(in: vm), selected: direction == item) {
                        direction = item
                    }
                }
            }.padding(.horizontal, 10).padding(.bottom, 4)
            MeetingLanguageChoices(languages: MeetingLanguageDirection.catalog,
                                   selection: direction.value(in: vm)) { code in
                direction.select(code, in: vm)
            }.disabled(!vm.canChangeLanguages).padding(.top, 3).id(direction)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notebookHitZone()
    }
}

/// Small selectors keep the role outside the button's visual boundary.
private struct CallLanguageCard: View {
    let direction: MeetingLanguageDirection
    let value: String
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.text(direction == .mine ? "Я" : "Собеседник"))
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .padding(.horizontal, 2)
                HStack(spacing: 5) {
                    Text(value).font(.system(size: 12, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7).frame(height: 24)
                .background(.primary.opacity(selected ? 0.08 : hovered ? 0.04 : 0.025),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(.primary.opacity(selected ? 0.30 : 0.10), lineWidth: selected ? 1 : 0.65)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(StudioGlassPressStyle())
            .accessibilityLabel(L10n.text(direction.title)).accessibilityValue(value)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(L10n.text("Изменить: ") + L10n.text(direction.title))
            .onHover { hovered = $0 }
    }
}
