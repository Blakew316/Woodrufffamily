import SwiftUI
import UIKit
import UserNotifications

/// A stand-in for a camera alert on an iPhone, for the banner check (`BannerCheck`): one alert with a picture (red),
/// and for most scenarios the same alert again a moment later under the same id with another picture (blue), as the
/// Mac Studio's update of an alert with a better picture arrives. What the second one is (quiet, as the family's
/// updates were; or as loud as the first, without a sound) is the scenario's last word. The test watches what the
/// iPhone's screen does with the alert and its picture.
///
/// Scenarios (`-bannerScenario`): "fg-alone" first, the app open and one alert with nothing after it: when that
/// alert's red picture isn't on its banner, this simulator doesn't put a picture on a banner at all, and no other
/// scenario says anything about a picture being taken away. Then "bg-alone", "bg-passive", "bg-silent" with the app
/// closed to the Home screen; "lock-passive", "lock-silent" with the iPhone locked; "fg-list", "fg-banner" with the
/// app open, where the app itself says how each is shown, as Woodruff does.
@main
struct BannerHostApp: App {
    @UIApplicationDelegateAdaptor(BannerHostDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color(red: 0, green: 0.25, blue: 0.1).ignoresSafeArea()
                Text(UserDefaults.standard.string(forKey: "bannerScenario") ?? "Alert banner check")
                    .font(.largeTitle).foregroundStyle(.white)
            }
        }
    }
}

final class BannerHostDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private var scenario = ""
    /// Seconds between the alert and its update.
    private var gap = 1.5
    private var began = false
    private var hold = UIBackgroundTaskIdentifier.invalid
    /// The two pictures, written while the app is in front (a red one for the alert, a blue one for its update).
    private var red: URL?
    private var blue: URL?

    /// What the app did and when, by the clock, kept in its Documents folder: GitHub prints it after the check, so an
    /// alert that was never sent, one sent without its picture and one sent but not shown can be told apart. (The
    /// first runs hid every failure, and their pictures of the screen were read as if the alerts had gone out whole.)
    private func note(_ line: String) {
        let text = String(format: "%.2f", Date().timeIntervalSince1970) + " " + scenario + ": " + line + "\n"
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let data = text.data(using: .utf8) else { return }
        let file = folder.appendingPathComponent("banner-log.txt")
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let d = UserDefaults.standard
        scenario = d.string(forKey: "bannerScenario") ?? ""
        if d.object(forKey: "bannerGap") != nil { gap = d.double(forKey: "bannerGap") }
        red = Self.picture(.red, named: "red")
        blue = Self.picture(.blue, named: "blue")
        note("opened; the pictures: red \(red == nil ? "not written" : "written"), blue \(blue == nil ? "not written" : "written")")
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.removeAllDeliveredNotifications()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { self.allowed(granted) }
        }
        return true
    }

    /// A plain square of [color], kept in the app's Caches folder. Nil when it couldn't be written.
    private static func picture(_ color: UIColor, named name: String) -> URL? {
        let size = CGSize(width: 600, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.9)
        guard let data, let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let file = folder.appendingPathComponent(name + ".jpg")
        return (try? data.write(to: file)) != nil ? file : nil
    }

    private func allowed(_ granted: Bool) {
        note("alerts \(granted ? "allowed" : "NOT allowed")")
        guard granted, !scenario.isEmpty else { return }
        if scenario.hasPrefix("fg") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.run() }
            return
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            self.run()
        }
        // (The test pressed Home before the answer came.)
        if UIApplication.shared.applicationState == .background { run() }
    }

    private func run() {
        guard !began else { return }
        began = true
        // Kept running while it's closed, for the seconds this takes.
        hold = UIApplication.shared.beginBackgroundTask(withName: "banner check") { [weak self] in
            guard let self else { return }
            UIApplication.shared.endBackgroundTask(self.hold)
            self.hold = .invalid
        }
        note("set going, the app \(UIApplication.shared.applicationState == .background ? "closed" : "in front"); "
             + "kept running while closed: \(hold == .invalid ? "NO" : "yes")")
        let second = !scenario.hasSuffix("alone")
        let quiet = scenario.hasSuffix("passive") || scenario.hasSuffix("list")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            self.post("ALERTONE", picture: self.red, sound: true, level: .active)
            guard second else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + self.gap) {
                self.post("ALERTTWO", picture: self.blue, sound: false, level: quiet ? .passive : .active)
            }
        }
    }

    /// The same id each time, as an alert and its update have: the second takes the first one's place. Whether its
    /// picture went with it is said in the alert's own second line, where the pictures of the screen show it, and in
    /// the app's notes; so is whether iOS took the alert at all.
    private func post(_ title: String, picture: URL?, sound: Bool, level: UNNotificationInterruptionLevel) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.sound = sound ? .default : nil
        c.interruptionLevel = level
        var pictured = "no picture file"
        if let picture {
            // A copy: iOS takes the attached file away.
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            do {
                try FileManager.default.copyItem(at: picture, to: copy)
                c.attachments = [try UNNotificationAttachment(identifier: "media", url: copy, options: nil)]
                pictured = "pic ok"
            } catch {
                pictured = "pic failed: \(error.localizedDescription)"
            }
        }
        c.body = scenario + ", " + pictured
        note("\(title) handed to iOS, \(pictured)")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nest-check", content: c, trigger: nil)) { error in
            DispatchQueue.main.async {
                self.note("\(title): iOS \(error.map { "REFUSED it: \($0.localizedDescription)" } ?? "took it")")
            }
        }
    }

    /// With the app open, as Woodruff answers (`NotificationHandler`): a quiet update into the list only, anything
    /// else as a banner.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let update = notification.request.content.interruptionLevel == .passive
        note("\(notification.request.content.title) arrived with the app open: shown \(update ? "in the list only" : "as a banner"), "
             + "\(notification.request.content.attachments.count) picture(s) on it")
        completionHandler(update ? [.list] : [.banner, .list, .sound])
    }
}
