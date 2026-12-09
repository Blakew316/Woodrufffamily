import AudioToolbox
import Foundation

/// The doorbell's chime on Apple TV: two soft notes, made here (the app keeps no sound file), played as one of tvOS's
/// own sound effects (AudioServices). The app's audio session, which a film sets up for its sound, is never touched:
/// a sound played through that could make a receiver change format. `TVAlerts.show` plays it only for a ring that has
/// just happened, with nothing playing or open in Woodruff. tvOS's own setting for sound effects decides whether it's
/// heard.
enum TVChime {
    @MainActor private static var sound: SystemSoundID?

    /// Plays the chime (made the first time it's asked for).
    @MainActor static func ring() {
        if sound == nil { sound = make() }
        if let sound { AudioServicesPlaySystemSound(sound) }
    }

    /// The chime as a 16-bit mono WAV: E5 then C5, each with a quick start and a slow fade, 1.3 s in all.
    static func wav(rate: Int = 44_100) -> Data {
        let count = Int(Double(rate) * 1.3)
        var samples = [Int16](repeating: 0, count: count)
        // (when it starts, its pitch)
        let notes: [(start: Double, pitch: Double)] = [(0, 659.25), (0.42, 523.25)]
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            var v = 0.0
            for n in notes where t >= n.start {
                let at = t - n.start
                let attack = min(1, at / 0.006)
                v += sin(2 * .pi * n.pitch * at) * exp(-at / 0.32) * attack
            }
            samples[i] = Int16(max(-1, min(1, v * 0.3)) * 32_000)
        }
        var data = Data()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); put32(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put32(16); put16(1); put16(1)
        put32(UInt32(rate)); put32(UInt32(rate * 2)); put16(2); put16(16)
        data.append(contentsOf: Array("data".utf8)); put32(bytes)
        samples.withUnsafeBufferPointer { p in
            for s in p { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        }
        return data
    }

    @MainActor private static func make() -> SystemSoundID? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("woodruff-ring.wav")
        guard (try? wav().write(to: file, options: .atomic)) != nil else { return nil }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(file as CFURL, &id) == kAudioServicesNoError else { return nil }
        return id
    }
}
