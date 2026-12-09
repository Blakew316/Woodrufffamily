import Foundation
import WoodruffKit

/// The Mac app's word to this Mac's updater that it's alive: the time, written every 20 seconds from the main actor
/// to `app-alive` in the updater's folder. An app that's open but frozen sends no alert and nothing else notices; the
/// Mac Studio's updater (`scripts/updater.py`, `restart_if_stuck`) quits and opens again one that has stopped
/// writing. Nothing is written on a Mac whose updater isn't set up (no folder), or in the demo, where the app keeps
/// nothing awake and macOS may hold its timers back: the note is removed there, so the updater has nothing to go by.
@MainActor
enum AliveNote {
    static let every: UInt64 = 20_000_000_000

    private static var writing: Task<Void, Never>?

    private static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Woodruff Family/Updater/app-alive")
    }

    /// What the file holds: seconds since 1970, then this app's process id. The updater goes by a note only when the
    /// process now running wrote it (`restart_if_stuck` in `scripts/updater.py`), so both stay, in this order.
    nonisolated static func line(at time: Date, pid: Int32) -> String {
        "\(Int(time.timeIntervalSince1970)) \(pid)\n"
    }

    static func start() {
        let file = file
        guard !Demo.isOn else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard writing == nil else { return }
        let pid = ProcessInfo.processInfo.processIdentifier
        writing = Task { @MainActor in
            while !Task.isCancelled {
                // The time is taken here, on the main actor: that's what the note vouches for. The disk is written
                // off it, so a slow disk never holds the window up.
                let text = line(at: Date(), pid: pid)
                Task.detached(priority: .utility) {
                    guard FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) else { return }
                    try? Data(text.utf8).write(to: file, options: .atomic)
                }
                try? await Task.sleep(nanoseconds: every)
            }
        }
    }
}
