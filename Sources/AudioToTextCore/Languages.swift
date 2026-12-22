import Foundation
import whisper

public struct WhisperLanguage: Identifiable, Hashable, Sendable {
    /// whisper language code, e.g. "uk"; "auto" means detect.
    public let code: String
    public let name: String

    public var id: String { code }

    public static let auto = WhisperLanguage(code: "auto", name: "Auto-detect")
}

public enum WhisperLanguages {
    /// Shown first in pickers: the languages this app is mostly used with.
    public static let commonCodes = ["uk", "en", "pl", "de", "fr", "es", "it", "ru"]

    /// Every language the bundled whisper.cpp knows, sorted by English name.
    public static let all: [WhisperLanguage] = {
        let english = Locale(identifier: "en")
        return (0...whisper_lang_max_id()).map { id in
            let code = String(cString: whisper_lang_str(id))
            let name =
                english.localizedString(forLanguageCode: code)
                ?? String(cString: whisper_lang_str_full(id)).capitalized
            return WhisperLanguage(code: code, name: name)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()

    public static var common: [WhisperLanguage] {
        commonCodes.compactMap { code in all.first { $0.code == code } }
    }

    public static var others: [WhisperLanguage] {
        all.filter { !commonCodes.contains($0.code) }
    }

    /// "auto" or a code the bundled whisper.cpp knows.
    public static func isSupported(_ code: String) -> Bool {
        code == WhisperLanguage.auto.code || all.contains { $0.code == code }
    }

    public static func name(for code: String) -> String {
        code == WhisperLanguage.auto.code ? WhisperLanguage.auto.name : all.first { $0.code == code }?.name ?? code
    }
}
