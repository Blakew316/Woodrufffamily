import SwiftUI
import WoodruffKit

/// First run: join the family with its code (the TVs and settings come from the family's other devices), or else pair
/// with a TV (its link, or one found on the network and its key). No QR code to scan here: the family code is the way
/// in, and the TV's QR code is under Settings → TVs → Pair Another TV once the app is open.
struct WelcomeView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Image("Emblem").resizable().frame(width: 108, height: 108)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .shadow(color: Color.accentColor.opacity(0.55), radius: 30)
                        .padding(.top, 48)
                    Text("Woodruff Family").font(.largeTitle.bold())
                    Text("Every TV in the house, in one place: the remote, what’s playing, Family Memories, messages, health and updates.")
                        .font(.body).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        .frame(maxWidth: 440)
                        .padding(.bottom, 10)
                    FamilyCodePanel().frame(maxWidth: 520)
                    Text("No other iPhone or Mac in the family yet? Pair a TV instead.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: 520, alignment: .leading)
                        .padding(.top, 6)
                    PairPanel(scan: false).frame(maxWidth: 520)
                }
                .padding(20)
            }
            .background {
                LinearGradient(colors: [Color.accentColor.opacity(0.35), .clear], startPoint: .top, endPoint: .center).ignoresSafeArea()
            }
        }
    }
}

/// A device new to the family: the family code from another of its iPhones or Macs (Settings → General → Sync Across
/// Devices) brings the family's TVs and settings, handed over across the Wi‑Fi by whichever of them is open (the Mac
/// always is) within seconds of the code going in. Nothing to scan: a new iPhone was only ever offered a TV's QR code
/// here, and the family code was in Settings, which this screen hides until a TV is paired.
struct FamilyCodePanel: View {
    private let sync = SettingsSync.shared
    @State private var codeText = ""
    @State private var codeError: String?
    /// When the code went in: the TVs are on their way from the family's other devices.
    @State private var joinedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Join Your Family").font(.headline)
            Text("Type the family code from another iPhone (Settings → General → Sync Across Devices) or the Mac (Settings → Sync Across Devices): choose Show Code. This device then gets the family’s TVs and settings.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField("Family Code", text: $codeText)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    #if !os(tvOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                    #if os(iOS) || os(tvOS)
                    .textInputAutocapitalization(.characters)
                    #endif
                    .onSubmit(join)
                Button("Join", action: join)
                    .disabled(codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            #if os(iOS)
            PasteButton(payloadType: String.self) { s in if let first = s.first { codeText = first; join() } }
                .labelStyle(.titleAndIcon)
            #endif
            if let codeError { Text(codeError).font(.footnote).foregroundStyle(Palette.attention) }
            if let joinedAt {
                TimelineView(.periodic(from: joinedAt, by: 1)) { context in
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(context.date.timeIntervalSince(joinedAt) < 20
                             ? "Getting the TVs from your family’s other devices…"
                             : "Still waiting. Check the code, and that Woodruff is open on another iPhone or the Mac, on this Wi‑Fi.")
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .glass(RoundedRectangle(cornerRadius: 28, style: .continuous), interactive: false)
    }

    private func join() {
        let typed = codeText
        guard !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        codeError = sync.enter(code: typed)
        if codeError == nil { codeText = ""; joinedAt = Date() }
    }
}

/// Pair with a TV: scan (iPhone), paste its link, or pick one found on the network and type its key.
struct PairPanel: View {
    /// The TV's QR code offered (iPhone, under Settings → TVs). Not on the first screen, where the family code is
    /// asked for: a big Scan button there was still the QR code the family code replaced.
    private let scan: Bool
    init(scan: Bool = true) { self.scan = scan }

    @Environment(Fleet.self) private var fleet
    @StateObject private var discovery = TVDiscovery()
    @State private var link = ""
    @State private var scanning = false
    @State private var busy = false
    @State private var picked: DiscoveredTV?
    @State private var key = ""
    /// Why the last link or code didn't pair (shown here, under the field).
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(scan
                 ? "On any TV, open Woodruff → Settings → Phone connection. It shows a QR code and a link. Pairing one TV is enough: every TV linked to it shows up too."
                 : "On any TV, open Woodruff → Settings → Phone connection and paste its link here, or choose the TV below and type its key. Pairing one TV is enough: every TV linked to it shows up too.")
                .font(.callout).foregroundStyle(.secondary)

            #if os(iOS)
            if scan {
                Button { scanning = true } label: {
                    Text("Scan the TV’s QR Code").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent).controlSize(.large)
            }
            #endif

            HStack {
                TextField("http://192.168.1.20:8090/?k=…", text: $link)
                    #if !os(tvOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                    .autocorrectionDisabled()
                    #if os(iOS) || os(tvOS)
                    .textInputAutocapitalization(.never).keyboardType(.URL)
                    #endif
                    .onSubmit { pair(link) }
                Button("Pair") {
                    guard !busy else { return }
                    pair(link)
                }
                    // (Apple TV, here and on the TVs below: a press while one is pairing is ignored instead, as a
                    // button that's turned off loses the focus, which jumped away from it.)
                    #if os(tvOS)
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    #else
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                    #endif
            }
            #if os(iOS)
            PasteButton(payloadType: String.self) { s in if let first = s.first { link = first; pair(first) } }
                .labelStyle(.titleAndIcon)
            #endif
            if let note { Text(note).font(.footnote).foregroundStyle(Palette.attention) }

            Divider()
            HStack {
                Text("TVs on this network").font(.headline)
                Spacer()
                if discovery.browsing { ProgressView().controlSize(.small) }
            }
            if discovery.found.isEmpty {
                Text("Looking for Woodruff TVs… (the TV must be on, with Woodruff's phone connection started)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(discovery.found) { tv in
                // Paired here already: nothing to do. Linked through another TV (or only heard on the Wi‑Fi): pairing
                // it directly too keeps it reachable when that TV is off.
                let paired = fleet.hub(tv.id) != nil
                let linked = !paired && fleet.tvs.contains { $0.id == tv.id && !$0.isUnpaired }
                Button {
                    guard !busy else { return }
                    picked = tv
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(tv.name).font(.body)
                            Text("\(tv.host):\(tv.port)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if paired { Text("Paired").font(.subheadline).foregroundStyle(.secondary) }
                        else {
                            if linked { Text("Linked").font(.subheadline).foregroundStyle(.secondary) }
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(tvOS)
                .disabled(paired)
                #else
                .disabled(paired || busy)
                #endif
            }
            if busy { ProgressView("Pairing…") }
        }
        .padding(20)
        .glass(RoundedRectangle(cornerRadius: 28, style: .continuous), interactive: false)
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScannerView { code in scanning = false; pair(code) }
                    .ignoresSafeArea()
                    .navigationTitle("Scan the TV's Code")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
            }
        }
        #endif
        .alert("Pair with \(picked?.name ?? "TV")", isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } })) {
            TextField("Pairing key", text: $key)
            Button("Pair") {
                let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
                key = ""
                guard let p = picked else { return }
                guard let base = p.base else {
                    note = "\(p.name) didn’t give an address to pair with. " + (scan ? "Scan its QR code instead." : "Paste its link instead.")
                    return
                }
                // A whole link pasted in works too.
                if let c = TVConnection.parse(k) { connect(c) } else { connect(TVConnection(base: base, key: k)) }
            }
            .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { key = "" }
        } message: {
            Text(scan ? "Type the key after “k=” in the link on the TV's Phone screen, or scan its QR code instead."
                      : "Type the key after “k=” in the link on the TV's Phone screen.")
        }
    }

    private func pair(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // An Apple TV's join code (its first screen): it's given the family's code, as when the iPhone's own camera
        // opens it. Read here, it was turned away as "not a TV link".
        if let u = URL(string: trimmed), u.scheme == "woodruff", u.host == "join" {
            link = ""
            note = nil
            Task { await JoinTV.send(u, fleet: fleet) }
            return
        }
        guard let c = TVConnection.parse(text) else {
            note = scan ? "That isn’t a TV link. Use the link or QR code from the TV’s Phone screen; it ends in ?k=…"
                        : "That isn’t a TV link. Use the link from the TV’s Phone screen; it ends in ?k=…"
            return
        }
        connect(c)
    }

    private func connect(_ c: TVConnection) {
        guard !busy else { return }
        busy = true
        note = nil
        Task {
            do {
                let hub = try await fleet.pair(c)
                link = ""
                let count = fleet.tvs.filter { !$0.isUnpaired }.count
                fleet.say("Paired with \(hub.name)", count > 1 ? "\(count) TVs are connected." : "Link more TVs on the TV (Settings → TVs → Add another TV), or pair them here.")
            } catch { note = error.localizedDescription }
            busy = false
        }
    }
}
