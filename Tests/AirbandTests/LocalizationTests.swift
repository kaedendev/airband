import Foundation
import XCTest
@testable import Airband

final class LocalizationTests: XCTestCase {
    private func languageBundle(_ language: String) throws -> Bundle {
        let url = try XCTUnwrap(L10n.bundle.url(forResource: language, withExtension: "lproj"))
        return try XCTUnwrap(Bundle(url: url))
    }

    private func infoPlist() throws -> [String: Any] {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: plistURL)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    /// Every language declared in `CFBundleLocalizations`, minus the English source.
    private func translatedLanguages() throws -> [String] {
        let declared = try XCTUnwrap(infoPlist()["CFBundleLocalizations"] as? [String])
        return declared.filter { $0 != "en" }
    }

    func testDeclaredLocalizationsMatchResources() throws {
        let declared = try XCTUnwrap(infoPlist()["CFBundleLocalizations"] as? [String])
        let shipped = L10n.bundle.localizations.filter { $0 != "Base" }
        XCTAssertEqual(Set(declared), Set(shipped))
    }

    func testNativeTurkishAndEnglishResourcesLoad() throws {
        let turkish = try languageBundle("tr")
        let english = try languageBundle("en")
        XCTAssertEqual(L10n.text("Options", bundle: turkish), "Seçenekler")
        XCTAssertEqual(L10n.text("Options", bundle: english), "Options")
        XCTAssertEqual(L10n.text("Mic Ready", bundle: turkish), "Mikrofon Hazır")
        XCTAssertEqual(L10n.text("untranslated-key", bundle: turkish), "untranslated-key")
    }

    func testGermanResourcesLoad() throws {
        let german = try languageBundle("de")
        XCTAssertEqual(L10n.text("Options", bundle: german), "Optionen")
        XCTAssertEqual(L10n.text("Quit Airband", bundle: german), "Airband beenden")
        XCTAssertEqual(L10n.text("Mic Ready", bundle: german), "Mikrofon bereit")
        XCTAssertEqual(L10n.text("untranslated-key", bundle: german), "untranslated-key")
    }

    func testSimplifiedChineseResourcesLoad() throws {
        let chinese = try languageBundle("zh-Hans")
        XCTAssertEqual(L10n.text("Options", bundle: chinese), "选项")
        XCTAssertEqual(L10n.text("Quit Airband", bundle: chinese), "退出 Airband")
        XCTAssertEqual(L10n.text("Mic Ready", bundle: chinese), "麦克风就绪")
        XCTAssertEqual(L10n.text("untranslated-key", bundle: chinese), "untranslated-key")
    }

    func testMicrophonePermissionDescriptionsLoad() throws {
        let key = "NSMicrophoneUsageDescription"
        let english = try languageBundle("en")
        let englishText = english.localizedString(forKey: key, value: nil, table: "InfoPlist")
        XCTAssertEqual(englishText, try infoPlist()[key] as? String)
        for language in try translatedLanguages() {
            let text = try languageBundle(language).localizedString(forKey: key, value: nil, table: "InfoPlist")
            XCTAssertNotEqual(text, key, language)
            XCTAssertNotEqual(text, englishText, language)
        }
        let turkishText = try languageBundle("tr").localizedString(forKey: key, value: nil, table: "InfoPlist")
        XCTAssertTrue(turkishText.contains("Hiçbir ses kaydedilmez veya saklanmaz."))
        let germanText = try languageBundle("de").localizedString(forKey: key, value: nil, table: "InfoPlist")
        XCTAssertTrue(germanText.contains("Es wird niemals Audio aufgenommen oder gespeichert."))
        let chineseText = try languageBundle("zh-Hans").localizedString(forKey: key, value: nil, table: "InfoPlist")
        XCTAssertTrue(chineseText.contains("Airband 绝不会录制或存储任何音频。"))
    }

    func testTranslationsPreserveKeysAndFormatArguments() throws {
        func table(_ language: String) throws -> [String: String] {
            let bundle = try languageBundle(language)
            let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let data = try Data(contentsOf: url)
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        }
        let pattern = try NSRegularExpression(pattern: "%[0-9$.*-]*[@diufsg]")
        func arguments(_ value: String) -> [String] {
            pattern.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
                (value as NSString).substring(with: $0.range)
            }
        }
        let english = try table("en")
        for language in try translatedLanguages() {
            let translations = try table(language)
            XCTAssertEqual(Set(english.keys), Set(translations.keys), language)
            for (key, value) in english {
                let translated = try XCTUnwrap(translations[key], "\(language): \(key)")
                XCTAssertFalse(translated.isEmpty, "\(language): \(key)")
                XCTAssertEqual(arguments(value), arguments(translated), "\(language): \(key)")
            }
        }
        let paused = try XCTUnwrap(try table("tr")["Paused (%@)"])
        XCTAssertEqual(String(format: paused, "Uyku"), "Duraklatıldı (Uyku)")
        let pausedChinese = try XCTUnwrap(try table("zh-Hans")["Paused (%@)"])
        XCTAssertEqual(String(format: pausedChinese, "睡眠"), "已暂停（睡眠）")
    }
}
