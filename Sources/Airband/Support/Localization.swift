import Foundation

/// Uses native macOS language selection, including the per-app language preference.
enum L10n {
    static let bundle: Bundle = {
        // The distributable .app contains the localizations in Contents/Resources.
        // SwiftPM builds and tests instead use their generated resource bundle.
        if Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en") != nil {
            return Bundle.main
        }
        return Bundle.module
    }()

    static func text(_ key: String, bundle: Bundle = L10n.bundle) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: bundle, value: key, comment: "")
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
}
