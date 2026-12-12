import SwiftUI
import UIKit
import UserNotifications

/// A stand-in for a camera alert on an iPhone, for the banner check (`BannerCheck`): one alert with a picture (red),
/// and for most scenarios the same alert again a moment later under the same id with another picture (blue), as the
/// Mac Studio's update of an alert with a better picture arrives. What the second one is (quiet, as the family's
/// updates were; or as loud as the first, without a sound) is the scenario's last word. The test watches what the
/// iPhone's screen does with the alert and its picture.
///
/// Scenarios (`-bannerScenario`): "bg-alone", "bg-passive", "bg-silent" with the app closed to the Home screen;
/// "lock-passive", "lock-silent" with the iPhone locked; "fg-list", "fg-banner" with the app open, where the app
/// itself says how each is shown, as Woodruff does.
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
    /// The two pictures, made while the app is in front.
    private var red: Data?
    private var blue: Data?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let d = UserDefaults.standard
        scenario = d.string(forKey: "bannerScenario") ?? ""
        if d.object(forKey: "bannerGap") != nil { gap = d.double(forKey: "bannerGap") }
        red = Self.picture(.red)
        blue = Self.picture(.blue)
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.removeAllDeliveredNotifications()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { self.allowed(granted) }
        }
        return true
    }

    private static func picture(_ color: UIColor) -> Data? {
        let size = CGSize(width: 600, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.9)
    }

    private func allowed(_ granted: Bool) {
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

    /// The same id each time, as an alert and its update have: the second takes the first one's place.
    private func post(_ title: String, picture: Data?, sound: Bool, level: UNNotificationInterruptionLevel) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = "Camera " + scenario
        c.sound = sound ? .default : nil
        c.interruptionLevel = level
        if let picture {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            if (try? picture.write(to: file)) != nil, let a = try? UNNotificationAttachment(identifier: "media", url: file, options: nil) {
                c.attachments = [a]
            }
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nest-check", content: c, trigger: nil))
    }

    /// With the app open, as Woodruff answers (`NotificationHandler`): a quiet update into the list only, anything
    /// else as a banner.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let update = notification.request.content.interruptionLevel == .passive
        completionHandler(update ? [.list] : [.banner, .list, .sound])
    }
}
