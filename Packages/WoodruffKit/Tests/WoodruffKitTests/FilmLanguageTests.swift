import XCTest
@testable import WoodruffKit

final class FilmLanguageTests: XCTestCase {
    /// Each language's codes as the players give them: two letters with or without a region (Apple's player), three
    /// letters, and the bibliographic three letters a file remuxed from Matroska carries ("fre", "ger").
    func testEveryWayOfWritingALanguageIsThatLanguage() {
        let ways: [[String]] = [
            ["en", "eng", "en-US", "EN", "en_GB"],
            ["fr", "fra", "fre", "fr-CA"],
            ["de", "deu", "ger", "de-AT"],
            ["zh", "zho", "chi", "zh-Hans", "zh-TW"],
            ["nl", "nld", "dut"],
            ["cs", "ces", "cze"],
            ["el", "ell", "gre"],
            ["fa", "fas", "per"],
            ["ro", "ron", "rum"],
            ["is", "isl", "ice"],
            ["sq", "sqi", "alb"],
            ["hy", "hye", "arm"],
            ["eu", "eus", "baq"],
            ["my", "mya", "bur"],
            ["ka", "kat", "geo"],
            ["mk", "mkd", "mac"],
            ["mi", "mri", "mao"],
            ["ms", "msa", "may"],
            ["sk", "slk", "slo"],
            ["bo", "bod", "tib"],
            ["cy", "cym", "wel"],
            ["es", "spa", "es-419"],
            ["ja", "jpn"],
            ["pt", "por", "pt-BR"],
        ]
        for codes in ways {
            for a in codes {
                for b in codes { XCTAssertTrue(FilmLanguage.same(a, b), "\(a) and \(b)") }
            }
        }
        // And no two of them are each other.
        for (i, one) in ways.enumerated() {
            for other in ways[(i + 1)...] {
                for a in one {
                    for b in other { XCTAssertFalse(FilmLanguage.same(a, b), "\(a) and \(b)") }
                }
            }
        }
    }

    func testNoLanguageIsNoMatch() {
        XCTAssertFalse(FilmLanguage.same(nil, "en"))
        XCTAssertFalse(FilmLanguage.same("en", nil))
        XCTAssertFalse(FilmLanguage.same("", ""))
        XCTAssertFalse(FilmLanguage.same(nil, nil))
        XCTAssertTrue(FilmLanguage.same("und", "und"))
    }

    /// The usual code each bibliographic one stands for is one Locale knows.
    func testTheUsualCodesAreLocales() {
        for (other, usual) in FilmLanguage.bibliographic {
            XCTAssertEqual(Locale.LanguageCode(usual).identifier(.alpha3), usual, other)
        }
    }
}
