import Foundation
import Network
import CryptoKit
import WoodruffKit

/// The helper's private connection (127.0.0.1 only, with a secret): Woodruff on this Mac asks it what's in Apple
/// Home and sends it changes. A plain, tiny HTTP server: GET /state, POST /device, POST /light, POST /refresh.
@Observable @MainActor
final class HelperServer {
    static let shared = HelperServer()

    /// The port it listens on (nil while starting).
    private(set) var port: UInt16?
    /// When Woodruff first asked (the helper's window says it's connected). Set once, not at every ask, so the
    /// window isn't redrawn every second.
    private(set) var lastAsked: Date?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let token = UUID().uuidString + "-" + UUID().uuidString
    /// When the helper started.
    private let began = Date()

    /// Apple Home has been read once (or said why it can't be), or the helper has waited long enough for it. Until
    /// then Woodruff is told to wait (503): the empty list it was handed took the Mac's Apple Home devices away for a
    /// few seconds every time the helper started, after each update too.
    private var ready: Bool {
        HomeKitLights.shared.published || AccessoryStore.shared.homeProblem != nil || Date().timeIntervalSince(began) > 30
    }

    /// The secret compared in constant time (how long a wrong guess takes says nothing about how close it was).
    nonisolated private static func same(_ given: String?, _ token: String) -> Bool {
        guard let given else { return false }
        let a = Array(given.utf8), b = Array(token.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback   // only this Mac can connect
        guard let l = try? NWListener(using: params) else { retrySoon(); return }
        l.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    if let p = l.port?.rawValue {
                        self.port = p
                        self.writeInfo(p)
                    }
                case .failed, .cancelled:
                    if self.listener === l {
                        self.listener = nil
                        self.port = nil
                        // Let go of the one that failed (left as it was, it kept itself for good). Its own "cancelled"
                        // that follows finds it no longer the listener.
                        l.cancel()
                        self.retrySoon()
                    }
                default:
                    break
                }
            }
        }
        l.newConnectionHandler = { [weak self] c in
            MainActor.assumeIsolated {
                guard let self else { c.cancel(); return }
                c.start(queue: .main)
                self.read(c, Data())
            }
        }
        listener = l
        l.start(queue: .main)
    }

    private func retrySoon() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.start()
        }
    }

    /// Where Woodruff finds this helper: the port and the secret, readable only by this Mac user.
    private func writeInfo(_ port: UInt16) {
        let info = HomeBridge.Info(port: port, token: token, pid: ProcessInfo.processInfo.processIdentifier)
        let url = HomeBridge.infoURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(info) else { return }
        try? data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Requests

    private func read(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { c.cancel(); return }
                var buf = buffer
                if let data { buf.append(data) }
                if let request = Request(buf) {
                    self.respond(c, request)
                } else if done || error != nil || buf.count > 1 << 20 {
                    c.cancel()
                } else {
                    self.read(c, buf)
                }
            }
        }
    }

    private func respond(_ c: NWConnection, _ r: Request) {
        guard Self.same(r.headers[HomeBridge.tokenHeader.lowercased()], token) else {
            return reply(c, 403, message: "Not allowed.")
        }
        if lastAsked == nil { lastAsked = Date() }
        switch (r.method, r.path) {
        case ("GET", "/state"):
            guard ready else { return reply(c, 503, message: "Still reading Apple Home.") }
            let (hash, body) = currentState()
            if r.query["have"] == hash { reply(c, 204, body: nil) } else { reply(c, 200, body: body) }
        case ("POST", "/device"):
            guard let q = try? JSONDecoder().decode(HomeBridge.DeviceRequest.self, from: r.body) else {
                return reply(c, 400, message: "That request couldn't be read.")
            }
            guard let d = AccessoryStore.shared.fromHome.first(where: { $0.id == q.id }),
                  let control = AccessoryStore.shared.homeControl else {
                return reply(c, 404, message: "That isn't in Apple Home any more.")
            }
            control(d, q.command)
            reply(c, 200, message: "OK")
        case ("POST", "/light"):
            guard let q = try? JSONDecoder().decode(HomeBridge.LightRequest.self, from: r.body) else {
                return reply(c, 400, message: "That request couldn't be read.")
            }
            guard let l = SmartHome.shared.lights.first(where: { $0.id == q.id }),
                  let control = SmartHome.shared.homeControl else {
                return reply(c, 404, message: "That light isn't in Apple Home any more.")
            }
            control(l, q.command.command)
            reply(c, 200, message: "OK")
        case ("POST", "/refresh"):
            // As Woodruff asks (`HomeBridge.RefreshRequest`); a request without a body (from an older Woodruff): every value.
            let q = try? JSONDecoder().decode(HomeBridge.RefreshRequest.self, from: r.body)
            if q?.reload == true {
                HomeKitLights.shared.reload()
            } else if let id = q?.id {
                HomeKitLights.shared.refresh(device: id)
            } else {
                HomeKitLights.shared.refresh()
            }
            reply(c, 200, message: "OK")
        default:
            reply(c, 404, message: "Unknown request.")
        }
    }

    /// What was last handed out: what it was made from, its hash and its JSON.
    private struct Answer {
        var devices: [HomeDevice]
        var lights: [GoveeLight]
        var problem: String?
        var hash: String
        var body: Data?
    }
    @ObservationIgnored private var answer: Answer?

    /// Everything in Apple Home now as JSON, and its hash (which tells Woodruff whether anything changed). Made
    /// again only when something in it changed: Woodruff asks every couple of seconds.
    private func currentState() -> (String, Data?) {
        let devices = AccessoryStore.shared.fromHome
        let lights = SmartHome.shared.lights.filter { $0.isHome }
        let problem = AccessoryStore.shared.homeProblem
        if let a = answer, a.devices == devices, a.lights == lights, a.problem == problem { return (a.hash, a.body) }
        var s = HomeBridge.State(hash: "", devices: devices, lights: lights, problem: problem)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let content = try? encoder.encode(s) {
            s.hash = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        }
        let a = Answer(devices: devices, lights: lights, problem: problem, hash: s.hash, body: try? encoder.encode(s))
        answer = a
        return (a.hash, a.body)
    }

    private func reply(_ c: NWConnection, _ code: Int, message: String) {
        let body = try? JSONSerialization.data(withJSONObject: ["message": message])
        reply(c, code, body: body)
    }

    private func reply(_ c: NWConnection, _ code: Int, body: Data?) {
        let reasons = [200: "OK", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 503: "Service Unavailable"]
        var head = "HTTP/1.1 \(code) \(reasons[code] ?? "Error")\r\nConnection: close\r\n"
        if let body {
            head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        } else {
            head += "Content-Length: 0\r\n\r\n"
        }
        var out = Data(head.utf8)
        if let body { out.append(body) }
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// One HTTP request, once all of it has arrived (nil until then).
private struct Request {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data

    private static let separator = Data([13, 10, 13, 10])

    init?(_ data: Data) {
        // Found in place (it was copied into an array, and every 4 bytes into another, at each piece that arrived).
        guard let split = data.range(of: Request.separator),
              let head = String(data: data[data.startIndex..<split.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        method = String(first[0]).uppercased()
        let target = String(first[1])
        let comps = URLComponents(string: "http://localhost" + target)
        path = comps?.path ?? target
        var q: [String: String] = [:]
        for item in comps?.queryItems ?? [] { q[item.name] = item.value ?? "" }
        query = q
        var h: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            h[name] = value
        }
        headers = h
        let length = Int(h["content-length"] ?? "0") ?? 0
        let bodyStart = split.upperBound
        guard length >= 0, data.endIndex - bodyStart >= length else { return nil }
        body = Data(data[bodyStart..<(bodyStart + length)])
    }
}
