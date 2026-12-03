import SwiftUI

#if !os(tvOS)
/// Watch's paintbrush (the Drive library): looks every title over again (`DriveLibrary.cleanUp`) — a poster where one
/// is missing, the right film or show where it was matched to the wrong one, and TMDB's own name where the file's is
/// cut short or written differently — then says what it did. The Apple TVs run the same check on their own.
struct WatchCleanupButton: View {
    @State private var summary: String?
    private var library: DriveLibrary { .shared }

    var body: some View {
        Button {
            guard !library.cleaning else { return }
            if TMDB.key == nil {
                summary = "Add a TMDB key in Settings → Watch first: posters and names come from TMDB."
                return
            }
            Task { summary = Self.say(await library.cleanUp()) }
        } label: {
            if library.cleaning {
                ProgressView(value: Double(library.cleanupDone), total: Double(max(1, library.cleanupTotal)))
                    .progressViewStyle(.circular)
                    .controlSize(.small)
            } else {
                Label("Clean Up", systemImage: "paintbrush.pointed")
            }
        }
        .help(library.cleaning ? "Cleaning up… \(library.cleanupDone) of \(library.cleanupTotal)" : "Clean Up: fix missing posters and mislabeled titles")
        .accessibilityLabel("Clean Up")
        .alert("Clean Up", isPresented: Binding(get: { summary != nil }, set: { if !$0 { summary = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(summary ?? "")
        }
    }

    static func say(_ r: DriveLibrary.CleanupResult) -> String {
        guard r.checked > 0 else { return "Nothing to check yet: the library is still being read from Google Drive." }
        let titles = "\(r.checked) \(r.checked == 1 ? "title" : "titles")"
        if r.changed == 0 { return "Checked \(titles). Every poster and name is right." }
        var parts: [String] = []
        if r.art > 0 { parts.append("\(r.art) \(r.art == 1 ? "poster" : "posters") added") }
        if r.fixed > 0 { parts.append("\(r.fixed) matched to the right \(r.fixed == 1 ? "film or show" : "films and shows")") }
        if r.labels > 0 { parts.append("\(r.labels) \(r.labels == 1 ? "name" : "names") fixed") }
        return "Checked \(titles): " + parts.joined(separator: ", ") + ". The Apple TVs and iPhones fix the same titles on their own."
    }
}
#endif
