import Foundation

/// The languages of a film's tracks, as the players give them: how a sound or subtitles chosen in one player is found
/// again in the other (`PhonePlayback.sameLanguage`). Pure, so it's tested on every build.
public enum FilmLanguage {
    /// Whether two language codes, as a film's tracks carry them ("eng", "en", "en-US"), are the same language.
    ///
    /// A file can give a language by its other three-letter code ("fre", "ger": the ones Matroska files carry, kept as
    /// they're remuxed), which Locale doesn't know: taken as the usual one, so "fre" is "fr". (Not, French sound and
    /// subtitles chosen in Apple's player went over to the app's own player as the file's first ones.)
    public static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b, !a.isEmpty, !b.isEmpty else { return false }
        return three(a) == three(b)
    }

    /// The ISO 639-2 bibliographic codes that aren't the usual (terminological) ones, and the usual one for each.
    static let bibliographic = ["alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho", "cze": "ces",
                                "dut": "nld", "fre": "fra", "geo": "kat", "ger": "deu", "gre": "ell", "ice": "isl",
                                "mac": "mkd", "mao": "mri", "may": "msa", "per": "fas", "rum": "ron", "slo": "slk",
                                "tib": "bod", "wel": "cym"]

    /// [code]'s language as three letters ("en-US" and "eng" are "eng"; "fre" is "fra").
    static func three(_ code: String) -> String {
        let given = String(code.prefix { $0 != "-" && $0 != "_" }).lowercased()
        let base = bibliographic[given] ?? given
        return Locale.LanguageCode(base).identifier(.alpha3) ?? base
    }
}
