import Foundation
import HomeKit
import UIKit
import WoodruffKit

/// The lights in Apple Home (Cync bulbs over Matter, and any other), shown and controlled with the Govee ones.
/// On iPhone, iPad and Apple TV. A Mac app can't use HomeKit itself: the Mac reads it through Woodruff Home Helper.
@MainActor
final class HomeKitLights: NSObject, HMHomeManagerDelegate, HMHomeDelegate, HMAccessoryDelegate {
    static let shared = HomeKitLights()

    /// Built with the HomeKit capability (WOODRUFF_HOMEKIT=YES); without it, HomeKit isn't touched at all.
    static var enabled: Bool { (Bundle.main.object(forInfoDictionaryKey: "WoodruffHomeKit") as? String) == "YES" }

    private var manager: HMHomeManager?
    private var accessories: [String: HMAccessory] = [:]
    private var others: [String: HMAccessory] = [:]
    private var pending: Task<Void, Never>?
    private var reloading: Task<Void, Never>?
    /// Whether each light was last set to a white temperature (true) or a colour (false). HomeKit keeps both
    /// hue/saturation and colour temperature, so which one the light shows is what was set last.
    private var whiteMode: [String: Bool] = [:]
    /// A change to an accessory that didn't go through (accessory id → what to say, until when).
    private var failed: [String: (message: String, until: Date)] = [:]
    /// Values just written, shown at once while the accessory takes them (accessory id → characteristic type →
    /// the value, and which write it came from). The accessory's answer replaces them.
    private var showing: [String: [String: (value: Double, stamp: Int)]] = [:]
    private var writes = 0
    /// Changes asked for before Apple Home had read its homes (the first moments after opening), with when: they're
    /// carried out as soon as it has.
    private var early: [(at: Date, run: () -> Void)] = []
    /// The changes kept in `early` are about to be carried out: one made meanwhile joins them, so it goes after them.
    private var holding = false
    /// The change on its way to each accessory: the next one to the same accessory goes after it, so two taps in
    /// quick succession arrive in the order they were made (they used to interleave, and the first could win).
    private var chains: [String: Task<Void, Never>] = [:]
    /// The newest change of each kind asked of each light (by "id kind"), by its number in `writes`.
    private var newest: [String: Int] = [:]
    /// Apple Home has read its homes since it started, and its lights have gone to SmartHome: before then it lists
    /// nothing, and a change to one of its lights or accessories is turned away. Also true when it never will here
    /// (not allowed, or restricted).
    private(set) var ready = false
    private var homesRead = false
    var isStarted: Bool { manager != nil }
    /// What's in Apple Home has been handed on at least once since the start (the Mac's helper waits for it before it
    /// answers, rather than say there's nothing).
    private(set) var published = false

    func start() {
        guard manager == nil, !Demo.isOn else { return }
        guard Self.enabled else {
            AccessoryStore.shared.homeProblem = "This copy of Woodruff was built without Apple Home, so the ecobee can only come in through SmartThings (Settings → Smart Home → Devices)."
            // Nothing from Apple Home here (not even what an earlier copy kept for the next launch).
            if !AccessoryStore.shared.fromHome.isEmpty { AccessoryStore.shared.fromHome = [] }
            return
        }
        let m = HMHomeManager()
        m.delegate = self
        manager = m
        SmartHome.shared.homeControl = { [weak self] light, command in self?.send(light, command) }
        AccessoryStore.shared.homeControl = { [weak self] device, command in self?.send(device, command) }
    }

    /// Reads everything again (when the app comes back to the front).
    func refresh() {
        guard let manager else { return }
        // Nothing found yet (the homes weren't ready the first time): look through them again.
        if accessories.isEmpty && others.isEmpty { loadSoon() }
        for home in manager.homes {
            for a in home.accessories { for s in a.services where s.serviceType != HMServiceTypeAccessoryInformation { read(s) } }
        }
    }

    /// Reads one accessory again (its page or the thermostat controls just opened).
    func refresh(device id: String) {
        guard let a = others[id] ?? accessories[id] else { refresh(); return }
        for s in a.services where s.serviceType != HMServiceTypeAccessoryInformation { read(s) }
    }

    /// Looks through Apple Home again from the start (a new accessory, a thermostat that hasn't shown up).
    func reload() {
        if manager == nil { start() } else { load() }
    }

    // MARK: HomeKit

    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in
            self.homesRead = true
            self.load()
            guard !self.early.isEmpty, !self.holding else { return }
            // A moment first, for the accessories' own values to come in (which mode the thermostat is in decides
            // where a temperature is written; whether it's in reach, whether the change is tried at all).
            self.holding = true
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let waiting = self.early
            self.early = []
            self.holding = false
            for change in waiting where change.at.timeIntervalSinceNow > -12 { change.run() }
        }
    }

    /// Permission given (or taken away) for Apple Home.
    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Task { @MainActor in self.loadSoon() }
    }

    nonisolated func homeManager(_ manager: HMHomeManager, didAdd home: HMHome) {
        Task { @MainActor in self.loadSoon() }
    }

    nonisolated func homeManager(_ manager: HMHomeManager, didRemove home: HMHome) {
        Task { @MainActor in self.loadSoon() }
    }

    // An accessory added in the Home app (the ecobee, a new plug) shows up without restarting Woodruff.
    nonisolated func home(_ home: HMHome, didAdd accessory: HMAccessory) {
        Task { @MainActor in self.loadSoon() }
    }

    nonisolated func home(_ home: HMHome, didRemove accessory: HMAccessory) {
        Task { @MainActor in self.loadSoon() }
    }

    nonisolated func home(_ home: HMHome, didUpdate room: HMRoom, for accessory: HMAccessory) {
        Task { @MainActor in self.publishSoon() }
    }

    nonisolated func accessoryDidUpdateName(_ accessory: HMAccessory) {
        Task { @MainActor in self.publishSoon() }
    }

    nonisolated func accessoryDidUpdateServices(_ accessory: HMAccessory) {
        Task { @MainActor in self.loadSoon() }
    }

    nonisolated func accessory(_ accessory: HMAccessory, service: HMService, didUpdateValueFor characteristic: HMCharacteristic) {
        // Changed elsewhere (the Home app, Siri, the Cync app): note whether it went to a colour or a white.
        let type = characteristic.characteristicType
        let key = "home:" + accessory.uniqueIdentifier.uuidString
        let white = type == HMCharacteristicTypeColorTemperature && Self.isWhite(characteristic)
        Task { @MainActor in
            if type == HMCharacteristicTypeColorTemperature { if white { self.whiteMode[key] = true } }
            else if type == HMCharacteristicTypeHue || type == HMCharacteristicTypeSaturation { self.whiteMode[key] = false }
            self.publishSoon()
        }
    }

    nonisolated func accessoryDidUpdateReachability(_ accessory: HMAccessory) {
        let key = "home:" + accessory.uniqueIdentifier.uuidString
        let reachable = accessory.isReachable
        Task { @MainActor in
            // Back in reach: whatever changed while it was away never arrived, and it may no longer be telling of its
            // changes. Asked to again, and read as it is now (it used to keep its old state until the app was left
            // and opened again).
            if reachable, let a = self.others[key] ?? self.accessories[key] {
                for sv in a.services where sv.serviceType != HMServiceTypeAccessoryInformation {
                    for c in sv.characteristics where c.properties.contains(HMCharacteristicPropertySupportsEventNotification) {
                        c.enableNotification(true) { @Sendable _ in }
                    }
                    self.read(sv)
                }
            }
            self.publishSoon()
        }
    }

    /// A colour temperature the light can really show as a white: inside the characteristic's own range and no bluer
    /// than 10,000 K. (A Cync fixture set to a colour reports the range's floor, 50, which came out as a 20,000 K
    /// "white": drawn blue-white, with no white and no colour marked.)
    nonisolated private static func isWhite(_ c: HMCharacteristic) -> Bool {
        guard let mired = (c.value as? NSNumber)?.doubleValue, mired >= 100 else { return false }
        if let lo = c.metadata?.minimumValue?.doubleValue, mired < lo { return false }
        if let hi = c.metadata?.maximumValue?.doubleValue, mired > hi { return false }
        return true
    }

    /// Apple Home is refused or restricted here: it will never list anything.
    private func refused(_ m: HMHomeManager) -> Bool {
        let s = m.authorizationStatus
        return s.contains(.restricted) || (s.contains(.determined) && !s.contains(.authorized))
    }

    /// Several changes arrive together (permission, then the homes): look through them once.
    private func loadSoon() {
        reloading?.cancel()
        reloading = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            load()
        }
    }

    /// Why there's nothing from Apple Home (no permission, no home yet), for the thermostat pill and Settings.
    private func noteAccess(_ m: HMHomeManager) {
        let s = m.authorizationStatus
        let problem: String?
        // The Mac's own words in Woodruff Home Helper (an iPad-style app there): the Mac's Woodruff shows them as they
        // are, and its button opens the helper.
        if s.contains(.restricted) {
            #if os(tvOS)
            problem = "Apple Home is restricted on this Apple TV. Allow it in Settings and the ecobee shows up here."
            #elseif targetEnvironment(macCatalyst)
            problem = "Apple Home is restricted on this Mac (System Settings → Screen Time → Content & Privacy). Allow it and the ecobee shows up in Woodruff."
            #else
            problem = "Apple Home is restricted on this iPhone (Screen Time → Content & Privacy Restrictions). Allow it and the ecobee shows up here."
            #endif
        } else if s.contains(.determined) && !s.contains(.authorized) {
            #if targetEnvironment(macCatalyst)
            problem = "Woodruff Home Helper isn’t allowed to use Apple Home. Open it and click Allow when the Mac asks, or turn it on in System Settings → Privacy & Security → HomeKit."
            #else
            problem = "Woodruff isn’t allowed to use Apple Home. Open Settings and allow it (also under Privacy & Security → HomeKit), and the ecobee shows up here."
            #endif
        } else if s.contains(.authorized) && m.homes.isEmpty && homesRead {
            #if os(tvOS)
            problem = "This Apple TV isn’t in a home yet. Add it to your home in Settings → AirPlay and HomeKit, and the ecobee shows up here."
            #elseif targetEnvironment(macCatalyst)
            problem = "There’s no home in the Home app on this Mac yet. Set one up there and add the ecobee to it."
            #else
            problem = "There’s no home in the Home app on this iPhone yet. Set one up there and add the ecobee to it."
            #endif
        } else {
            problem = nil
        }
        if AccessoryStore.shared.homeProblem != problem { AccessoryStore.shared.homeProblem = problem }
        // Nothing will ever be listed here: nothing to wait for.
        if s.contains(.restricted) || (s.contains(.determined) && !s.contains(.authorized)) { ready = true }
    }

    private func load() {
        guard let manager else { return }
        noteAccess(manager)
        // Until Apple Home has read its homes it lists none. That isn't "nothing there": what was kept from last time
        // stays (it used to be emptied, on screen and in what's kept, whenever permission was reported before the
        // homes were), unless Apple Home is refused here.
        guard homesRead || refused(manager) else { return }
        accessories = [:]
        others = [:]
        for home in manager.homes {
            home.delegate = self
            for a in home.accessories {
                guard let s = bulb(a) else {
                    // Everything else: plugs, locks, thermostats, sensors, blinds, HomePod temperature…
                    guard primary(a) != nil || Self.isHomePod(a) else { continue }
                    a.delegate = self
                    others[id(a)] = a
                    for sv in a.services where sv.serviceType != HMServiceTypeAccessoryInformation {
                        for c in sv.characteristics where c.properties.contains(HMCharacteristicPropertySupportsEventNotification) {
                            c.enableNotification(true) { @Sendable _ in }
                        }
                        read(sv)
                    }
                    continue
                }
                // Govee lights are already handled directly over the Wi‑Fi.
                if a.manufacturer?.localizedCaseInsensitiveContains("govee") == true { continue }
                a.delegate = self
                accessories[id(a)] = a
                for c in s.characteristics where c.properties.contains(HMCharacteristicPropertySupportsEventNotification) {
                    c.enableNotification(true) { @Sendable _ in }
                }
                read(s)
            }
        }
        // With the values just asked for (shown once, rather than first without them and again as they arrive).
        publishSoon()
        recordSoon()
    }

    private var recording: Task<Void, Never>?

    /// A few seconds after Apple Home is looked through (its values have been read by then), every accessory goes to
    /// the device log (`DeviceLog`) as Apple Home itself describes it: each service and each characteristic, with its
    /// value, its range and whether it can be set, and what Woodruff shows for it (or that it shows nothing). So an
    /// accessory whose page doesn't offer what it can do, or that has no page at all, can be seen for what it is.
    private func recordSoon() {
        recording?.cancel()
        recording = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let manager, homesRead else { return }
            var lines: [String] = [], shapes: [String] = []
            for home in manager.homes {
                for a in home.accessories.sorted(by: { $0.name < $1.name }) {
                    let described = describe(a)
                    lines.append(described.line)
                    shapes.append(described.shape)
                }
            }
            DeviceLog.inventory("Apple Home", lines, shapes: shapes)
        }
    }

    /// One accessory in Apple Home's own terms. Services and characteristics go by Apple's short codes ("4A" is a
    /// thermostat, "11" its current temperature): `code=value[lowest-highest/step](allowed values)w`, w for one that
    /// can be set. [shape] is the same without the values.
    private func describe(_ a: HMAccessory) -> (line: String, shape: String) {
        func code(_ uuid: String) -> String {
            let u = uuid.uppercased()
            guard u.hasSuffix("-0000-1000-8000-0026BB765291") else { return String(u.prefix(8)) }
            let short = String(u.prefix(8).drop(while: { $0 == "0" }))
            return short.isEmpty ? "0" : short
        }
        func text(_ v: Any?) -> String {
            guard let v else { return "?" }
            if let n = v as? NSNumber {
                let d = n.doubleValue
                return d == d.rounded() ? String(Int(d)) : String(format: "%.2f", d)
            }
            if let s = v as? String { return "\"\(s.prefix(24))\"" }
            return "…"
        }
        let shown: String
        if bulb(a) != nil {
            shown = a.manufacturer?.localizedCaseInsensitiveContains("govee") == true ? "a Govee light, left to Govee" : "shown as a light"
        } else if let d = device(a) {
            shown = "shown as \(d.kind.rawValue)"
        } else {
            shown = "not shown"
        }
        var head = [a.name, a.room?.name ?? "no room", [a.manufacturer, a.model].compactMap { $0 }.joined(separator: " "),
                    a.category.localizedDescription, a.isReachable ? "reachable" : "not reachable"]
        if a.isBridged { head.append("bridged") }
        head.append(shown)
        var services: [String] = [], serviceShapes: [String] = []
        for s in a.services where s.serviceType != HMServiceTypeAccessoryInformation {
            var parts: [String] = [], partShapes: [String] = []
            var own = 0
            for c in s.characteristics {
                // The maker's own characteristics are only counted, and the name says nothing new.
                guard c.characteristicType.uppercased().hasSuffix("-0000-1000-8000-0026BB765291") else { own += 1; continue }
                guard c.characteristicType != HMCharacteristicTypeName else { continue }
                var shape = code(c.characteristicType)
                var range = ""
                if let m = c.metadata {
                    if let low = m.minimumValue, let high = m.maximumValue {
                        range += "[\(text(low))-\(text(high))\(m.stepValue.map { "/" + text($0) } ?? "")]"
                    }
                    if let valid = m.validValues, !valid.isEmpty { range += "(\(valid.map { text($0) }.joined(separator: ",")))" }
                }
                if c.properties.contains(HMCharacteristicPropertyWritable) { range += "w" }
                shape += range
                partShapes.append(shape)
                parts.append("\(code(c.characteristicType))=\(text(c.value))\(range)")
            }
            let lead = code(s.serviceType) + (s.isPrimaryService ? "*" : "")
            let tail = own > 0 ? " +\(own) own" : ""
            services.append("\(lead){\(parts.joined(separator: " "))\(tail)}")
            serviceShapes.append("\(lead){\(partShapes.joined(separator: " "))\(tail)}")
        }
        let front = head.joined(separator: " | ")
        return (front + " | " + services.joined(separator: " "), front + " | " + serviceShapes.joined(separator: " "))
    }

    private func read(_ s: HMService) {
        for c in s.characteristics where c.properties.contains(HMCharacteristicPropertyReadable) {
            c.readValue { @Sendable _ in Task { @MainActor in HomeKitLights.shared.publishSoon() } }
        }
    }

    /// Several values arrive at once; show them together. Within 150 ms of the first, not of the last: an
    /// accessory that reports all the time (a plug's power reading) used to put the showing off for as long as it
    /// kept reporting, so nothing else changed on screen either.
    private func publishSoon() {
        guard pending == nil else { return }
        pending = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            pending = nil
            publish()
        }
    }

    private func publish() {
        guard let manager, homesRead || refused(manager) else { return }
        let list = accessories.values.compactMap { a -> GoveeLight? in
            guard let s = bulb(a) else { return nil }
            var l = GoveeLight(id: id(a), sku: a.manufacturer ?? "Apple Home", name: a.name, source: "home", zone: a.room?.name)
            l.on = (value(s, HMCharacteristicTypePowerState) as? NSNumber)?.boolValue ?? false
            // A light without dimming is at full when on; one that says 0 % while on shows 1 %.
            l.brightness = max(1, min(100, (value(s, HMCharacteristicTypeBrightness) as? NSNumber)?.intValue ?? 100))
            let sat = (value(s, HMCharacteristicTypeSaturation) as? NSNumber)?.doubleValue
            let hue = (value(s, HMCharacteristicTypeHue) as? NSNumber)?.doubleValue
            let temperature = s.characteristics.first { $0.characteristicType == HMCharacteristicTypeColorTemperature }
            // Only a white it can show (`isWhite`); else it's on a colour.
            let mired = temperature.flatMap { Self.isWhite($0) ? ($0.value as? NSNumber)?.doubleValue : nil } ?? 0
            // The whites it has, as it gives them (warmest to coolest; none bluer than 10,000 K).
            if let lo = temperature?.metadata?.minimumValue?.doubleValue, let hi = temperature?.metadata?.maximumValue?.doubleValue, lo > 0, hi >= lo {
                l.kelvinMin = Int((1_000_000 / hi).rounded())
                l.kelvinMax = Int((1_000_000 / max(lo, 100)).rounded())
            }
            let white = (whiteMode[l.id] ?? ((sat ?? 0) < 10)) && mired > 0
            if mired > 0, white || hue == nil {
                l.kelvin = Int((1_000_000 / mired).rounded())
            } else if let hue, let sat, sat > 0 {
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
                UIColor(hue: max(0, min(1, hue / 360)), saturation: max(0, min(1, sat / 100)), brightness: 1, alpha: 1)
                    .getRed(&r, green: &g, blue: &b, alpha: nil)
                l.color = LightColor(r: Int((r * 255).rounded()), g: Int((g * 255).rounded()), b: Int((b * 255).rounded()))
            } else if mired > 0 {
                l.kelvin = Int((1_000_000 / mired).rounded())
            }
            // Off the network (bulb switched off at the wall): shown as Offline, controls off, until it's back.
            l.offline = a.isReachable ? nil : true
            return l
        }
        SmartHome.shared.setHomeLights(list)
        // In a steady order (by id), and only when something changed: HomeKit reports often, and mostly nothing new.
        let devices = others.values.compactMap { self.device($0) }.sorted { $0.id < $1.id }
        if AccessoryStore.shared.fromHome != devices { AccessoryStore.shared.fromHome = devices }
        // (Handed on for the Mac's helper only once the homes are read: an empty list before then isn't Apple Home's.)
        if homesRead { ready = true; published = true }
    }

    // MARK: Other accessories

    private static let order: [String] = [
        HMServiceTypeLockMechanism, HMServiceTypeGarageDoorOpener, HMServiceTypeThermostat, HMServiceTypeWindowCovering,
        HMServiceTypeFan, HMServiceTypeAirPurifier, HMServiceTypeOutlet, HMServiceTypeSwitch,
        HMServiceTypeLeakSensor, HMServiceTypeSmokeSensor, HMServiceTypeCarbonMonoxideSensor, HMServiceTypeContactSensor,
        HMServiceTypeMotionSensor, HMServiceTypeOccupancySensor, HMServiceTypeTemperatureSensor, HMServiceTypeHumiditySensor,
    ]

    /// The service that says what the accessory is.
    private func primary(_ a: HMAccessory) -> HMService? {
        for t in Self.order { if let s = a.services.first(where: { $0.serviceType == t }) { return s } }
        return nil
    }

    /// A value of the accessory: one just written (until the accessory answers), else what it last said, from
    /// [preferred] first (an ecobee also has temperature and occupancy sensors; its thermostat's reading counts).
    private func num(_ a: HMAccessory, _ type: String, in preferred: HMService? = nil) -> Double? {
        if let shown = showing[id(a)]?[type] { return shown.value }
        if let preferred, let c = preferred.characteristics.first(where: { $0.characteristicType == type }), let v = c.value as? NSNumber {
            return v.doubleValue
        }
        for s in a.services {
            if let c = s.characteristics.first(where: { $0.characteristicType == type }), let v = c.value as? NSNumber { return v.doubleValue }
        }
        return nil
    }

    /// A value to write, as a number (for showing it before the accessory answers).
    private static func number(_ v: Any) -> Double? {
        if let b = v as? Bool { return b ? 1 : 0 }
        if let i = v as? Int { return Double(i) }
        if let d = v as? Double { return d }
        return nil
    }

    /// A HomePod (its temperature and humidity are all Apple Home gives other apps of it; playing is only Apple's).
    private static func isHomePod(_ a: HMAccessory) -> Bool {
        (a.model ?? "").localizedCaseInsensitiveContains("homepod") || a.name.localizedCaseInsensitiveContains("homepod")
    }

    private func device(_ a: HMAccessory) -> HomeDevice? {
        if Self.isHomePod(a) {
            var d = HomeDevice(id: id(a), name: a.name, source: "home", kind: .sensor, zone: a.room?.name, status: "")
            d.reachable = a.isReachable
            let mini = (a.model ?? "").localizedCaseInsensitiveContains("mini") || a.name.localizedCaseInsensitiveContains("mini")
            d.product = mini ? "HomePod mini" : "HomePod"
            var bits: [String] = []
            if let t = num(a, HMCharacteristicTypeCurrentTemperature) { d.temperature = t; bits.append(temperatureText(t)) }
            if let h = num(a, HMCharacteristicTypeCurrentRelativeHumidity) { d.humidity = Int(h); bits.append("\(Int(h))% Humidity") }
            d.status = bits.isEmpty ? (d.product ?? "HomePod") : bits.joined(separator: " · ")
            return d
        }
        guard let p = primary(a) else { return nil }
        var d = HomeDevice(id: id(a), name: a.name, source: "home", kind: .sensor, zone: a.room?.name, status: "")
        d.reachable = a.isReachable
        d.product = a.manufacturer   // who made it ("GE Lighting" for a Cync plug…)
        let power = num(a, HMCharacteristicTypePowerState).map { $0 != 0 } ?? num(a, HMCharacteristicTypeActive).map { $0 != 0 }
        switch p.serviceType {
        case HMServiceTypeLockMechanism:
            d.kind = .lock
            let st = max(0, min(3, Int(num(a, HMCharacteristicTypeCurrentLockMechanismState) ?? 3)))
            let target = num(a, HMCharacteristicTypeTargetLockMechanismState).map { Int($0) }
            d.locked = st == 1 ? true : st == 0 ? false : nil
            d.status = ["Unlocked", "Locked", "Jammed", "Unknown"][st]
            // Asked to lock or unlock and still on its way there.
            if st < 2, let target, target != st, target == 0 || target == 1 { d.status = target == 1 ? "Locking…" : "Unlocking…" }
            d.alert = st == 2
        case HMServiceTypeGarageDoorOpener:
            d.kind = .garage
            let st = max(0, min(4, Int(num(a, HMCharacteristicTypeCurrentDoorState, in: p) ?? 1)))
            d.doorOpen = st != 1
            d.status = ["Open", "Closed", "Opening", "Closing", "Stopped"][st]
            // Asked to open or close and not moving yet: say so (and the button already offers the other way).
            let asked = num(a, HMCharacteristicTypeTargetDoorState, in: p).map { Int($0) }
            if st == 0 || st == 1, let asked, asked == 0 || asked == 1, asked != st {
                d.status = asked == 0 ? "Opening…" : "Closing…"
                d.doorOpen = asked == 0
            }
            if num(a, HMCharacteristicTypeObstructionDetected, in: p) == 1 { d.status = "Obstructed"; d.alert = true }
        case HMServiceTypeThermostat:
            d.kind = .thermostat
            d.temperature = num(a, HMCharacteristicTypeCurrentTemperature, in: p)
            d.target = num(a, HMCharacteristicTypeTargetTemperature, in: p)
            let names = ["off", "heat", "cool", "auto"]
            let target = max(0, min(3, Int(num(a, HMCharacteristicTypeTargetHeatingCooling, in: p) ?? 0)))
            d.thermostatMode = names[target]
            // The modes this one offers (a system without cooling has no Cool).
            let valid = (p.characteristics.first { $0.characteristicType == HMCharacteristicTypeTargetHeatingCooling }?.metadata?.validValues ?? [])
                .map { $0.intValue }.filter { $0 >= 0 && $0 <= 3 }
            d.modes = valid.isEmpty ? names : Array(Set(valid)).sorted().map { names[$0] }
            let current = Int(num(a, HMCharacteristicTypeCurrentHeatingCooling, in: p) ?? 0)
            d.action = current == 1 ? "heating" : current == 2 ? "cooling" : "idle"
            // In heat or cool the target is the one temperature; in auto it holds between two.
            d.heatTo = target == 3 ? num(a, HMCharacteristicTypeHeatingThreshold, in: p) ?? d.target : d.target
            d.coolTo = target == 3 ? num(a, HMCharacteristicTypeCoolingThreshold, in: p) ?? d.target : d.target
            d.humidity = num(a, HMCharacteristicTypeCurrentRelativeHumidity, in: p).map { Int($0.rounded()) }
            d.status = thermostatStatus(d)
        case HMServiceTypeWindowCovering:
            d.kind = .blinds
            let pos = max(0, min(100, Int(num(a, HMCharacteristicTypeCurrentPosition, in: p) ?? 0)))
            let target = num(a, HMCharacteristicTypeTargetPosition, in: p).map { max(0, min(100, Int($0))) }
            // Moving (or just asked to): where it's going, so a second tap goes the other way.
            let moving = num(a, HMCharacteristicTypePositionState, in: p).map { Int($0) != 2 } ?? false
            let asked = showing[d.id]?[HMCharacteristicTypeTargetPosition] != nil
            if let target, target != pos, moving || asked {
                d.position = target
                d.status = target > pos ? "Opening…" : "Closing…"
            } else {
                d.position = pos
                d.status = pos == 0 ? "Closed" : pos >= 100 ? "Open" : "\(pos)% Open"
            }
        case HMServiceTypeFan, HMServiceTypeAirPurifier:
            d.kind = .fan
            d.isOn = power ?? false
            let speed = num(a, HMCharacteristicTypeRotationSpeed)
            d.speed = speed.map { Int($0) }
            d.swing = num(a, HMCharacteristicTypeSwingMode).map { $0 != 0 }
            d.status = d.isOn == true ? (speed.map { "On · \(Int($0))%" } ?? "On") + (d.swing == true ? " · Oscillating" : "") : "Off"
        case HMServiceTypeOutlet:
            d.kind = .outlet
            d.isOn = power ?? false
            d.status = d.isOn == true ? "On" : "Off"
        case HMServiceTypeSwitch:
            d.kind = .toggle
            d.isOn = power ?? false
            d.status = d.isOn == true ? "On" : "Off"
        default:
            d.kind = .sensor
            var bits: [String] = []
            if num(a, HMCharacteristicTypeLeakDetected) == 1 { bits.append("Leak Detected"); d.alert = true }
            if num(a, HMCharacteristicTypeSmokeDetected) == 1 { bits.append("Smoke Detected"); d.alert = true }
            if num(a, HMCharacteristicTypeCarbonMonoxideDetected) == 1 { bits.append("Carbon Monoxide"); d.alert = true }
            if let c = num(a, HMCharacteristicTypeContactState) { bits.append(c == 0 ? "Closed" : "Open") }
            if let m = num(a, HMCharacteristicTypeMotionDetected) { bits.append(m != 0 ? "Motion" : "No Motion") }
            if let o = num(a, HMCharacteristicTypeOccupancyDetected) { bits.append(o != 0 ? "Occupied" : "Empty") }
            if let t = num(a, HMCharacteristicTypeCurrentTemperature) { d.temperature = t; bits.append(temperatureText(t)) }
            if let h = num(a, HMCharacteristicTypeCurrentRelativeHumidity) { bits.append("\(Int(h))% Humidity") }
            d.status = bits.isEmpty ? "Sensor" : bits.joined(separator: " · ")
        }
        // A change that didn't go through, said for a few seconds where the accessory is.
        if let f = failed[d.id] {
            if f.until > Date() { d.status = f.message; d.alert = true } else { failed[d.id] = nil }
        }
        return d
    }

    private func send(_ d: HomeDevice, _ command: DeviceCommand) {
        let id = d.id
        guard homesRead, !holding else {
            // Asked in the first moments after opening, before Apple Home has read its homes (the tiles are from last
            // time): kept, and carried out as soon as it has. It used to be dropped without a word.
            if early.count < 40 { early.append((Date(), { [weak self] in self?.send(d, command) })) }
            return
        }
        guard let a = others[id] else {
            // Gone from Apple Home since the list was made: look again.
            loadSoon()
            return
        }
        // On or off: the switch's own power, else "Active" (fans, purifiers).
        let usesPower = characteristic(a, HMCharacteristicTypePowerState) != nil
        let power = usesPower ? HMCharacteristicTypePowerState : HMCharacteristicTypeActive
        // Auto holds between two temperatures; heat and cool hold one.
        let auto = Int(num(a, HMCharacteristicTypeTargetHeatingCooling) ?? 0) == 3
        var steps: [(String, Any)] = []
        switch command {
        case .power(let on):
            if usesPower { steps = [(power, on)] } else { steps = [(power, on ? 1 : 0)] }
        case .lock(let lock): steps = [(HMCharacteristicTypeTargetLockMechanismState, lock ? 1 : 0)]
        case .door(let open): steps = [(HMCharacteristicTypeTargetDoorState, open ? 0 : 1)]
        case .position(let p): steps = [(HMCharacteristicTypeTargetPosition, max(0, min(100, p)))]
        case .target(let t): steps = [(HMCharacteristicTypeTargetTemperature, t)]
        case .speed(let v):
            if v <= 0 {
                // Speed 0 is off (some fans refuse a speed of 0 while on).
                if usesPower { steps = [(power, false)] } else { steps = [(power, 0)] }
            } else {
                if usesPower { steps.append((power, true)) } else { steps.append((power, 1)) }
                steps.append((HMCharacteristicTypeRotationSpeed, Double(min(100, v))))
            }
        case .swing(let on): steps = [(HMCharacteristicTypeSwingMode, on ? 1 : 0)]
        case .thermostatMode(let m):
            // Never a guess: an unknown mode isn't sent (it would otherwise turn the heating off).
            guard let v = ["off": 0, "heat": 1, "cool": 2, "auto": 3][m] else { return }
            steps = [(HMCharacteristicTypeTargetHeatingCooling, v)]
        case .heatTo(let t):
            let threshold = auto && characteristic(a, HMCharacteristicTypeHeatingThreshold) != nil
            steps = [(threshold ? HMCharacteristicTypeHeatingThreshold : HMCharacteristicTypeTargetTemperature, t)]
        case .coolTo(let t):
            let threshold = auto && characteristic(a, HMCharacteristicTypeCoolingThreshold) != nil
            steps = [(threshold ? HMCharacteristicTypeCoolingThreshold : HMCharacteristicTypeTargetTemperature, t)]
        case .machine: return
        }
        // Only what this accessory can take; anything else is said on its tile rather than quietly dropped.
        let plan = steps.filter { characteristic(a, $0.0) != nil }
        guard !plan.isEmpty else {
            failed[id] = (message: "Can’t Change That", until: Date().addingTimeInterval(8))
            publishSoon()
            return
        }
        guard a.isReachable else {
            failed[id] = (message: "Not Responding", until: Date().addingTimeInterval(8))
            publishSoon()
            return
        }
        // Shown straight away; the accessory's answer then confirms it (or puts back what it really is).
        writes += 1
        let stamp = writes
        var shown = showing[id] ?? [:]
        for step in plan {
            guard let c = characteristic(a, step.0), let v = Self.number(step.1) else { continue }
            shown[step.0] = (value: aligned(c, v), stamp: stamp)
        }
        showing[id] = shown
        failed[id] = nil
        publish()
        let before = chains[id]
        chains[id] = Task {
            _ = await before?.value
            // One after another, each one awaited, so a failure (a jammed lock, no answer) is said.
            var failure: Error?
            for step in plan {
                // Replaced by a newer change to the same setting while it waited its turn (the thermostat's + tapped
                // five times): only the newest is sent, so the last tap isn't kept waiting behind the first four.
                if let now = self.showing[id]?[step.0]?.stamp, now != stamp { continue }
                guard let acc = self.others[id], let c = self.characteristic(acc, step.0) else { continue }
                // Temperatures and levels go in within the accessory's range and steps (HomeKit refuses others).
                let v: Any = (step.1 as? Double).map { self.aligned(c, $0) } ?? step.1
                if let e = await self.write(c, v) { failure = e; break }
            }
            // The accessory has answered: from now on its own value shows (unless a newer change is on its way).
            for step in plan where self.showing[id]?[step.0]?.stamp == stamp {
                self.showing[id]?[step.0] = nil
            }
            if let failure {
                let verb: String
                switch command {
                case .lock(let lock): verb = lock ? "Couldn’t Lock" : "Couldn’t Unlock"
                default: verb = "Didn’t Respond"
                }
                self.failed[id] = (message: verb, until: Date().addingTimeInterval(8))
            } else {
                self.failed[id] = nil
            }
            self.publishSoon()
            // The message clears itself once its time is up (apart from this, so the next change needn't wait for it).
            if failure != nil {
                Task {
                    try? await Task.sleep(nanoseconds: 8_500_000_000)
                    self.publishSoon()
                }
            }
        }
    }

    /// [v] clamped to the characteristic's range and rounded to its step.
    private func aligned(_ c: HMCharacteristic, _ v: Double) -> Double {
        var x = v
        if let lo = c.metadata?.minimumValue?.doubleValue { x = max(lo, x) }
        if let hi = c.metadata?.maximumValue?.doubleValue { x = min(hi, x) }
        if let step = c.metadata?.stepValue?.doubleValue, step > 0 {
            let base = c.metadata?.minimumValue?.doubleValue ?? 0
            x = base + ((x - base) / step).rounded() * step
        }
        return x
    }

    /// A writable characteristic of that type, in any of the accessory's services.
    private func characteristic(_ a: HMAccessory, _ type: String) -> HMCharacteristic? {
        for s in a.services {
            if let c = s.characteristics.first(where: { $0.characteristicType == type && $0.properties.contains(HMCharacteristicPropertyWritable) }) {
                return c
            }
        }
        return nil
    }

    // MARK: Control

    private func send(_ light: GoveeLight, _ command: LightCommand) {
        let id = light.id, name = light.name
        guard homesRead, !holding else {
            if early.count < 40 { early.append((Date(), { [weak self] in self?.send(light, command) })) }
            return
        }
        // Its turn comes after the change before it; one a newer change of the same kind has replaced by then (a
        // level dragged, colours tried one after another) isn't sent.
        let kind: String
        switch command {
        case .power: kind = "power"
        case .brightness: kind = "level"
        case .color, .kelvin: kind = "colour"
        }
        writes += 1
        let stamp = writes
        newest[id + " " + kind] = stamp
        let before = chains[id]
        chains[id] = Task {
            _ = await before?.value
            guard self.newest[id + " " + kind] == stamp else { return }
            guard let a = self.accessories[id], let s = self.bulb(a) else {
                SmartHome.shared.homeControlFailed(id, "\(name) isn’t in Apple Home any more.")
                self.publish()
                return
            }
            guard a.isReachable else {
                SmartHome.shared.homeControlFailed(id, "\(name) isn’t responding. Check it’s switched on at the wall.")
                self.publish()
                return
            }
            let isOn = (self.value(s, HMCharacteristicTypePowerState) as? NSNumber)?.boolValue == true
            var steps: [(String, Any)] = []
            func powerOn() { if !isOn { steps.append((HMCharacteristicTypePowerState, true)) } }
            switch command {
            case .power(let on):
                steps.append((HMCharacteristicTypePowerState, on))
            case .brightness(let v):
                powerOn()
                steps.append((HMCharacteristicTypeBrightness, max(1, min(100, v))))
            case .color(let c):
                var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0
                UIColor(red: CGFloat(max(0, min(255, c.r))) / 255, green: CGFloat(max(0, min(255, c.g))) / 255,
                        blue: CGFloat(max(0, min(255, c.b))) / 255, alpha: 1)
                    .getHue(&h, saturation: &sat, brightness: &b, alpha: nil)
                powerOn()
                steps.append((HMCharacteristicTypeHue, Double(h * 360)))
                steps.append((HMCharacteristicTypeSaturation, Double(sat * 100)))
            case .kelvin(let k):
                powerOn()
                if let c = s.characteristics.first(where: { $0.characteristicType == HMCharacteristicTypeColorTemperature }) {
                    var mired = 1_000_000 / Double(max(1000, k))
                    if let lo = c.metadata?.minimumValue?.doubleValue, let hi = c.metadata?.maximumValue?.doubleValue, hi >= lo {
                        mired = max(lo, min(hi, mired))
                    }
                    steps.append((HMCharacteristicTypeColorTemperature, Int(mired.rounded())))
                } else {
                    // No white temperatures: plain white.
                    steps.append((HMCharacteristicTypeSaturation, 0.0))
                }
            }
            // A colour asked of a light that only has whites used to be skipped and called done: it's said. (A level
            // or a white asked of a light without one still switches it on, as scenes count on.)
            if case .color = command, !s.characteristics.contains(where: { $0.characteristicType == HMCharacteristicTypeHue }) {
                SmartHome.shared.homeControlFailed(id, "\(name) can’t be changed that way.")
                self.publish()
                return
            }
            // One after another, each awaited, so a write that fails is said rather than lost.
            var failure: Error?
            for step in steps {
                guard let acc = self.accessories[id], let svc = self.bulb(acc),
                      let c = svc.characteristics.first(where: { $0.characteristicType == step.0 }) else { continue }
                if let e = await self.write(c, step.1) { failure = e; break }
            }
            if let failure {
                SmartHome.shared.homeControlFailed(id, "\(name) didn’t change: \(failure.localizedDescription)")
            } else {
                SmartHome.shared.homeControlSucceeded()
                if case .kelvin = command { self.whiteMode[id] = true }
                if case .color = command { self.whiteMode[id] = false }
            }
            self.publishSoon()
        }
    }

    /// Writes one value and waits for the accessory's answer: nil when it took it, else what went wrong.
    private func write(_ c: HMCharacteristic, _ v: Any) async -> Error? {
        await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            let answer = WriteAnswer(cont)
            c.writeValue(v) { @Sendable error in answer.give(error) }
            // Apple Home gives up by itself after a while. Should it ever not answer at all, this change is called
            // failed after half a minute, so the changes waiting behind it for the same accessory still go.
            Task {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                answer.give(NSError(domain: "WoodruffHome", code: 1, userInfo: [NSLocalizedDescriptionKey: "It didn’t answer."]))
            }
        }
    }

    // MARK: Helpers

    private func bulb(_ a: HMAccessory) -> HMService? { a.services.first { $0.serviceType == HMServiceTypeLightbulb } }
    private func id(_ a: HMAccessory) -> String { "home:" + a.uniqueIdentifier.uuidString }
    private func value(_ s: HMService, _ type: String) -> Any? {
        s.characteristics.first { $0.characteristicType == type }?.value
    }
}

/// The answer to one write, given once: by the accessory, or by the limit on waiting for it.
private final class WriteAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Error?, Never>?
    init(_ cont: CheckedContinuation<Error?, Never>) { self.cont = cont }
    func give(_ error: Error?) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: error)
    }
}
