import SwiftUI
import UIKit
import UserNotifications

/// A stand-in for a camera alert on an iPhone, for the banner check (`BannerCheck`): one alert, and for most scenarios
/// the same alert again a moment later under the same id, as the Mac Studio's update of an alert with a better picture
/// arrives. What the second one is (quiet, as the family's updates were; or as loud as the first, without a sound)
/// is the scenario's last word. The test watches what the iPhone's screen does with the banner.
///
/// Scenarios (`-bannerScenario`): "bg-alone", "bg-passive", "bg-silent" with the app closed to the Home screen;
/// "fg-list", "fg-banner" with it open, where the app itself says how each is shown, as Woodruff does.
@main
struct BannerHostApp: App {
    @UIApplicationDelegateAdaptor(BannerHostDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { Text("Alert banner check") }
    }
}

final class BannerHostDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private var scenario = ""
    /// Seconds between the alert and its update.
    private var gap = 1.5
    private var began = false
    private var hold = UIBackgroundTaskIdentifier.invalid

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let d = UserDefaults.standard
        scenario = d.string(forKey: "bannerScenario") ?? ""
        if d.object(forKey: "bannerGap") != nil { gap = d.double(forKey: "bannerGap") }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.removeAllDeliveredNotifications()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { self.allowed(granted) }
        }
        return true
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.post("ALERTONE", sound: true, level: .active)
            guard second else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + self.gap) {
                self.post("ALERTTWO", sound: false, level: quiet ? .passive : .active)
            }
        }
    }

    /// The same id each time, as an alert and its update have: the second takes the first one's place.
    private func post(_ title: String, sound: Bool, level: UNNotificationInterruptionLevel) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = "Camera " + scenario
        c.sound = sound ? .default : nil
        c.interruptionLevel = level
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
