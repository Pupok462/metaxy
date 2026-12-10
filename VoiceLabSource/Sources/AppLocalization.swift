import Foundation
import SwiftUI

/// Interface language is independent from the languages sent to speech APIs.
enum AppLanguage: String, CaseIterable, Identifiable {
    case russian = "ru", english = "en", spanish = "es", french = "fr", german = "de"
    case portuguese = "pt", italian = "it", chinese = "zh-Hans", japanese = "ja", korean = "ko"

    static let storageKey = "studio.interfaceLanguage"
    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }
    var nativeName: String {
        switch self {
        case .russian: return "Русский"
        case .english: return "English"
        case .spanish: return "Español"
        case .french: return "Français"
        case .german: return "Deutsch"
        case .portuguese: return "Português"
        case .italian: return "Italiano"
        case .chinese: return "简体中文"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        }
    }
    static func system(preferredLanguages: [String] = Locale.preferredLanguages) -> Self {
        for identifier in preferredLanguages {
            let code = identifier.replacingOccurrences(of: "_", with: "-").lowercased()
                .split(separator: "-").first.map(String.init) ?? ""
            if code == "zh" { return .chinese }
            if let language = Self(rawValue: code) { return language }
        }
        return .english
    }
    static func stored(in defaults: UserDefaults = .standard, preferredLanguages: [String] = Locale.preferredLanguages) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? system(preferredLanguages: preferredLanguages)
    }
    func persist(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

/// Keep protocol values, logs, stored transcripts and translation prompts in
/// their original language. Only call this at presentation boundaries.
enum L10n {
    private static let testingInRussian = CommandLine.arguments.contains("--self-test") ||
        CommandLine.arguments.contains("--ui-smoke") ||
        CommandLine.arguments.contains("--ui-smoke-loopback") ||
        CommandLine.arguments.contains("--orb-language-test")
    static var language: AppLanguage { testingInRussian ? .russian : .stored() }

    private struct Catalog: Decodable { let languages: [String]; let entries: [String: [String]] }
    private static let catalog: Catalog? = {
        guard let url = Bundle.main.url(forResource: "Localizations", withExtension: "json"),
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(Catalog.self, from: data),
              value.languages == AppLanguage.allCases.map(\.rawValue) else { return nil }
        return value
    }()
    static let entries = catalog?.entries ?? [:]
    static var catalogIsComplete: Bool {
        !entries.isEmpty && entries.allSatisfy { key, values in
            values.count == AppLanguage.allCases.count && values.first == key &&
                values.allSatisfy { !$0.isEmpty && placeholders($0).sorted() == placeholders(key).sorted() &&
                    printfTokens($0) == printfTokens(key) }
        }
    }
    private static let token = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)
    private static let printfToken = try! NSRegularExpression(pattern: #"(?<!%)%[-+0#]*\d*(?:\.\d+)?[diufFeEgG@]"#)
    private static func printfTokens(_ value: String) -> [String] {
        printfToken.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
            (value as NSString).substring(with: $0.range)
        }
    }
    private static func numbered(_ value: String) -> String {
        var result = value
        let matches = printfToken.matches(in: value, range: NSRange(value.startIndex..., in: value))
        guard !matches.isEmpty else { return value }
        for (index, match) in matches.enumerated().reversed() {
            if let range = Range(match.range, in: result) { result.replaceSubrange(range, with: "{\(index)}") }
        }
        return result.replacingOccurrences(of: "%%", with: "%")
    }
    private static func placeholders(_ value: String) -> [String] {
        token.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
            (value as NSString).substring(with: $0.range)
        }
    }

    /// Arguments are opaque data. One pass supports reordering and never treats
    /// a device name, transcript, API key or another placeholder as UI source.
    static func format(_ source: String, _ arguments: String..., language: AppLanguage = L10n.language) -> String {
        substitute(translation(source, language: language) ?? source, arguments: arguments)
    }
    private static func substitute(_ template: String, arguments: [String]) -> String {
        var result = template
        for match in token.matches(in: template, range: NSRange(template.startIndex..., in: template)).reversed() {
            guard let index = Int((template as NSString).substring(with: match.range(at: 1))),
                  arguments.indices.contains(index), let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: arguments[index])
        }
        return result
    }
    private static func translation(_ source: String, language: AppLanguage) -> String? {
        guard let index = AppLanguage.allCases.firstIndex(of: language), let values = entries[source],
              values.indices.contains(index), !values[index].isEmpty else { return nil }
        return values[index]
    }
    private struct Template {
        let source: String
        let pattern: NSRegularExpression
        let arguments: [Int]
        let specificity: Int
    }
    /// Compatibility for existing status/error strings assembled by backends.
    /// New UI code should use format so arguments never need to be inferred.
    private static let templates: [Template] = entries.keys.compactMap { key in
        let source = numbered(key)
        let formats = printfTokens(key)
        let matches = token.matches(in: source, range: NSRange(source.startIndex..., in: source))
        guard !matches.isEmpty else { return nil }
        var pattern = "^", cursor = source.startIndex, arguments: [Int] = [], specificity = 0
        for match in matches {
            guard let range = Range(match.range, in: source),
                  let index = Int((source as NSString).substring(with: match.range(at: 1))) else { return nil }
            let literal = String(source[cursor..<range.lowerBound])
            specificity += literal.count
            let numeric = (formats.indices.contains(index) && !formats[index].hasSuffix("@")) ||
                ["{0} с", "{0} мин", "{0} мс"].contains(key)
            let capture = numeric ? #"([+-]?(?:[0-9]+(?:[.,][0-9]+)?|nan|inf))"# : "(.*?)"
            pattern += NSRegularExpression.escapedPattern(for: literal) + capture
            arguments.append(index); cursor = range.upperBound
        }
        let tail = String(source[cursor...]); specificity += tail.count
        pattern += NSRegularExpression.escapedPattern(for: tail) + "$"
        guard specificity >= 2, let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { return nil }
        return Template(source: key, pattern: regex, arguments: arguments, specificity: specificity)
    }.sorted { $0.specificity == $1.specificity ? $0.source < $1.source : $0.specificity > $1.specificity }
    private static let prefixes = entries.keys.filter { $0.hasSuffix(" ") && !$0.hasPrefix(" ") }
        .sorted { $0.count > $1.count }

    static func text(_ source: String, language: AppLanguage = L10n.language) -> String {
        guard language != .russian, !source.isEmpty else { return source }
        if let value = translation(source, language: language) { return value }
        let range = NSRange(source.startIndex..., in: source)
        let prefix = prefixes.first { source.hasPrefix($0) }
        for template in templates {
            guard let match = template.pattern.firstMatch(in: source, range: range), match.range == range,
                  let translated = translation(template.source, language: language) else { continue }
            // Prefer a known longer phrase over a broad pattern such as
            // “Speaker {0}” swallowing “Speaker hears EN”.
            if let prefix, prefix.count > template.specificity { break }
            var arguments = Array(repeating: "", count: (template.arguments.max() ?? 0) + 1)
            var seen: [Int: String] = [:], valid = true
            for (offset, index) in template.arguments.enumerated() {
                let value = (source as NSString).substring(with: match.range(at: offset + 1))
                if let previous = seen[index], previous != value { valid = false; break }
                arguments[index] = value; seen[index] = value
            }
            if valid { return substitute(numbered(translated), arguments: arguments) }
        }
        if let prefix {
            if let translated = translation(prefix, language: language) {
                return translated + text(String(source.dropFirst(prefix.count)), language: language)
            }
        }
        for separator in ["\n", " · ", ": ", "; ", "   "] where source.contains(separator) {
            return source.components(separatedBy: separator).map { text($0, language: language) }.joined(separator: separator)
        }
        return source
    }

    static func languageName(_ code: String, russian: String) -> String {
        language == .russian ? russian : (language.locale.localizedString(forLanguageCode: code) ?? code)
    }
}

struct AppLanguageChoices: View {
    @AppStorage(AppLanguage.storageKey) private var selection = AppLanguage.stored().rawValue
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("Язык интерфейса меняется сразу и не влияет на языки разговора."))
                .modifier(VoiceSettingNote())
                .fixedSize(horizontal: false, vertical: true)
            ForEach(AppLanguage.allCases) { language in
                VoiceSettingChoice(title: language.nativeName,
                                   badge: language == .chinese ? "ZH" : language.rawValue.uppercased(),
                                   selected: (AppLanguage(rawValue: selection) ?? AppLanguage.stored()) == language, translateTitle: false) {
                    selection = language.rawValue
                }
                .accessibilityIdentifier("app-language." + language.rawValue)
            }
        }.padding(.horizontal, 6)
    }
}
