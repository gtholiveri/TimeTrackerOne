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
    @State private var tab = "day"

    init() {
        // Must run once while unlocked so the lock probe has its canary file.
        ProtectedCanary.ensure()
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                FusedDayView().tabItem { Label("Day", systemImage: "calendar.day.timeline.left") }.tag("day")
                NavigationStack { TimelineView() }.tabItem { Label("Timeline", systemImage: "list.bullet.rectangle") }.tag("timeline")
                NavigationStack { MapDayView() }.tabItem { Label("Map", systemImage: "map") }.tag("map")
                BlockView().tabItem { Label("Block", systemImage: "hand.raised") }.tag("block")
                WhoopView().tabItem { Label("WHOOP", systemImage: "heart.text.square") }.tag("whoop")
                DataView().tabItem { Label("Data", systemImage: "chart.bar.doc.horizontal") }.tag("data")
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
                Task { await TTLog.shared.flush() }
            }
        }
    }
}

struct StatusView: View {
    @State private var relay = TTSettings.relayURL
    @State private var device = TTSettings.deviceName
    @State private var pending = 0
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("Relay") {
                    TextField("https://<relay>/tt/ingest?key=…", text: $relay, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                        .onChange(of: relay) { _, v in TTSettings.relayURL = v }
                    TextField("Device name", text: $device)
                        .onChange(of: device) { _, v in TTSettings.deviceName = v }
                    Text("Set once. Everything (uploads, this app's viewer, agents) uses the same key in this URL.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    WatchStatusRows()
                    LabeledContent("Extra copies told to stop", value: "\(TTWatchGuard.stopsSent)")
                } header: {
                    Text("TT Watch")
                } footer: {
                    Text("Optional. The open/close automations are only Get Current App, then Log App Opened (or Closed). They never start TT Watch: an automation that runs it fails with \"took too long to run\". Delete any If / Run Shortcut steps left in them.")
                }
                Section("This phone's copy") {
                    LabeledContent("Days kept", value: "\(TTArchive.days().count)")
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(TTArchive.size()), countStyle: .file))
                    NavigationLink("Raw lines") { RawLinesView() }
                    NavigationLink("Motion") { MotionView() }
                }
                Section("Uploads") {
                    LabeledContent("Waiting to upload", value: "\(pending) lines")
                    LabeledContent("Last upload", value: TTSettings.lastUploadOK.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "never")
                    if !TTSettings.lastError.isEmpty {
                        Text(TTSettings.lastError).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Upload now") {
                        Task { await TTLog.shared.flush(); await refresh() }
                    }
                }
                Section("Location and movement") {
                    LabeledContent("Location", value: TTSensors.shared.locationStatus)
                    LabeledContent("Motion & Fitness", value: TTSensors.shared.motionStatus)
                    Button("Allow location and motion") {
                        TTSensors.shared.requestPermissions()
                    }
                    Text("Choose \"Allow While Using App\", then \"Change to Always Allow\" when iOS asks again. Always is what lets TimeTracker record your GPS track, places and movement while it's closed.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    HeartStatusRows()
                } header: {
                    Text("Heart rate")
                } footer: {
                    Text("Turn on Heart Rate Broadcast in the WHOOP app (Device settings), then tap Connect. Every beat's bpm and RR interval is kept on the phone and uploaded like everything else. It reconnects by itself; only force-quitting TimeTracker stops it.")
                }
                Section("Safari") {
                    Text("Settings → Apps → Safari → Extensions → TT Safari → on, All Websites: Allow. The relay and key are built in, so there is nothing to type.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Lock canary (test T12): \(ProtectedCanary.readable() ? "ready" : "missing")")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Setup")
            .id(tick)
            .task { await refresh() }
            .refreshable { await TTLog.shared.flush(); await refresh() }
        }
    }

    private func refresh() async {
        pending = await TTLog.shared.pendingCount()
        tick += 1
    }
}

struct HeartStatusRows: View {
    @State private var tick = 0
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        let h = TTHeart.shared
        Group {
            LabeledContent("Status", value: h.enabled ? h.state : "Off")
            if let bpm = h.lastBPM, let at = h.lastSample {
                LabeledContent("Last", value: "\(bpm) bpm, \(TTTime.ago(at))")
            }
            Button(h.enabled ? "Look for sensor again" : "Connect heart rate") {
                if h.enabled { h.forgetSensor() } else { h.enable() }
            }
        }
        .id(tick)
        .onReceive(timer) { _ in tick += 1 }
    }
}
