import AppKit
import Network
import os

/// The Mac app's connections all refused with "Cannot allocate memory": macOS gives this copy of the app no more
/// (connections it opened and never closed used them up), and nothing but starting the app again frees them. It
/// happened on the Mac Studio (the Govee lights' answers, each kept open on a channel of its own): from 7:26 PM every
/// camera, the alerts' pictures and the iPhones' and Apple TVs' pictures stopped, until an update happened to start the
/// app again at 10:10 PM. Now, once Google has been unreachable that way for two minutes running, with nothing getting
/// through in between, the app starts itself again (at most once an hour), and its log says so.
@MainActor
enum NetworkExhaustion {
    private static let log = Logger(subsystem: "com.woodruff.family", category: "network")
    /// When the refusals in a row began, and how many there have been since.
    private static var since: Date?
    private static var refusals = 0
    /// Refused for this long, at least this many times, with nothing getting through: started again.
    static let restartAfter: TimeInterval = 120
    static let refusalsAtLeast = 4
    private static let restartedKey = "network.exhaustion.restartedAt"
    private static let restartsKey = "network.exhaustion.restarts"

    /// Said in Needs Attention while this copy of the app has no connections left.
    static var problem: String? {
        guard since != nil, refusals >= refusalsAtLeast else { return nil }
        return "This Mac’s Woodruff has run out of network connections: no camera pictures or alerts from it meanwhile. It starts itself again."
    }

    /// Something went through: the network is there.
    static func worked() {
        guard since != nil else { return }
        log.notice("Connections go through again (\(refusals, privacy: .public) were refused)")
        since = nil
        refusals = 0
    }

    /// Something failed: counted only when macOS refused the connection itself.
    static func failed(_ error: Error) {
        guard isExhaustion(error) else { return }
        let now = Date()
        if since == nil {
            since = now
            log.error("A connection was refused: this app has no network connections left (Cannot allocate memory)")
        }
        refusals += 1
        guard let first = since, refusals >= refusalsAtLeast, now.timeIntervalSince(first) >= restartAfter else { return }
        // At most three times in an hour, a quarter of an hour apart. (Once an hour: a Mac that ran out again ten
        // minutes after starting again sent no alert, and had no camera picture, for the fifty minutes after.)
        let t = now.timeIntervalSince1970
        let before = (UserDefaults.standard.array(forKey: restartsKey) as? [Double] ?? [UserDefaults.standard.double(forKey: restartedKey)])
            .filter { $0 > 0 && t - $0 < 3600 }
        guard before.count < 3, before.allSatisfy({ t - $0 >= 900 }) else { return }
        UserDefaults.standard.set(before + [t], forKey: restartsKey)
        UserDefaults.standard.set(t, forKey: restartedKey)
        log.error("No network connections for \(Int(now.timeIntervalSince(first)), privacy: .public) s (\(refusals, privacy: .public) refused): the app starts again")
        restart()
    }

    /// POSIX's "Cannot allocate memory" (ENOMEM), as URLSession and Network report it.
    nonisolated static func isExhaustion(_ error: Error) -> Bool {
        if let nw = error as? NWError, case .posix(let code) = nw, code == .ENOMEM { return true }
        var next: NSError? = error as NSError
        for _ in 0..<4 {
            guard let e = next else { break }
            if e.domain == NSPOSIXErrorDomain && e.code == Int(ENOMEM) { return true }
            if (e.userInfo["_kCFStreamErrorDomainKey"] as? Int) == 1, (e.userInfo["_kCFStreamErrorCodeKey"] as? Int) == Int(ENOMEM) {
                return true
            }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Quits, and a moment after this copy has gone (a minute at most), opens the app again in the background.
    private static func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [
            "-c", "i=0; while kill -0 \"$1\" 2>/dev/null && [ $i -lt 120 ]; do sleep 0.5; i=$((i+1)); done; /usr/bin/open -g \"$0\"",
            Bundle.main.bundleURL.path, String(ProcessInfo.processInfo.processIdentifier),
        ]
        do { try p.run() } catch {
            log.error("Couldn’t start the app again: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Quit as an update quits it; if something holds that up, gone all the same a little later.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { exit(0) }
        NSApp.terminate(nil)
    }
}
