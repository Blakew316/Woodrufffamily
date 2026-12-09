import AppKit
import WebRTC
import WoodruffKit

/// Whether Google lets an app send sound to a camera (talk to whoever's at the door), asked of Google itself with
/// nobody at the Mac. Google's camera service says a stream's offer must only receive sound ("a=recvonly"); this
/// asks for a stream that sends as well and writes down what Google answers. Run as a second copy of the app beside
/// the family's own, as a film check is (`MacFilmCheck`):
///
///     open -n "/path/to/Woodruff Family.app" --args -demo YES -macTalkCheck doorbell -macTalkCheckOut /a/folder
///
/// - `-macTalkCheck`: "doorbell" (the first doorbell), or part of a camera's name.
/// - `-macTalkCheckOut`: the folder its lines (talk.log) go in.
///
/// It uses the family's camera sign-in as it stands in the Keychain (only read: nothing is renewed into it or
/// written), asks Google for the cameras, then for two streams of that camera, one as the app asks today (receiving
/// only) and one that would send sound too. Nothing is sent to the camera: the microphone is never opened, and each
/// stream Google starts is stopped at once. The copy quits when it's done.
@MainActor
enum MacTalkCheck {
    private static var log: FileHandle?
    private static var pcs: [RTCPeerConnection] = []

    private static func say(_ words: String) {
        guard let data = (words + "\n").data(using: .utf8) else { return }
        log?.write(data)
    }

    static func startIfAsked() {
        let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        guard let want = given["macTalkCheck"] as? String, !want.isEmpty,
              let dir = given["macTalkCheckOut"] as? String, !dir.isEmpty else { return }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("talk.log")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        log = try? FileHandle(forWritingTo: file)
        Task { @MainActor in
            await run(want)
            say("CHECK finished")
            try? log?.synchronize()
            exit(0)
        }
    }

    private struct Problem: Error { let words: String }

    private static func request(_ method: String, _ url: String, token: String? = nil, json: [String: Any]? = nil,
                                form: [String: String]? = nil) async -> (code: Int, body: [String: Any]) {
        guard let u = URL(string: url) else { return (0, [:]) }
        var r = URLRequest(url: u, timeoutInterval: 20)
        r.httpMethod = method
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: json)
        }
        if let form {
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            r.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
                .joined(separator: "&").data(using: .utf8)
        }
        guard let (d, resp) = try? await URLSession.shared.data(for: r) else { return (0, [:]) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:])
    }

    /// The camera sign-in's token: the one kept while it lasts, else one renewed for this check alone (kept nowhere).
    private static func token() async throws -> String {
        if let a = Keychain.get("nest.access"), let e = Keychain.get("nest.expires").flatMap(Double.init),
           e > Date().timeIntervalSince1970 + 60 { return a }
        guard let refresh = Keychain.get("nest.refresh"), let id = Keychain.get("nest.client"),
              let secret = Keychain.get("nest.secret") else { throw Problem(words: "no camera sign-in on this Mac") }
        let r = await request("POST", "https://oauth2.googleapis.com/token",
                              form: ["refresh_token": refresh, "client_id": id, "client_secret": secret, "grant_type": "refresh_token"])
        guard let a = r.body["access_token"] as? String else { throw Problem(words: "Google didn't renew the sign-in (\(r.code))") }
        return a
    }

    /// An offer as the app makes it (sound, picture, a data channel, in that order), its sound receiving only or
    /// sending too (a track of the microphone's, which is never opened here: nothing is connected).
    /// [extra]: the usual three sections (receiving only), then a fourth, for sound sent ("-macTalkCheckExtra YES").
    private static func offer(sends: Bool, extra: Bool = false) async throws -> String {
        let config = RTCConfiguration()
        config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = NativeRTC.factory.peerConnection(with: config, constraints: none, delegate: nil) else {
            throw Problem(words: "no peer connection")
        }
        pcs.append(pc)
        if sends && !extra {
            let track = NativeRTC.factory.audioTrack(with: NativeRTC.factory.audioSource(with: none), trackId: "talk")
            track.isEnabled = false
            let both = RTCRtpTransceiverInit()
            both.direction = .sendRecv
            both.streamIds = ["talk"]
            _ = pc.addTransceiver(with: track, init: both)
        } else {
            let rx = RTCRtpTransceiverInit()
            rx.direction = .recvOnly
            _ = pc.addTransceiver(of: .audio, init: rx)
        }
        let rx = RTCRtpTransceiverInit()
        rx.direction = .recvOnly
        _ = pc.addTransceiver(of: .video, init: rx)
        _ = pc.dataChannel(forLabel: "data", configuration: RTCDataChannelConfiguration())
        if extra {
            let track = NativeRTC.factory.audioTrack(with: NativeRTC.factory.audioSource(with: none), trackId: "talk")
            track.isEnabled = false
            let out = RTCRtpTransceiverInit()
            out.direction = .sendOnly
            out.streamIds = ["talk"]
            _ = pc.addTransceiver(with: track, init: out)
        }
        let sdp: RTCSessionDescription = try await withCheckedThrowingContinuation { c in
            pc.offer(for: none) { sdp, error in
                if let sdp { c.resume(returning: sdp) } else { c.resume(throwing: error ?? Problem(words: "no offer")) }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(sdp) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        return sdp.sdp
    }

    /// [sdp] with its second sound section (the one that sends) moved to the end, after the data channel's.
    private static func sentSoundLast(_ sdp: String) -> String {
        let lines = sdp.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        var head: [String] = []
        var parts: [[String]] = []
        for line in lines {
            if line.hasPrefix("m=") { parts.append([line]) }
            else if parts.isEmpty { head.append(line) }
            else { parts[parts.count - 1].append(line) }
        }
        let sounds = parts.indices.filter { parts[$0][0].hasPrefix("m=audio") }
        guard sounds.count == 2 else { return sdp }
        let moved = parts.remove(at: sounds[1])
        parts.append(moved)
        return (head + parts.flatMap { $0 }).joined(separator: "\r\n") + "\r\n"
    }

    /// Each media section of an SDP as "audio sendrecv", "video sendonly", "application".
    private static func sections(_ sdp: String) -> String {
        var out: [String] = []
        var kind: String?
        var way = ""
        func close() { if let kind { out.append(way.isEmpty ? kind : "\(kind) \(way)") } }
        // ("\r\n" is one Character in Swift: split as text lines, not by characters.)
        for line in sdp.components(separatedBy: .newlines) where !line.isEmpty {
            if line.hasPrefix("m=") {
                close()
                kind = String(line.dropFirst(2).prefix { $0 != " " })
                way = ""
            } else if ["a=sendrecv", "a=sendonly", "a=recvonly", "a=inactive"].contains(line) {
                way = String(line.dropFirst(2))
            }
        }
        close()
        return out.joined(separator: ", ")
    }

    private static func run(_ want: String) async {
        do {
            let token = try await token()
            guard let project = Keychain.get("nest.project") else { throw Problem(words: "no Google project kept on this Mac") }
            let list = await request("GET", NestCameras.sdm + "enterprises/\(project)/devices", token: token)
            guard list.code == 200, let devices = list.body["devices"] as? [[String: Any]] else {
                throw Problem(words: "Google didn't list the cameras (\(list.code))")
            }
            var cameras: [(id: String, name: String, doorbell: Bool)] = []
            for d in devices {
                guard let id = d["name"] as? String, let traits = d["traits"] as? [String: Any],
                      let live = traits["sdm.devices.traits.CameraLiveStream"] as? [String: Any],
                      (live["supportedProtocols"] as? [String] ?? []).contains("WEB_RTC") else { continue }
                let custom = (traits["sdm.devices.traits.Info"] as? [String: Any])?["customName"] as? String ?? ""
                let room = ((d["parentRelations"] as? [[String: Any]])?.first?["displayName"] as? String) ?? ""
                let type = (d["type"] as? String) ?? ""
                cameras.append((id, custom.isEmpty ? room : custom, type.hasSuffix("DOORBELL")))
                say("CAMERA  \(custom.isEmpty ? room : custom)  \(type.components(separatedBy: ".").last ?? type)  traits: "
                    + traits.keys.map { $0.replacingOccurrences(of: "sdm.devices.traits.", with: "") }.sorted().joined(separator: " "))
            }
            let picked = want.lowercased() == "doorbell" ? cameras.first { $0.doorbell }
                : cameras.first { $0.name.lowercased().contains(want.lowercased()) }
            guard let cam = picked else { throw Problem(words: "no camera called \(want)") }
            say("CHECK   camera: \(cam.name)")
            // Google allows a handful of camera commands a minute for the whole family: one stream is asked for (the
            // one that would send sound; "-macTalkCheckPlain YES" asks for the app's usual one instead), and asked
            // once more after a minute when Google says it's had too many.
            let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            let plain = (given["macTalkCheckPlain"] as? String) == "YES"
            for sends in [!plain] {
                // "YES": as WebRTC orders them (sound, picture, sent sound, data). "LAST": the sent sound's section
                // moved after the data channel's, so the first three are the ones Google asks for, in its order.
                let shape = (given["macTalkCheckExtra"] as? String) ?? ""
                let extra = shape == "YES" || shape == "LAST"
                var offer = try await offer(sends: sends, extra: extra)
                if shape == "LAST" { offer = sentSoundLast(offer) }
                say("OFFER   \(sends ? "sending sound too" : "receiving only")\(extra ? " (in a section of its own)" : ""): \(sections(offer))")
                var r = await request("POST", NestCameras.sdm + "\(cam.id):executeCommand", token: token, json: [
                    "command": "sdm.devices.commands.CameraLiveStream.GenerateWebRtcStream", "params": ["offerSdp": offer],
                ])
                if r.code == 429 {
                    say("WAIT    Google says too many requests; asking once more in 75 s")
                    try? await Task.sleep(nanoseconds: 75_000_000_000)
                    r = await request("POST", NestCameras.sdm + "\(cam.id):executeCommand", token: token, json: [
                        "command": "sdm.devices.commands.CameraLiveStream.GenerateWebRtcStream", "params": ["offerSdp": offer],
                    ])
                }
                let results = r.body["results"] as? [String: Any] ?? [:]
                if r.code == 200, let answer = results["answerSdp"] as? String {
                    say("ANSWER  \(r.code): \(sections(answer))")
                    // Its sound section's own lines, for the record (no addresses or keys).
                    var inAudio = false
                    for line in answer.components(separatedBy: .newlines) {
                        if line.hasPrefix("m=") { inAudio = line.hasPrefix("m=audio") }
                        if inAudio, line.hasPrefix("m=") || line.hasPrefix("a=mid") || line.hasPrefix("a=rtpmap") || line.hasPrefix("a=send")
                            || line.hasPrefix("a=recv") || line.hasPrefix("a=inactive") || line.hasPrefix("a=msid") || line.hasPrefix("a=ssrc") {
                            say("        \(line.prefix(90))")
                        }
                    }
                    // Left a few seconds before it's stopped (commands are counted by the minute).
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    if let session = results["mediaSessionId"] as? String {
                        let stop = await request("POST", NestCameras.sdm + "\(cam.id):executeCommand", token: token, json: [
                            "command": "sdm.devices.commands.CameraLiveStream.StopWebRtcStream", "params": ["mediaSessionId": session],
                        ])
                        say("STOP    \(stop.code)")
                    }
                } else {
                    let error = r.body["error"] as? [String: Any]
                    say("REFUSED \(r.code): \((error?["status"] as? String) ?? "") \((error?["message"] as? String) ?? "")")
                }
            }
        } catch let p as Problem {
            say("PROBLEM \(p.words)")
        } catch {
            say("PROBLEM \(error.localizedDescription)")
        }
        for pc in pcs { pc.close() }
        pcs = []
    }
}
