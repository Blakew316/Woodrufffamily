import Foundation

/// How a film's samples (its picture frames, its sound packets) are gathered into runs of bytes to fetch.
///
/// The app's own player reads a film one track at a time: the picture's samples from where they are, the sound's
/// from where they are, each in the order they're decoded. That is what lets it play a film whose sound and picture
/// are stored far apart: Apple's player reads such a film by hopping between the two some hundreds of times a
/// second, and stops every twenty seconds or so.
///
/// Each sample says where its bytes are. Samples that follow one another in the file are fetched together as one
/// run. A small gap between two of them (another track's samples, in a film stored the usual way) is read through
/// rather than asked for separately.
public enum FilmRuns {
    /// Whether the sample at [offset], [size] bytes long, belongs to the run that so far covers [start] up to (not
    /// including) [end]: it must come after the run, no further than [gap] bytes on, and the run with it must stay
    /// within [most] bytes.
    /// (Worked out so that no place or size a damaged index gives can overflow: one that would is no part of the run.)
    public static func joins(start: Int64, end: Int64, offset: Int64, size: Int, gap: Int64, most: Int) -> Bool {
        guard offset >= end else { return false }
        let apart = offset.subtractingReportingOverflow(end)
        guard !apart.overflow, apart.partialValue <= gap else { return false }
        let last = offset.addingReportingOverflow(Int64(size))
        let span = last.partialValue.subtractingReportingOverflow(start)
        return !last.overflow && !span.overflow && span.partialValue <= Int64(most)
    }

    /// How many of the samples at [offsets] with [sizes], from the first on, make one run.
    public static func count(offsets: [Int64], sizes: [Int], gap: Int64, most: Int) -> Int {
        guard let first = offsets.first, let firstSize = sizes.first else { return 0 }
        // A first sample that ends past where any file can is a run of its own.
        let firstEnd = first.addingReportingOverflow(Int64(firstSize))
        guard !firstEnd.overflow else { return 1 }
        var end = firstEnd.partialValue
        var n = 1
        while n < offsets.count, n < sizes.count,
              joins(start: first, end: end, offset: offsets[n], size: sizes[n], gap: gap, most: most) {
            end = offsets[n] + Int64(sizes[n])
            n += 1
        }
        return n
    }
}

/// When the app's own player starts and stops a film for want of data.
///
/// It holds a few seconds of the film ready to show. A film starts (or starts again after waiting) once enough is
/// ready, and waits when what's ready has run out: not at the first late sample, which would stop a film that is
/// only a moment behind.
public enum FilmBuffering {
    /// What the player should do now.
    public enum Move: Equatable, Sendable {
        /// Carry on as it is.
        case stay
        /// Stop the clock and show that it's loading.
        case wait
        /// Start the clock (again).
        case go
    }

    /// [waiting]: the clock is stopped for want of data. [picture] and [sound]: how many seconds of each are ready
    /// past where the film is (nil for a film without one), and [pictureDone], [soundDone]: whether everything to
    /// the end of each has been read. [enough]: the seconds of each a film starts with. [low]: with this little
    /// left of either, it waits (a moment before the last of it has gone to the decoder).
    /// [pictureLow]: the picture's own [low], when it needs more in hand than the sound (a frame that reaches the
    /// decoder only as it's due shows late, or not at all).
    public static func move(waiting: Bool, picture: Double?, sound: Double?, pictureDone: Bool, soundDone: Bool,
                            enough: Double, low: Double = 0, pictureLow: Double? = nil) -> Move {
        func ready(_ ahead: Double?, _ done: Bool) -> Bool { ahead.map { $0 >= enough || done } ?? true }
        func out(_ ahead: Double?, _ done: Bool, _ low: Double) -> Bool { ahead.map { $0 <= low && !done } ?? false }
        if waiting {
            return ready(picture, pictureDone) && ready(sound, soundDone) ? .go : .stay
        }
        return out(picture, pictureDone, pictureLow ?? low) || out(sound, soundDone, low) ? .wait : .stay
    }
}

/// How often the app's own player has had to start a decoder afresh (`FilmPlayer`'s mend): a decoder that keeps
/// giving up stops the film, but one that let go of what it held each time the app was put away and brought back
/// (minutes apart) never adds up to that. Counted over the whole film, the sixth return from the Home screen in one
/// viewing stopped it.
public struct FilmMends: Equatable, Sendable {
    /// Mends this close together (seconds) are one run of them.
    public static let within: TimeInterval = 60

    /// Mends in the current run, and when the last one was.
    public private(set) var inARow = 0
    public private(set) var last: Date?

    public init() {}

    /// One more mend at [now]: how many there have been in a row, each within a minute of the one before.
    public mutating func note(at now: Date) -> Int {
        if let last, now.timeIntervalSince(last) <= Self.within { inARow += 1 } else { inARow = 1 }
        last = now
        return inARow
    }
}

/// Which of a film's sound tracks takes over when the one playing can't be played after all (the app's own decoder
/// made nothing of it).
public enum FilmSounds {
    /// The tracks to try, by their place in [languages] (each one's language, in the film's own order): those in
    /// [language], the given-up one's, first, then the others. Without it, the film's first track that played took
    /// over, whatever its language: another language, or a commentary.
    public static func order(_ languages: [String?], like language: String?) -> [Int] {
        let wanted = language?.lowercased()
        let same = languages.indices.filter { languages[$0]?.lowercased() == wanted }
        return same + languages.indices.filter { languages[$0]?.lowercased() != wanted }
    }
}

/// The words of a film's own subtitles.
public enum FilmText {
    /// What one sample of a film's subtitle track says: its length in two bytes, then the words (whatever follows
    /// them, about how they're styled, is left). Nil for a sample that says nothing (the gap between two lines).
    public static func subtitle(_ sample: Data) -> String? {
        guard sample.count >= 2 else { return nil }
        let bytes = [UInt8](sample)
        let length = Int(bytes[0]) << 8 | Int(bytes[1])
        guard length > 0, 2 + length <= bytes.count else { return nil }
        let words = Array(bytes[2..<(2 + length)])
        var text: String?
        if words.count >= 2, (words[0] == 0xFE && words[1] == 0xFF) || (words[0] == 0xFF && words[1] == 0xFE) {
            text = String(bytes: words, encoding: .utf16)
        } else {
            text = String(bytes: words, encoding: .utf8) ?? String(bytes: words, encoding: .isoLatin1)
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A film's time as its player shows it: "1:02:03", "2:03", "0:07". Hours only when [hours] (the film is an hour
    /// or longer), so the time doesn't change width as it passes an hour.
    public static func clock(_ seconds: Double, hours: Bool) -> String {
        // (Held within what a whole number can count first: a damaged index can give a film a length of billions of
        // years, and the conversion stopped the app.)
        let whole = seconds.isFinite ? Int(min(max(0, seconds.rounded(.down)), 1e15)) : 0
        let h = whole / 3600, m = whole % 3600 / 60, s = whole % 60
        if hours || h > 0 {
            return "\(h):" + (m < 10 ? "0\(m)" : "\(m)") + ":" + (s < 10 ? "0\(s)" : "\(s)")
        }
        return "\(m):" + (s < 10 ? "0\(s)" : "\(s)")
    }
}
