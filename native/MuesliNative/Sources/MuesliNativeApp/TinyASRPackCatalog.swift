import Foundation
import MuesliCore
import TinyASR

/// A downloadable regional TinyASR INT4 model pack from `TelegramMessenger/TinyASR`.
struct TinyASRPack: Identifiable, Hashable, Codable, Sendable {
    /// Stable pack identifier matching the `.tzf` stem (e.g. `"en-ru-uk"`).
    let id: String
    /// Concise human-readable title shown in Models and the pack picker.
    let title: String
    /// Language and script codes inside the `.tzf` file (in upstream order).
    let languageCodes: [String]
    /// Human-readable language names for search, badges, and model cards.
    let languageNames: [String]
    /// Approximate compressed `.tzf.gz` size in MB (excluding the ~6.5 MB shared VAD/LID/para assets).
    let modelSizeMB: Double

    /// Uncompressed model filename on disk (e.g. `"en-ru-uk.tzf"`).
    var modelFileName: String { "\(id).tzf" }
    /// Compressed archive filename on Hugging Face (`models/<id>.tzf.gz`).
    var compressedModelFileName: String { "\(id).tzf.gz" }
    /// Total compressed download size including Silero VAD, TinyLID, and TinyPar (~6.5 MB).
    var totalDownloadSizeMB: Int { Int((modelSizeMB + TinyASRPackCatalog.sharedAssetsSizeMB).rounded()) }
    var estimatedSizeLabel: String { "~\(totalDownloadSizeMB) MB" }

    /// Required compressed files downloaded from `TelegramMessenger/TinyASR/models/`.
    var compressedFiles: Set<String> {
        [
            compressedModelFileName,
            TinyASRPackCatalog.vadCompressedFileName,
            TinyASRPackCatalog.lidCompressedFileName,
            TinyASRPackCatalog.paraCompressedFileName,
        ]
    }

    /// Required uncompressed files expected on disk after verified gunzip-on-install.
    var installedFiles: Set<String> {
        [
            modelFileName,
            TinyASRPackCatalog.vadFileName,
            TinyASRPackCatalog.lidFileName,
            TinyASRPackCatalog.paraFileName,
        ]
    }

    /// True if `query` matches the pack ID, title, or any language name/code.
    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let needle = trimmed.lowercased()
        if id.lowercased().contains(needle) || title.lowercased().contains(needle) {
            return true
        }
        if languageNames.contains(where: { $0.lowercased().contains(needle) }) {
            return true
        }
        if languageCodes.contains(where: { $0.lowercased().contains(needle) }) {
            return true
        }
        return false
    }
}

/// Complete catalog of all 38 TinyASR packs (covering 75 languages and script variants)
/// hosted on Hugging Face under `TelegramMessenger/TinyASR`.
enum TinyASRPackCatalog {
    static let repository = "TelegramMessenger/TinyASR"
    /// Pinned Hugging Face revision matching Apache-2.0 licensed weights.
    static let revision = "72d3693c9cebc8e41cdcf687e4d3c7f7dab0c92e"
    static let remoteSubPath = "models"

    static let vadFileName = "silero_vad.onnx"
    static let vadCompressedFileName = "silero_vad.onnx.gz"
    static let lidFileName = "tinylid.bin"
    static let lidCompressedFileName = "tinylid.bin.gz"
    static let paraFileName = "tinypar.tpar"
    static let paraCompressedFileName = "tinypar.tpar.gz"

    static let sharedInstalledFiles = [vadFileName, lidFileName, paraFileName]
    static let sharedCompressedFiles = [vadCompressedFileName, lidCompressedFileName, paraCompressedFileName]

    /// Combined compressed size of `silero_vad.onnx.gz` (1.9 MB), `tinylid.bin.gz` (3.9 MB),
    /// and `tinypar.tpar.gz` (0.7 MB).
    static let sharedAssetsSizeMB: Double = 6.5

    static let defaultPackID = "en-ru-uk"
    static let autoLanguageCode = "auto"

    /// Regional Arabic dialects supported by the `ar` pack (for search discovery).
    static let arabicDialects: [String] = [
        "Egyptian", "Levantine", "Gulf", "Iraqi", "Moroccan", "Algerian",
        "Tunisian", "Libyan", "Sudanese", "Yemeni", "Mauritanian",
    ]

    /// All 38 regional packs from `TelegramMessenger/TinyASR/models/`.
    static let allPacks: [TinyASRPack] = [
        TinyASRPack(
            id: "en-ru-uk",
            title: "English, Russian, Ukrainian",
            languageCodes: ["en", "ru", "uk"],
            languageNames: ["English", "Russian", "Ukrainian"],
            modelSizeMB: 33.4
        ),
        TinyASRPack(
            id: "en-es-it-pt",
            title: "English, Spanish, Italian, Portuguese",
            languageCodes: ["en", "es", "it", "pt"],
            languageNames: ["English", "Spanish", "Italian", "Portuguese"],
            modelSizeMB: 32.2
        ),
        TinyASRPack(
            id: "fr-de",
            title: "French, German",
            languageCodes: ["fr", "de"],
            languageNames: ["French", "German"],
            modelSizeMB: 32.3
        ),
        TinyASRPack(
            id: "hi-mr-ur",
            title: "Hindi, Marathi, Urdu",
            languageCodes: ["hi", "hi-Deva", "mr", "mr-Deva", "ur"],
            languageNames: ["Hindi", "Marathi", "Urdu"],
            modelSizeMB: 31.8
        ),
        TinyASRPack(
            id: "zh",
            title: "Chinese (Simplified & Traditional)",
            languageCodes: ["zh-Hans", "zh-Hant"],
            languageNames: ["Chinese (Simplified)", "Chinese (Traditional)"],
            modelSizeMB: 37.2
        ),
        TinyASRPack(
            id: "ja",
            title: "Japanese",
            languageCodes: ["ja", "ja-Hira", "ja-Kana"],
            languageNames: ["Japanese", "Japanese (Hiragana)", "Japanese (Katakana)"],
            modelSizeMB: 37.0
        ),
        TinyASRPack(
            id: "ko",
            title: "Korean",
            languageCodes: ["ko"],
            languageNames: ["Korean"],
            modelSizeMB: 36.0
        ),
        TinyASRPack(
            id: "ar",
            title: "Arabic (Standard + 11 dialects)",
            languageCodes: ["ar", "ar-EG", "ar-Levantine", "ar-Gulf", "ar-IQ", "ar-MA", "ar-DZ", "ar-TN", "ar-LY", "ar-SD", "ar-YE", "ar-MR"],
            languageNames: ["Arabic"],
            modelSizeMB: 31.3
        ),
        TinyASRPack(
            id: "nl-sv-no-da-is-af",
            title: "Dutch, Swedish, Norwegian, Danish, Icelandic, Afrikaans",
            languageCodes: ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"],
            languageNames: ["Dutch", "Swedish", "Norwegian (Bokmål)", "Norwegian (Nynorsk)", "Danish", "Icelandic", "Afrikaans"],
            modelSizeMB: 36.5
        ),
        TinyASRPack(
            id: "pl-cs-sk",
            title: "Polish, Czech, Slovak",
            languageCodes: ["pl", "cs", "sk"],
            languageNames: ["Polish", "Czech", "Slovak"],
            modelSizeMB: 31.8
        ),
        TinyASRPack(
            id: "bg-sr-hr-bs-sl-mk",
            title: "Bulgarian, Serbian, Croatian, Bosnian, Slovenian, Macedonian",
            languageCodes: ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"],
            languageNames: ["Bulgarian", "Serbian (Cyrillic)", "Serbian (Latin)", "Croatian", "Bosnian", "Slovenian", "Macedonian"],
            modelSizeMB: 35.8
        ),
        TinyASRPack(
            id: "tr-az",
            title: "Turkish, Azerbaijani",
            languageCodes: ["tr", "az"],
            languageNames: ["Turkish", "Azerbaijani"],
            modelSizeMB: 31.3
        ),
        TinyASRPack(
            id: "id-ms",
            title: "Indonesian, Malay",
            languageCodes: ["id", "ms"],
            languageNames: ["Indonesian", "Malay"],
            modelSizeMB: 31.3
        ),
        TinyASRPack(
            id: "vi",
            title: "Vietnamese",
            languageCodes: ["vi"],
            languageNames: ["Vietnamese"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "th-lo",
            title: "Thai, Lao",
            languageCodes: ["th", "lo"],
            languageNames: ["Thai", "Lao"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "ta-te-kn-ml",
            title: "Tamil, Telugu, Kannada, Malayalam",
            languageCodes: ["ta", "te", "kn", "ml"],
            languageNames: ["Tamil", "Telugu", "Kannada", "Malayalam"],
            modelSizeMB: 37.0
        ),
        TinyASRPack(
            id: "gu-bn-pa-si-or-as",
            title: "Gujarati, Bengali, Punjabi, Sinhala, Odia, Assamese",
            languageCodes: ["gu", "bn", "pa", "si", "or", "as"],
            languageNames: ["Gujarati", "Bengali", "Punjabi", "Sinhala", "Odia", "Assamese"],
            modelSizeMB: 36.5
        ),
        TinyASRPack(
            id: "bn",
            title: "Bengali (Dedicated)",
            languageCodes: ["bn"],
            languageNames: ["Bengali"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "fa",
            title: "Persian",
            languageCodes: ["fa"],
            languageNames: ["Persian"],
            modelSizeMB: 35.8
        ),
        TinyASRPack(
            id: "en-fa",
            title: "English, Persian",
            languageCodes: ["en", "fa"],
            languageNames: ["English", "Persian"],
            modelSizeMB: 30.1
        ),
        TinyASRPack(
            id: "he",
            title: "Hebrew",
            languageCodes: ["he"],
            languageNames: ["Hebrew"],
            modelSizeMB: 36.1
        ),
        TinyASRPack(
            id: "el",
            title: "Greek",
            languageCodes: ["el"],
            languageNames: ["Greek"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "hu-fi-et",
            title: "Hungarian, Finnish, Estonian",
            languageCodes: ["hu", "fi", "et"],
            languageNames: ["Hungarian", "Finnish", "Estonian"],
            modelSizeMB: 36.2
        ),
        TinyASRPack(
            id: "ro-sq",
            title: "Romanian, Albanian",
            languageCodes: ["ro", "sq"],
            languageNames: ["Romanian", "Albanian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "lt-lv",
            title: "Lithuanian, Latvian",
            languageCodes: ["lt", "lv"],
            languageNames: ["Lithuanian", "Latvian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "yue",
            title: "Cantonese",
            languageCodes: ["yue"],
            languageNames: ["Cantonese"],
            modelSizeMB: 37.9
        ),
        TinyASRPack(
            id: "uz",
            title: "Uzbek",
            languageCodes: ["en", "uz-Latn", "uz-Latin-Russian", "uz-Cyrl"],
            languageNames: ["English", "Uzbek (Latin)", "Uzbek (Mixed)", "Uzbek (Cyrillic)"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "kk-ky",
            title: "Kazakh, Kyrgyz",
            languageCodes: ["kk", "ky"],
            languageNames: ["Kazakh", "Kyrgyz"],
            modelSizeMB: 36.0
        ),
        TinyASRPack(
            id: "ka-hy",
            title: "Georgian, Armenian",
            languageCodes: ["ka", "hy"],
            languageNames: ["Georgian", "Armenian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "ku",
            title: "Kurdish (Kurmanji & Sorani)",
            languageCodes: ["ku-Kurmanji", "ku-Sorani"],
            languageNames: ["Kurdish (Kurmanji)", "Kurdish (Sorani)"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "tt-ba",
            title: "Tatar, Bashkir",
            languageCodes: ["tt", "ba"],
            languageNames: ["Tatar", "Bashkir"],
            modelSizeMB: 36.0
        ),
        TinyASRPack(
            id: "be",
            title: "Belarusian",
            languageCodes: ["be"],
            languageNames: ["Belarusian"],
            modelSizeMB: 35.1
        ),
        TinyASRPack(
            id: "am",
            title: "Amharic",
            languageCodes: ["am"],
            languageNames: ["Amharic"],
            modelSizeMB: 35.0
        ),
        TinyASRPack(
            id: "my",
            title: "Burmese",
            languageCodes: ["my"],
            languageNames: ["Burmese"],
            modelSizeMB: 34.2
        ),
        TinyASRPack(
            id: "en-km",
            title: "English, Khmer",
            languageCodes: ["en", "km"],
            languageNames: ["English", "Khmer"],
            modelSizeMB: 30.1
        ),
        TinyASRPack(
            id: "mn",
            title: "Mongolian",
            languageCodes: ["mn"],
            languageNames: ["Mongolian"],
            modelSizeMB: 35.0
        ),
        TinyASRPack(
            id: "tg",
            title: "Tajik",
            languageCodes: ["tg"],
            languageNames: ["Tajik"],
            modelSizeMB: 35.0
        ),
        TinyASRPack(
            id: "tk",
            title: "Turkmen",
            languageCodes: ["tk"],
            languageNames: ["Turkmen"],
            modelSizeMB: 35.0
        ),
    ]

    static let defaultPack: TinyASRPack = pack(id: defaultPackID)!

    static func pack(id: String) -> TinyASRPack? {
        allPacks.first { $0.id == id }
    }

    /// All distinct language/script names covered across all 38 packs.
    static var allLanguageNames: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for pack in allPacks {
            for name in pack.languageNames where seen.insert(name).inserted {
                result.append(name)
            }
        }
        return result.sorted()
    }

    /// Deduplicated `(code, name)` list for `ModelLanguageSearchIndex`.
    static let allUniqueInputLanguages: [(code: String, name: String)] = {
        var seenCodes = Set<String>()
        var result: [(code: String, name: String)] = []
        for pack in allPacks {
            for code in pack.languageCodes {
                let canonical: String
                if code.hasPrefix("ar-") {
                    canonical = "ar"
                } else if code == "hi-Deva" {
                    canonical = "hi"
                } else if code == "mr-Deva" {
                    canonical = "mr"
                } else {
                    canonical = code
                }
                guard seenCodes.insert(canonical).inserted else { continue }
                let label = TinyASRLanguageCodeDisplay.label(for: canonical)
                result.append((code: canonical, name: label))
            }
        }
        return result
    }()

    /// Chooses the best default pack for the user's preferred locales, falling back to `en-ru-uk`.
    static func recommendedPack(for preferredLanguages: [String] = Locale.preferredLanguages) -> TinyASRPack {
        for raw in preferredLanguages {
            let normalized = raw.replacingOccurrences(of: "_", with: "-").lowercased()
            let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
            if base == "nb" || base == "nn" || base == "no" {
                if let nordic = pack(id: "nl-sv-no-da-is-af") { return nordic }
            }
            if base == "yue" {
                if let yue = pack(id: "yue") { return yue }
            }
            if base == "bn" {
                if let bn = pack(id: "bn") { return bn }
            }
            if base == "fa" {
                if let fa = pack(id: "fa") { return fa }
            }
            if let match = allPacks.first(where: { pack in
                pack.languageCodes.contains { code in
                    let c = code.replacingOccurrences(of: "_", with: "-").lowercased()
                    return c == normalized || c.split(separator: "-").first.map(String.init) == base
                }
            }) {
                return match
            }
        }
        return defaultPack
    }
}

enum TinyASRLanguageCodeDisplay {
    static func label(for code: String) -> String {
        switch code {
        case TinyASRPackCatalog.autoLanguageCode: return "Auto Detect"
        case "zh-Hans": return "Chinese (Simplified)"
        case "zh-Hant": return "Chinese (Traditional)"
        case "hi-Deva": return "Hindi (Pure Devanagari)"
        case "mr-Deva": return "Marathi (Pure Devanagari)"
        case "sr": return "Serbian (Cyrillic)"
        case "sr_latn": return "Serbian (Latin)"
        case "no-Bokmål": return "Norwegian (Bokmål)"
        case "no-Nynorsk": return "Norwegian (Nynorsk)"
        case "ja": return "Japanese (Standard)"
        case "ja-Hira": return "Japanese (Hiragana)"
        case "ja-Kana": return "Japanese (Katakana)"
        case "uz-Latn": return "Uzbek (Latin)"
        case "uz-Latin-Russian": return "Uzbek (Mixed)"
        case "uz-Cyrl": return "Uzbek (Cyrillic)"
        case "ku-Kurmanji": return "Kurdish (Kurmanji)"
        case "ku-Sorani": return "Kurdish (Sorani)"
        case "ar": return "Arabic (Standard)"
        case "ar-EG": return "Arabic (Egyptian)"
        case "ar-Levantine": return "Arabic (Levantine)"
        case "ar-Gulf": return "Arabic (Gulf)"
        case "ar-IQ": return "Arabic (Iraqi)"
        case "ar-MA": return "Arabic (Moroccan)"
        case "ar-DZ": return "Arabic (Algerian)"
        case "ar-TN": return "Arabic (Tunisian)"
        case "ar-LY": return "Arabic (Libyan)"
        case "ar-SD": return "Arabic (Sudanese)"
        case "ar-YE": return "Arabic (Yemeni)"
        case "ar-MR": return "Arabic (Mauritanian)"
        default:
            return Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
        }
    }
}

enum TinyASRContextBuilder {
    /// Builds a vocabulary-biasing `TinyASRContext` from enabled Muesli custom vocabulary
    /// entries, excluding shortcuts.
    static func context(from words: [CustomWord], enabled: Bool = true, maxLength: Int = 1024) -> TinyASRContext? {
        guard enabled else { return nil }
        let terms = words.compactMap { entry -> String? in
            guard entry.isEnabled, entry.kind == .vocabulary else { return nil }
            let trimmed = entry.word.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !terms.isEmpty else { return nil }
        var joined = ""
        for term in terms {
            let candidate = joined.isEmpty ? term : "\(joined), \(term)"
            if candidate.count > maxLength { break }
            joined = candidate
        }
        guard !joined.isEmpty else { return nil }
        return TinyASRContext(title: joined)
    }
}
