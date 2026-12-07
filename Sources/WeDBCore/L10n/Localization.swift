import Foundation
import Observation

/// UI language preference. `system` follows the macOS preferred language list.
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case chinese = "zh-Hans"

    public var id: String { rawValue }

    /// Each language names itself so the picker stays readable whatever the current language is.
    public var displayName: String {
        switch self {
        case .system: return L("Follow System")
        case .english: return "English"
        case .chinese: return "简体中文"
        }
    }
}

@Observable
public final class Localizer: @unchecked Sendable {
    public static let shared = Localizer()
    public static let defaultsKey = "appLanguage"

    public var preference: AppLanguage {
        didSet {
            guard preference != oldValue else { return }
            UserDefaults.standard.set(preference.rawValue, forKey: Self.defaultsKey)
            Self.applyAppleLanguages(preference)
        }
    }

    /// Read through `preference` so SwiftUI views calling `L()` re-render when the language changes.
    public var isChinese: Bool {
        switch preference {
        case .chinese: return true
        case .english: return false
        case .system: return Self.systemPrefersChinese
        }
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AppLanguage.system.rawValue
        preference = AppLanguage(rawValue: raw) ?? .system
    }

    /// Taken from the global domain, because the app domain's `AppleLanguages` is overridden by `applyAppleLanguages`.
    public static let systemPrefersChinese: Bool = {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let langs = global?["AppleLanguages"] as? [String] ?? Locale.preferredLanguages
        return langs.first?.lowercased().hasPrefix("zh") ?? false
    }()

    /// Menu items supplied by AppKit (Edit, Window, Quit, …) are localized from `AppleLanguages` at launch,
    /// so they follow the in-app choice after a relaunch.
    public static func applyAppleLanguages(_ lang: AppLanguage) {
        switch lang {
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .english: UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        case .chinese: UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
        }
    }

    #if DEBUG
    private static let missingLock = NSLock()
    nonisolated(unsafe) private static var missing = Set<String>()
    static func reportMissing(_ key: String) {
        missingLock.lock(); defer { missingLock.unlock() }
        if missing.insert(key).inserted { print("[L10n] missing zh-Hans translation: \(key)") }
    }
    #endif
}

/// Localizes an English UI string. The English text is the key; untranslated keys fall back to English.
public func L(_ key: String) -> String {
    guard Localizer.shared.isChinese else { return key }
    if let v = ZhStrings.table[key] { return v }
    #if DEBUG
    Localizer.reportMissing(key)
    #endif
    return key
}

/// Localizes a template and fills `{0}`, `{1}`, … with `args`, so translations may reorder them.
public func L(_ key: String, _ args: Any...) -> String {
    var s = L(key)
    for (i, a) in args.enumerated() {
        s = s.replacingOccurrences(of: "{\(i)}", with: String(describing: a))
    }
    return s
}

/// Simplified Chinese translations, keyed by the English source string.
/// Each area keeps its pairs in its own `Zh+*.swift` file; pairs (not dictionary literals) avoid traps on duplicate keys.
public enum ZhStrings {
    static let table: [String: String] = {
        var d: [String: String] = [:]
        for part in [common, app, workspace, query, sidebar, editor, core, backup] {
            for (k, v) in part where d[k] == nil { d[k] = v }
        }
        return d
    }()

    /// Exposed for the translation checker.
    public static var allKeys: Set<String> { Set(table.keys) }
}
