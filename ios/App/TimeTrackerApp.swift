import BackgroundTasks
import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The shield's "Override…" notification, tapped: open the Block tab.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.content.userInfo["tt"] as? String == "override" {
            TTBlockGroup.defaults.set(true, forKey: "openOverride")
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Runs on every launch, including iOS relaunching the app in the
        // background for a location event: monitoring must be restarted.
        TTSensors.shared.start()
        // Heart rate from WHOOP's broadcast (or any BLE strap), once turned on in Setup.
        TTHeart.shared.start()
        // Lock and unlock, as the app sees them, with no shortcut running.
        LockState.watch()
        // The background upload session must exist at launch so iOS can report
        // uploads it finished while the app wasn't running; then send what's waiting.
        TTUploader.shared.activate()
        Task { await TTLog.shared.flush() }
        // Blocking: catch up on schedule edges and check the relay inbox, on
        // every launch (location relaunches too) and on background refreshes.
        UNUserNotificationCenter.current().delegate = self
        BGTaskScheduler.shared.register(forTaskWithIdentifier: TTBlockEngine.refreshTask, using: nil) { task in
            TTBlockEngine.scheduleRefresh()
            Task { @MainActor in
                TTBlockEngine.shared.wake()
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                task.setTaskCompleted(success: true)
            }
        }
        TTBlockEngine.kick()
        TTBlockEngine.scheduleRefresh()
        return true
    }

    /// iOS relaunched the app because background uploads finished.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == TTUploader.identifier else { return completionHandler() }
        TTUploader.shared.backgroundCompletion = completionHandler
        TTUploader.shared.activate()
    }
}

@main
struct TimeTrackerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @State private var tab = "status"
    /// The day the Day tab shows; Trends can set it.
    @State private var day = TTArchive.dayKey(Date())

    init() {
        // Must run once while unlocked so the lock probe has its canary file.
        ProtectedCanary.ensure()
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                StatusView().tabItem { Label("Status", systemImage: "checkmark.circle") }.tag("status")
                FusedDayView(day: $day).tabItem { Label("Day", systemImage: "calendar.day.timeline.left") }.tag("day")
                TrendsView(open: { day = $0; tab = "day" })
                    .tabItem { Label("Trends", systemImage: "chart.bar.xaxis") }.tag("trends")
                BlockView().tabItem { Label("Block", systemImage: "hand.raised") }.tag("block")
            }
        }
        .onChange(of: phase) { _, now in
            if now == .background { TTHeart.shared.flush() }
            if now == .active {
                TTBlockEngine.shared.wake()
                if TTBlockGroup.defaults.bool(forKey: "openOverride") {
                    TTBlockGroup.defaults.set(false, forKey: "openOverride")
                    tab = "block"
                }
                TTSensors.shared.catchUpMotion()
                TTHeart.shared.retry()
                Task { await TTLog.shared.flush() }
            }
        }
    }
}
