import Foundation
import Carbon

@MainActor enum AppLocalizationTests {
    static func run() {
        let check = SelfTests.assert
        let languages = AppLanguage.allCases
        check(languages.count == 10 && Set(languages.map(\.rawValue)).count == 10,
              "interface language: ten unique choices")
        check(Set(languages.map(\.nativeName)).count == 10, "interface language: recognizable native names")
        check(L10n.entries.count >= 1700 && L10n.catalogIsComplete,
              "interface language: complete bundled catalog with valid placeholders")
        check(Set(Bundle.main.localizations) == Set(languages.map(\.rawValue)),
              "interface language: macOS bundle declares all ten localizations")
        for (index, language) in languages.enumerated() {
            check(L10n.entries.values.allSatisfy { $0.count == languages.count && !$0[index].isEmpty },
                  "interface language: complete catalog for \(language.rawValue)")
            let settings = L10n.text("Настройки", language: language)
            check(language == .russian ? settings == "Настройки" : settings != "Настройки",
                  "interface language: settings translated for \(language.rawValue)")
            check(L10n.text("GPT-Live", language: language) == "GPT-Live" &&
                  L10n.text("BlackHole 2ch", language: language) == "BlackHole 2ch",
                  "interface language: model and device names preserved for \(language.rawValue)")
            check(L10n.text("Мой язык", language: language) != L10n.text("Язык собеседника", language: language),
                  "interface language: call-language labels remain distinct for \(language.rawValue)")
            let period = ShortcutChord(keyCode: UInt16(kVK_ANSI_Period), modifiers: UInt32(cmdKey))
            let space = ShortcutChord(keyCode: UInt16(kVK_Space), modifiers: UInt32(controlKey))
            check(period.localizedLabel(language: language) == "⌘" + L10n.text("Точка", language: language) &&
                  space.localizedLabel(language: language) == "⌃" + L10n.text("Пробел", language: language),
                  "interface language: combined shortcut key names for \(language.rawValue)")
            let opaque = "Настройки · {1} 🎙️ Mac"
            let formatted = L10n.format("Микрофон {0} недоступен", opaque, language: language)
            check(formatted.contains(opaque) && !formatted.contains("{0}"),
                  "interface language: parameter data remains opaque for \(language.rawValue)")
            let diagnostic = L10n.text(String(format: "Мой голос · задержка %.1f с", 1.5), language: language)
            check(diagnostic.contains("1.5") && (language == .russian || !diagnostic.contains("Мой голос")),
                  "interface language: formatted live diagnostics for \(language.rawValue)")
            let hud = SystemHUDItem.recordingStarted
            var store = SystemHUDStore(); store.show(hud, now: 5)
            let localizedHUD = store.entries[0].item.localized(language: language)
            check(store.entries[0].item == hud && store.entries[0].deadline == 8 &&
                  localizedHUD.kind == hud.kind && localizedHUD.lifetime == hud.lifetime &&
                  (language == .russian || (localizedHUD.title != hud.title && localizedHUD.subtitle != hud.subtitle)),
                  "interface language: HUD changes language without changing event lifetime for \(language.rawValue)")
            let volume = SystemHUDItem.ownVolume(0.5, device: opaque).localized(language: language)
            check(volume.title.contains(opaque),
                  "interface language: HUD preserves custom device names for \(language.rawValue)")
            check(ModelConnectionAdapter.allCases.allSatisfy { adapter in
                let record = ModelConnectionRecord(adapter: adapter)
                return record.localizedName(language: language) == L10n.text(adapter.title, language: language) && record.name == adapter.title
            }, "interface language: default connection names follow \(language.rawValue) without rewriting storage")
            var custom = ModelConnectionRecord(adapter: .appleSpeech)
            custom.name = "Настройки"
            check(custom.localizedName(language: language) == custom.name,
                  "interface language: custom connection name stays opaque for \(language.rawValue)")
            var cloud = ModelConnectionRecord(adapter: .openAITranscription)
            cloud.service = "OpenAI"; cloud.name = "OpenAI · Распознавание"
            check(cloud.localizedName(language: language) == "OpenAI · " + L10n.text("Распознавание", language: language),
                  "interface language: generated cloud connection name follows \(language.rawValue)")
            let permissionURL = Bundle.main.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: language.rawValue)
            let permissions = permissionURL.flatMap { try? Data(contentsOf: $0) }.flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: String]
            }
            check(["NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription", "NSScreenCaptureUsageDescription"].allSatisfy {
                permissions?[$0].map { !$0.isEmpty } == true
            }, "interface language: bundled system permission descriptions for \(language.rawValue)")
        }
        check(L10n.text("Настройки", language: .english) == "Settings" &&
              L10n.text("Субтитры", language: .japanese) == "字幕" &&
              L10n.text("Собеседник слышит EN", language: .english) == "Other speaker hears EN",
              "interface language: exact and dynamic UI translations")
        check(L10n.text("Подготовить мой язык", language: .english) == "Prepare my language" &&
              L10n.text("Подготовка языка…", language: .german) == "Sprache wird vorbereitet…" &&
              L10n.text("Подготовить мой язык", language: .chinese) == "准备我的语言",
              "interface language: language-model preparation uses linguistic meaning")
        check(L10n.text("Оригинальный текст произвольного сообщения", language: .english) ==
              "Оригинальный текст произвольного сообщения", "interface language: unknown text not rewritten")
        check(L10n.format("Позиция {0} из {1}", "3", "5", language: .english) == "Position 3 of 5" &&
              L10n.format("{1} / {0}", "A{1}", "B🙂", language: .japanese) == "B🙂 / A{1}",
              "interface language: reordered parameters and Unicode are substituted once")
        check(L10n.text("Микрофон AirPods 🎙️ недоступен", language: .english) == "Microphone AirPods 🎙️ is unavailable" &&
              L10n.format("{0} с", "3", language: .english) == "3 s",
              "interface language: existing dynamic errors and time units")
        for step in FirstLaunchStep.allCases {
            for language in languages where language != .russian {
                check(L10n.text(step.title, language: language) != step.title &&
                      L10n.text(step.detail, language: language) != step.detail,
                      "interface language: \(language.rawValue) first-launch step \(step.rawValue)")
            }
        }
        check(L10n.text("Подключения", language: .english) == "Connections" &&
              L10n.text("Добавить подключение", language: .english) == "Add connection" &&
              L10n.text("Apple · на устройстве", language: .english) == "Apple · on-device" &&
              L10n.text("Точка", language: .english) == "Period" &&
              L10n.text("Сочетание клавиш", language: .english) == "Keyboard shortcut",
              "interface language: English first-launch connection route and keycap")
        check(L10n.text("Нажмите, чтобы начать", language: .english) == "Click to get started" &&
              L10n.text("Начать знакомство с Metaxy", language: .english) == "Start the Metaxy tour" &&
              L10n.text("Дальше", language: .english) == "Next" &&
              L10n.text("Готово", language: .english) == "Done",
              "interface language: English first-launch controls and accessibility")
        let suite = "VoiceLab.localized-test." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "interface language: test preferences"); return }
        defer { defaults.removePersistentDomain(forName: suite) }
        for (preferences, expected) in [
            (["ru-GB"], AppLanguage.russian), (["en-US"], .english), (["es-MX"], .spanish),
            (["fr_CA"], .french), (["de-DE"], .german), (["pt-BR"], .portuguese),
            (["it-IT"], .italian), (["zh-Hans-CN"], .chinese), (["zh-Hant-TW"], .chinese),
            (["ja-JP"], .japanese), (["ko-KR"], .korean), (["vi-VN", "fr-FR"], .french),
            (["vi-VN"], .english), ([], .english)
        ] {
            check(AppLanguage.stored(in:defaults,preferredLanguages:preferences) == expected,
                  "interface language: fresh profile follows system preferences \(preferences)")
        }
        check(defaults.object(forKey:AppLanguage.storageKey) == nil,
              "interface language: resolving the system default does not overwrite a user choice")
        defaults.set("vi", forKey: "target")
        defaults.set("en", forKey: "outTarget")
        for language in languages {
            language.persist(in: defaults)
            check(AppLanguage.stored(in: defaults,preferredLanguages:["ja-JP", "ru-RU"]) == language &&
                  defaults.string(forKey: "target") == "vi" &&
                  defaults.string(forKey: "outTarget") == "en",
                  "interface language: persist \(language.rawValue) without changing call languages")
        }
        defaults.set("invalid", forKey: AppLanguage.storageKey)
        check(AppLanguage.stored(in: defaults,preferredLanguages:["de-AT"]) == .german,
              "interface language: invalid preference falls back to a supported system language")
        let navigation = PreferencesNavigation()
        navigation.open(.appLanguage)
        check(navigation.page == .appLanguage && navigation.canGoBack &&
              StudioSection.appLanguage.preferencesPage == .appLanguage, "interface language: settings navigation")
        navigation.back()
        check(navigation.page == .home, "interface language: back returns to settings")
    }
}
