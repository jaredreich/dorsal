import Foundation
import Testing
@testable import MusicClient

struct LocalizationTests {
    private static let languages = [
        "cs", "da", "de", "el", "en", "es", "fi", "fr", "hi", "hu", "id", "it", "ja", "ko",
        "nb", "nl", "pl", "pt-BR", "pt-PT", "ro", "ru", "sv", "th", "tr", "uk", "vi",
        "zh-Hans", "zh-Hant-HK", "zh-Hant-TW",
    ]

    private static func table(_ language: String) -> [String: String]? {
        guard let url = Bundle(for: AppEnvironment.self).url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: language)
        else { return nil }
        return NSDictionary(contentsOf: url) as? [String: String]
    }

    @Test func everyLanguageHasEveryKey() throws {
        let english = try #require(Self.table("en"))
        #expect(english.count > 100)
        for language in Self.languages {
            let table = try #require(Self.table(language), "missing \(language).lproj")
            let missing = Set(english.keys).subtracting(table.keys)
            #expect(missing.isEmpty, "\(language) is missing \(missing.sorted())")
            let empty = table.filter { $0.value.isEmpty }.map(\.key)
            #expect(empty.isEmpty, "\(language) has empty values for \(empty.sorted())")
        }
    }

    @Test func everyLanguageHasEveryPluralPhrase() throws {
        let bundle = Bundle(for: AppEnvironment.self)
        func plurals(_ language: String) -> [String: Any]? {
            bundle.url(forResource: "Localizable", withExtension: "stringsdict", subdirectory: nil, localization: language)
                .flatMap { NSDictionary(contentsOf: $0) as? [String: Any] }
        }
        let english = try #require(plurals("en"))
        #expect(english.keys.contains("format.track_count %lld"))
        #expect(english.keys.contains("format.minute_count %lld"))
        for language in Self.languages where language != "en" {
            let keys = Set(plurals(language)?.keys.map { $0 } ?? []).union(Self.table(language)?.keys.map { $0 } ?? [])
            let missing = Set(english.keys).subtracting(keys)
            #expect(missing.isEmpty, "\(language) is missing \(missing.sorted())")
        }
    }

    @Test func positionFormatKeepsBothArguments() throws {
        for language in Self.languages {
            let value = try #require(Self.table(language)?["accessibility.position_value %@ %@"], "\(language)")
            #expect(value.contains("%1$@") && value.contains("%2$@"), "\(language): \(value)")
        }
    }
}
