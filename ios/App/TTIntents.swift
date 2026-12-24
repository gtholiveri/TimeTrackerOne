// Shortcuts actions. They replace the shortcuts' own uploads: each one records its lines in the
// app's queue (TTLog) and tries an upload, and none of them ever fails, so an
// automation never shows an error banner, online or off.
//
// The Cherri shortcuts call them with rawAction (shortcuts/tt-actions.cherri),
// so parameter names here are part of that contract: keep them in step.

import AppIntents
import Foundation

/// Optional settings every action accepts, so the shortcuts can hand the app
/// the relay URL (from their import question) and the real device name.
private func applySettings(relay: String?, device: String?) {
    if let relay, !relay.isEmpty, !relay.contains("YOUR-") { TTSettings.relayURL = relay }
    if let device, !device.isEmpty { TTSettings.deviceName = device }
}

struct LogAppEventIntent: AppIntent {
    static let title: LocalizedStringResource = "Log App Event"
    static let description = IntentDescription(
        "Records an app opening or closing for TimeTracker and uploads it when there's network. Never fails."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Kind", description: "open or close", default: "open")
    var kind: String

    @Parameter(title: "App", description: "The app the automation passed in (Shortcut Input)")
    var app: String?

    @Parameter(title: "Current App", description: "Get Current App, if you have it")
    var current: String?

    @Parameter(title: "Device Name")
    var device: String?

    @Parameter(title: "Relay URL")
    var relay: String?

    func perform() async throws -> some IntentResult {
        applySettings(relay: relay, device: device)
        let line = TTLine.make(kind: kind == "close" ? "close" : "open", [
            ("input", app ?? ""), ("cur", current ?? ""),
        ])
        await TTLog.shared.record([line])
        await MainActor.run { TTSensors.shared.catchUpMotion() }
        return .result()
    }
}

/// The actions an "App is opened" / "App is closed" automation runs directly,
/// after Get Current App: no shortcut to import. iOS gives the automation no
/// app name of its own, so Get Current App is what says which app it was.
/// That is the whole automation: the action writes one line on the phone and
/// returns. The result is always false (it used to mean "TT Watch needs
/// starting"; an automation must never run TT Watch, see TTWatchGuard), kept
/// so automations that still test it keep working.
private func logAppEvent(_ kind: String, current: String?) async -> Bool {
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    let at = Date()
    let d = await TTWatchGuard.decide(close: kind == "close")
    let line = TTLine.make(kind: kind, at: at, [
        ("input", ""), ("cur", current ?? ""), ("build", build),
        ("watch", d.why), ("start", d.start ? "1" : "0"), ("lk", d.lockState), ("pda", d.protectedData),
    ])
    await TTLog.shared.record([line])
    await MainActor.run { TTSensors.shared.catchUpMotion() }
    TTBlockEngine.kick()  // check the block inbox; never waited for
    return d.start
}

struct LogAppOpenedIntent: AppIntent {
    static let title: LocalizedStringResource = "Log App Opened"
    static let description = IntentDescription(
        "For the \"App is opened\" automation: put Get Current App first and pass its result in. Saves it on the phone and returns at once; this is the automation's last step. Always returns false. Never fails."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Current App", description: "The result of Get Current App")
    var current: String?

    static var parameterSummary: some ParameterSummary { Summary("Log \(\.$current) opened") }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: await logAppEvent("open", current: current))
    }
}

struct LogAppClosedIntent: AppIntent {
    static let title: LocalizedStringResource = "Log App Closed"
    static let description = IntentDescription(
        "For the \"App is closed\" automation: put Get Current App first and pass its result in. Saves it on the phone and returns at once; this is the automation's last step. Always returns false. Never fails."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Current App", description: "The result of Get Current App")
    var current: String?

    static var parameterSummary: some ParameterSummary { Summary("Log closed, now in \(\.$current)") }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: await logAppEvent("close", current: current))
    }
}

struct LogLinesIntent: AppIntent {
    static let title: LocalizedStringResource = "Log TT Lines"
    static let description = IntentDescription(
        "Saves ready-made tt| lines (one per line, as TT Watch writes them) on the phone and returns at once; the app uploads them in the background. Returns \"stop\" if a newer TT Watch has taken over, else \"ok\". Never fails."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Lines")
    var lines: String?

    @Parameter(title: "Device Name")
    var device: String?

    @Parameter(title: "Relay URL")
    var relay: String?

    /// Returns "stop" when a newer TT Watch has taken over (TT Watch then stops), else "ok".
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        applySettings(relay: relay, device: device)
        let split = (lines ?? "").split(whereSeparator: \.isNewline).map(String.init)
        let answer = TTWatchGuard.heard(split)
        // TT Watch's pings (every ~12 s while unlocked) only say it's alive: not kept.
        let keep = split.filter { TTWatchGuard.field("kind", in: $0) != "ping" }
        if !keep.isEmpty {
            await TTLog.shared.record(keep)
            await MainActor.run { TTSensors.shared.catchUpMotion() }
        }
        return .result(value: answer)
    }
}

struct SyncNowIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync TimeTracker"
    static let description = IntentDescription("Starts a background upload of anything TimeTracker still has on the phone, and returns at once. Never fails.")
    static let openAppWhenRun = false

    @Parameter(title: "Device Name")
    var device: String?

    @Parameter(title: "Relay URL")
    var relay: String?

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        applySettings(relay: relay, device: device)
        await MainActor.run { TTSensors.shared.catchUpMotion() }
        await TTLog.shared.flush()
        let left = await TTLog.shared.pendingCount()
        return .result(value: left == 0 ? "all sent" : "\(left) lines on the phone, uploading in the background")
    }
}
