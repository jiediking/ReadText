import Foundation

enum AppLanguage: String, CaseIterable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case japanese = "ja"

    private static let preference = "interfaceLanguage"

    var name: String {
        switch self {
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .japanese: "日本語"
        }
    }

    static func saved(in defaults: UserDefaults = .standard) -> AppLanguage {
        defaults.string(forKey: preference).flatMap(AppLanguage.init(rawValue:)) ?? .english
    }

    func save(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preference)
    }

    func text(_ resource: LocalizedStringResource) -> String {
        var localized = resource
        localized.locale = Locale(identifier: rawValue)
        return String(localized: localized)
    }
}

enum HighlightMode: String, CaseIterable, Sendable {
    case word
    case sentence

    private static let preference = "readingHighlightMode"

    var label: LocalizedStringResource {
        switch self {
        case .word: "Word by Word"
        case .sentence: "Sentence by Sentence"
        }
    }

    static func saved(in defaults: UserDefaults = .standard) -> HighlightMode {
        defaults.string(forKey: preference).flatMap(HighlightMode.init(rawValue:)) ?? .word
    }

    func save(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preference)
    }
}

protocol AppLocalizedError: LocalizedError {
    var message: LocalizedStringResource { get }
}

extension AppLocalizedError {
    var errorDescription: String? { AppLanguage.english.text(message) }
}

extension LocalizedStringResource {
    init(describing error: Error) {
        if let error = error as? AppLocalizedError {
            self = error.message
        } else {
            self = "\(error.localizedDescription)"
        }
    }
}
