import Foundation

/// What each of the house's devices is, in the words of the service it comes from: the capabilities SmartThings
/// lists for it, the services and characteristics Apple Home has for it, whether its service can reach it and since
/// when. Kept a line each on a Mac in ~/Library/Logs/Woodruff Family/devices.log (the Mac's Apple Home helper keeps
/// its own, in its container; elsewhere it's in the app's caches), so "its page doesn't offer what it can do" or
/// "it says Offline" can be settled from the device's own description rather than guessed at.
/// No sign-in, key, serial number or address is written.
public enum DeviceLog {
    /// Set by the iPhone app: what only an iPhone sees (its Apple Home) is handed on to the family's diagnostics log,
    /// which every Mac keeps.
    @MainActor public static var relay: ((_ source: String, _ lines: [String]) -> Void)?

    @MainActor private static var steady: [String: String] = [:]
    @MainActor private static var listed: [String: [String]] = [:]

    /// One device's line: written the first time each launch, and again when its [steady] part changes ([now] is
    /// what changes all the time, such as when it last reported; it's written with it but doesn't count as a change).
    @MainActor public static func note(_ source: String, _ id: String, steady line: String, now: String = "") {
        let key = source + "|" + id
        guard steady[key] != line else { return }
        steady[key] = line
        write("\(source): \(line)\(now.isEmpty ? "" : " | \(now)")")
    }

    /// Everything a source lists, at once. [shapes]: the same lines without the values that change all the time;
    /// it's written when those change, and handed on (`relay`) once for each change, not at every launch.
    @MainActor public static func inventory(_ source: String, _ lines: [String], shapes: [String]) {
        guard listed[source] != shapes else { return }
        listed[source] = shapes
        write("\(source): \(lines.count) listed")
        for line in lines { write("\(source): \(line)") }
        guard let relay else { return }
        let mark = "deviceLog.sent." + source
        let digest = String(fnv(shapes.joined(separator: "\n")), radix: 16)
        guard UserDefaults.standard.string(forKey: mark) != digest else { return }
        UserDefaults.standard.set(digest, forKey: mark)
        relay(source, lines)
    }

    /// The same for every launch (unlike `hashValue`).
    private static func fnv(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    private static let queue = DispatchQueue(label: "com.woodruff.family.device-log", qos: .utility)

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static let file: URL? = {
        #if os(macOS) || targetEnvironment(macCatalyst)
        guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let dir = lib.appendingPathComponent("Logs/Woodruff Family", isDirectory: true)
        #else
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("devices.log")
    }()

    private static func write(_ line: String) {
        let text = "\(stamp.string(from: Date())) \(line.replacingOccurrences(of: "\n", with: " "))\n"
        queue.async {
            guard let file else { return }
            let data = Data(text.utf8)
            if let h = try? FileHandle(forWritingTo: file) {
                defer { try? h.close() }
                // Started again once it's past a megabyte.
                if let size = try? h.seekToEnd(), size > 1 << 20 { try? h.truncate(atOffset: 0) }
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: file)
            }
        }
    }
}
