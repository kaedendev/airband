import Foundation
import XCTest
@testable import Airband

final class LocalizationTests: XCTestCase {
    private func languageBundle(_ language: String) throws -> Bundle {
        let url = try XCTUnwrap(L10n.bundle.url(forResource: language, withExtension: "lproj"))
        return try XCTUnwrap(Bundle(url: url))
    }

    func testNativeTurkishAndEnglishResourcesLoad() throws {
        let turkish = try languageBundle("tr")
        let english = try languageBundle("en")
        XCTAssertEqual(L10n.text("Options", bundle: turkish), "Seçenekler")
        XCTAssertEqual(L10n.text("Options", bundle: english), "Options")
        XCTAssertEqual(L10n.text("Mic Ready", bundle: turkish), "Mikrofon Hazır")
        XCTAssertEqual(L10n.text("untranslated-key", bundle: turkish), "untranslated-key")
    }

    func testMicrophonePermissionDescriptionsLoad() throws {
        let key = "NSMicrophoneUsageDescription"
        let english = try languageBundle("en")
        let turkish = try languageBundle("tr")
        let englishText = english.localizedString(forKey: key, value: nil, table: "InfoPlist")
        let turkishText = turkish.localizedString(forKey: key, value: nil, table: "InfoPlist")
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(englishText, info[key] as? String)
        XCTAssertNotEqual(turkishText, key)
        XCTAssertNotEqual(turkishText, englishText)
        XCTAssertTrue(turkishText.contains("Hiçbir ses kaydedilmez veya saklanmaz."))
    }

    func testTranslationsPreserveKeysAndFormatArguments() throws {
        func table(_ language: String) throws -> [String: String] {
            let bundle = try languageBundle(language)
            let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let data = try Data(contentsOf: url)
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        }
        let english = try table("en")
        let turkish = try table("tr")
        XCTAssertEqual(Set(english.keys), Set(turkish.keys))
        let pattern = try NSRegularExpression(pattern: "%[0-9$.*-]*[@diufsg]")
        func arguments(_ value: String) -> [String] {
            pattern.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
                (value as NSString).substring(with: $0.range)
            }
        }
        for (key, value) in english {
            let translated = try XCTUnwrap(turkish[key])
            XCTAssertFalse(translated.isEmpty, key)
            XCTAssertEqual(arguments(value), arguments(translated), key)
        }
        let paused = try XCTUnwrap(turkish["Paused (%@)"])
        XCTAssertEqual(String(format: paused, "Uyku"), "Duraklatıldı (Uyku)")
    }
}
