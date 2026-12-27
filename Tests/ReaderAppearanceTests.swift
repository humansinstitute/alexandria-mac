import XCTest
@testable import Alexandria

final class ReaderAppearanceTests: XCTestCase {
    func testPercentagesConvertToReadiumMultiplierAndClampCorruptSettings() throws {
        let suite = "ReaderAppearanceTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        XCTAssertEqual(ReaderAppearance.preferences(defaults).fontSize,1)
        defaults.set(150,forKey:"fontSize")
        defaults.set(2.1,forKey:"readerLineHeight")
        defaults.set(true,forKey:"readerJustified")
        let preferences = ReaderAppearance.preferences(defaults)
        XCTAssertEqual(preferences.fontSize,1.5)
        XCTAssertEqual(preferences.lineHeight,2.1)
        XCTAssertEqual(preferences.textAlign?.rawValue,"justify")
        defaults.set(10000,forKey:"fontSize")
        XCTAssertEqual(ReaderAppearance.preferences(defaults).fontSize,2)
    }
    func testISBNMatchesAndroidNormalizationAndRejectsInvalidChecksums() {
        XCTAssertEqual(BookMetadata.normalizeISBN("urn:isbn:0-306-40615-2"),"9780306406157")
        XCTAssertEqual(BookMetadata.normalizeISBN("ISBN 0-8044-2957-X"),"9780804429573")
        XCTAssertEqual(BookMetadata.normalizeISBN("9780306406157"),"9780306406157")
        XCTAssertNil(BookMetadata.normalizeISBN("9780306406158"))
        XCTAssertNil(BookMetadata.normalizeISBN("1234567890"))
        XCTAssertNil(BookMetadata.normalizeISBN("https://example.org/9780306406157"))
    }
}
