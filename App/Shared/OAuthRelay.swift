import Foundation
import Network
import AuthenticationServices
#if os(iOS) || os(tvOS)
import UIKit
#else
import AppKit
#endif

/// Signs in to a service (Google for the cameras, Samsung SmartThings) in Apple's sign-in browser, the same
/// way the TVs do: the service sends you back to the family's small relay page, which passes the one-time
/// code over the Wi‑Fi to this device. Here a tiny listener on this device takes it, so no server is involved.
#if !os(tvOS)
@MainActor
final class OAuthRelay: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let redirect = "https://blakew316.github.io/woodrufffiles/oauth.html"

    enum Failure: LocalizedError {
        case noWiFi, cancelled, refused(String)
        var errorDescription: String? {
            switch self {
            case .noWiFi: return "Connect to your home Wi‑Fi first."
            case .cancelled: return "Sign-in was cancelled."
            case .refused(let m): return m
            }
        }
    }

    private var listener: NWListener?
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<String, Error>?
    private var nonce = ""

    /// Opens the sign-in page [authorize] (given the state to pass along) and returns the code it hands back.
    func signIn(authorize: (String) -> URL) async throws -> String {
        // One sign-in at a time on a relay: a second would leave the first waiting for ever.
        guard continuation == nil, listener == nil else { throw Failure.refused("A sign-in is already open.") }
        guard let ip = LocalAddress.current() else { throw Failure.noWiFi }
        let port: UInt16
        do { port = try await startListener() } catch { listener?.cancel(); listener = nil; throw error }
        guard port != 0 else { listener?.cancel(); listener = nil; throw Failure.noWiFi }
        nonce = UUID().uuidString
        let payload = ["r": "http://\(ip):\(port)", "n": nonce]
        let state = (try? JSONSerialization.data(withJSONObject: payload))?.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") ?? ""
        defer { listener?.cancel(); listener = nil; session = nil }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            continuation = c
            let s = ASWebAuthenticationSession(url: authorize(state), callbackURLScheme: "woodruff") { [weak self] _, error in
                Task { @MainActor in
                    if let error, (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { self?.finish(.failure(Failure.cancelled)) }
                    else if let error { self?.finish(.failure(error)) }
                    // Back in the app without a code (the relay couldn't reach this device): never hang.
                    else {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        self?.finish(.failure(Failure.refused("Sign-in didn’t finish. Make sure this device is on the home Wi‑Fi and try again.")))
                    }
                }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = false
            session = s
            if !s.start() { finish(.failure(Failure.refused("Couldn’t open the sign-in page."))) }
            // Never wait forever (only this sign-in: a later one on the same relay keeps going).
            let mine = nonce
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard let self, self.nonce == mine, self.continuation != nil else { return }
                self.finish(.failure(Failure.refused("Sign-in timed out.")))
                self.session?.cancel()
            }
        }
    }

    private func finish(_ r: Result<String, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(with: r)
    }

    private func startListener() async throws -> UInt16 {
        let l = try NWListener(using: .tcp, on: .any)
        listener = l
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let line = text.split(separator: "\r\n").first.map(String.init) ?? ""
                let parts = line.split(separator: " ")
                var code: String?, error: String?, state: String?
                if parts.count >= 2, let u = URLComponents(string: "http://x" + parts[1]) {
                    code = u.queryItems?.first { $0.name == "code" }?.value
                    error = u.queryItems?.first { $0.name == "error" }?.value
                    state = u.queryItems?.first { $0.name == "state" }?.value
                }
                // Send the browser back to the app, which closes it.
                let reply = "HTTP/1.1 302 Found\r\nLocation: woodruff://signed-in\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
                Task { @MainActor in
                    guard let self else { return }
                    // Only an answer carrying this sign-in's own state counts.
                    guard let state, self.stateMatches(state) else { return }
                    if let code { self.finish(.success(code)); self.session?.cancel() }
                    else if let error { self.finish(.failure(Failure.refused("Sign-in was refused (\(error))."))); self.session?.cancel() }
                }
            }
        }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            var done = false
            l.stateUpdateHandler = { s in
                guard !done else { return }
                switch s {
                case .ready: done = true; c.resume(returning: l.port?.rawValue ?? 0)
                case .failed(let e), .waiting(let e): done = true; c.resume(throwing: e)
                case .cancelled: done = true; c.resume(throwing: Failure.noWiFi)
                default: break
                }
            }
            l.start(queue: .main)
        }
    }

    private func stateMatches(_ s: String) -> Bool {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let d = Data(base64Encoded: b), let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return false }
        return o["n"] == nonce
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(iOS) || os(tvOS)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
            #else
            return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
            #endif
        }
    }
}
#else
/// Apple TV signs in to nothing itself: the family's sign-ins come to it through the settings sync.
@MainActor
final class OAuthRelay: NSObject {
    static let redirect = "https://blakew316.github.io/woodrufffiles/oauth.html"

    enum Failure: LocalizedError {
        case noWiFi, cancelled, refused(String)
        var errorDescription: String? {
            switch self {
            case .noWiFi: return "Connect to your home Wi‑Fi first."
            case .cancelled: return "Sign-in was cancelled."
            case .refused(let m): return m
            }
        }
    }

    func signIn(authorize: (String) -> URL) async throws -> String {
        throw Failure.refused("Sign in on your iPhone or Mac. The Apple TV gets the sign-in from the family.")
    }
}
#endif

/// This device's address on the home network.
enum LocalAddress {
    static func current() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let addr = i.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let private_ = ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || (ip.hasPrefix("172.") && (16...31).contains(Int(ip.split(separator: ".")[1]) ?? 0))
            if private_ { if name == "en0" { return ip }; best = best ?? ip }
        }
        return best
    }
}

/// Form-encoded POST, for OAuth token exchanges.
func formPost(_ url: String, _ fields: [String: String], basic: (String, String)? = nil) async throws -> [String: Any] {
    var r = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
    r.httpMethod = "POST"
    r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    if let pair = basic { r.setValue("Basic " + Data("\(pair.0):\(pair.1)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization") }
    var c = URLComponents()
    c.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
    r.httpBody = Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    let (d, resp) = try await URLSession.shared.data(for: r)
    let json = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
        // Its code too, when it gives words as well ("Bad Request (invalid_grant)"): the code is what says the sign-in
        // itself was turned down (it was dropped whenever words came, and a dead sign-in was tried again at every ask).
        let code = json["error"] as? String, words = json["error_description"] as? String
        let msg = words.map { w in code.map { c in w.contains(c) ? w : "\(w) (\(c))" } ?? w } ?? code ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
        throw OAuthRelay.Failure.refused(msg)
    }
    return json
}
