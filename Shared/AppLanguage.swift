import Foundation
import SwiftUI
#if canImport(WidgetKit)
import WidgetKit
#endif

extension Notification.Name {
    static let markableLanguageDidChange = Notification.Name("markable.languageDidChange")
}

/// Supported in-app languages for Markable (Simplified Chinese base + Traditional Chinese + English).
enum AppLanguage: String, CaseIterable, Identifiable, Codable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"

    var id: String { rawValue }

    /// Display label in the Appearance -> Language picker.
    /// Fixed native names for explicit languages so users can always recognize their own language.
    var nativeDisplayName: String {
        switch self {
        case .system:
            return AppLanguageManager.shared.localized("跟随系统")
        case .zhHans:
            return "简体中文"
        case .zhHant:
            return "繁體中文"
        case .en:
            return "English"
        }
    }
}

/// Thread-safe live language manager shared across SwiftUI, UIKit, and WidgetKit.
final class AppLanguageManager: ObservableObject {
    static let shared = AppLanguageManager()

    private static let userDefaultsKey = "appLanguageOverride"
    private static let appGroupKey = "markable.widget.appLanguageOverride"
    private static let appGroupFileName = "widget_language.txt"

    private let lock = NSLock()
    private var cachedLanguageCode: String = "zh-Hans"
    private var bundles: [String: Bundle] = [:]

    @Published var selectedLanguage: AppLanguage {
        didSet {
            guard oldValue != selectedLanguage else { return }
            applyLanguageSelection(selectedLanguage, notifyWidget: true)
        }
    }

    private static var isAppExtension: Bool {
        Bundle.main.bundleURL.pathExtension == "appex"
    }

    private static var appGroupFileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: WidgetSharedStore.appGroupID)?
            .appendingPathComponent(appGroupFileName)
    }

    private init() {
        var loadedBundles: [String: Bundle] = [:]
        for code in ["zh-Hans", "zh-Hant", "en"] {
            if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
               let bundle = Bundle(path: path) {
                loadedBundles[code] = bundle
            }
        }
        self.bundles = loadedBundles

        let initial = Self.readStoredSelection()
        self.selectedLanguage = initial
        self.cachedLanguageCode = Self.resolveLanguageCode(for: initial)
        if !Self.isAppExtension {
            Self.syncSystemAppleLanguages(for: initial)
            Self.persistToAppGroup(initial)
        }
    }

    private static func readStoredSelection() -> AppLanguage {
        if !isAppExtension,
           let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
           let lang = AppLanguage(rawValue: raw) {
            return lang
        }
        if let url = appGroupFileURL,
           let raw = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let lang = AppLanguage(rawValue: raw) {
            return lang
        }
        if let raw = UserDefaults(suiteName: WidgetSharedStore.appGroupID)?.string(forKey: appGroupKey),
           let lang = AppLanguage(rawValue: raw) {
            return lang
        }
        if let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
           let lang = AppLanguage(rawValue: raw) {
            return lang
        }
        return .system
    }

    private static func persistToAppGroup(_ language: AppLanguage) {
        UserDefaults(suiteName: WidgetSharedStore.appGroupID)?.set(language.rawValue, forKey: appGroupKey)
        if let url = appGroupFileURL {
            try? language.rawValue.data(using: .utf8)?.write(to: url, options: .atomic)
        }
    }

    private static func syncSystemAppleLanguages(for language: AppLanguage) {
        let defaults = UserDefaults.standard
        switch language {
        case .system:
            defaults.removeObject(forKey: "AppleLanguages")
        case .zhHans, .zhHant, .en:
            defaults.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    private func applyLanguageSelection(_ language: AppLanguage, notifyWidget: Bool) {
        let code = Self.resolveLanguageCode(for: language)
        lock.lock()
        cachedLanguageCode = code
        lock.unlock()

        if !Self.isAppExtension {
            UserDefaults.standard.set(language.rawValue, forKey: Self.userDefaultsKey)
            Self.persistToAppGroup(language)
            Self.syncSystemAppleLanguages(for: language)
            NotificationCenter.default.post(name: .markableLanguageDidChange, object: nil)
            #if canImport(WidgetKit)
            if notifyWidget {
                WidgetCenter.shared.reloadAllTimelines()
            }
            #endif
        }
    }

    /// Refreshes the cached language selection from the shared App Group container (used by WidgetKit).
    func refreshFromSharedStore() {
        let latest = Self.readStoredSelection()
        let code = Self.resolveLanguageCode(for: latest)
        lock.lock()
        cachedLanguageCode = code
        lock.unlock()
        if Thread.isMainThread, selectedLanguage != latest {
            selectedLanguage = latest
        }
    }

    /// Currently active bundle language code: `"zh-Hans"`, `"zh-Hant"`, or `"en"`.
    var resolvedLanguageCode: String {
        lock.lock()
        defer { lock.unlock() }
        return cachedLanguageCode
    }

    /// Currently active `Locale` for SwiftUI `.environment(\.locale, ...)` and formatters.
    var resolvedLocale: Locale {
        Locale(identifier: resolvedLanguageCode)
    }

    var isEnglish: Bool {
        resolvedLanguageCode == "en"
    }

    var isTraditionalChinese: Bool {
        resolvedLanguageCode == "zh-Hant"
    }

    /// Looks up `key` in the active `.lproj` bundle immediately (no restart required).
    func localized(_ key: String) -> String {
        guard !key.isEmpty else { return key }
        let code = resolvedLanguageCode
        if let bundle = bundles[code] {
            let result = bundle.localizedString(forKey: key, value: nil, table: nil)
            if !result.isEmpty {
                return result
            }
        }
        return key
    }

    /// Resolves `.system` against the real iPadOS global preferred languages (unaffected by app-level `AppleLanguages`).
    static func resolveLanguageCode(for selection: AppLanguage) -> String {
        switch selection {
        case .zhHans:
            return "zh-Hans"
        case .zhHant:
            return "zh-Hant"
        case .en:
            return "en"
        case .system:
            return systemPreferredLanguageCode()
        }
    }

    static func systemPreferredLanguageCode() -> String {
        let globalLangs = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
        let candidates = (globalLangs?.isEmpty == false ? globalLangs! : Locale.preferredLanguages)
        for raw in candidates {
            let lower = raw.lowercased().replacingOccurrences(of: "_", with: "-")
            if lower.hasPrefix("zh") {
                if lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk") || lower.contains("-mo") {
                    return "zh-Hant"
                }
                return "zh-Hans"
            }
            if lower.hasPrefix("en") {
                return "en"
            }
        }
        return "zh-Hans"
    }
}

/// Global thread-safe localization helper for UIKit views, menus, view models, and services.
@inline(__always)
func L10n(_ key: String) -> String {
    AppLanguageManager.shared.localized(key)
}

/// Formatted localization helper using the active in-app locale.
func L10nFormat(_ key: String, _ args: CVarArg...) -> String {
    let format = AppLanguageManager.shared.localized(key)
    return String(format: format, locale: AppLanguageManager.shared.resolvedLocale, arguments: args)
}

/// Propagates the active `AppLanguageManager` locale to a SwiftUI view tree (including modal sheets & popovers)
/// so language switches in Settings -> Appearance update every visible SwiftUI label immediately in place.
private struct AppLocaleScopeModifier: ViewModifier {
    @ObservedObject private var languageManager = AppLanguageManager.shared

    func body(content: Content) -> some View {
        content
            .environment(\.locale, languageManager.resolvedLocale)
    }
}

extension View {
    func appLocaleScope() -> some View {
        modifier(AppLocaleScopeModifier())
    }
}
