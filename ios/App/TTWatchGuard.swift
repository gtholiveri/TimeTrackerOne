// What the app knows about TT Watch, and why the automations never start it.
//
// The open/close automations must finish at once. Their steps are Get Current
// App -> Log App Opened / Log App Closed, and that is all they may do. Until
// 2026-12-06 the actions also answered "TT Watch needs starting" and the
// automation ran TT Watch itself (If true: Run Shortcut). Run Shortcut waits
// for the shortcut it runs, and TT Watch never ends, so the automation never
// finished: since 2026-11-25 iOS kills such a run after about 4 minutes and
// shows "Automation failed ... took too long to run", then throttles the
// automation, which drops opens and closes. No rule about when to start
// (cooldowns, the 6 h back-off) fixes that: every start is an error banner.
//
// So the actions always answer false. An automation that still has the old
// If / Run Shortcut steps never reaches Run Shortcut; the steps can be
// deleted. The answer stays a Bool so those automations keep working.
//
// The app still works out whether a watcher is alive, for the watch= field on
// every open/close line and for the app's screens: TT Watch (when someone
// runs it by hand) checks in at least every ~12 s while the phone is
// unlocked, so
//   - heard in the last 25 s: alive.
//   - a close, and nothing for 25 s: dead.
//   - an open, and nothing for 25 s: dead if it was already quiet at the
//     previous open/close; otherwise the quiet stretch was a lock (after-lock).
//   - a watcher that reached the end of its loop, or none ever: dead.
// A TT Watch from before the pings (2026-11-26) beats every ~6 minutes, so it
// counts as dead after 7 minutes of silence (old-watcher).
//
// Lock state without TT Watch: every open/close line carries lk= (SpringBoard's
// lock state, notify "com.apple.springboard.lockstate") and pda= (data
// protection), and LockState.watch() records a kind=lockstate line whenever
// the state changes while the app's process is running.
//
// If two watchers ever run, the app keeps only the newest: Log TT Lines
// answers "stop" to any other run, and TT Watch stops on it.

import Foundation
import notify
import UIKit

enum TTWatchGuard {
    static let shortcutName = "TT Watch"

    private static let defaults = UserDefaults.standard
    private static let lock = NSLock()

    /// When the app last got a line from TT Watch.
    static var lastHeard: Date? { defaults.object(forKey: "watchLastHeard") as? Date }
    /// The run id of the watcher the app keeps (the newest that started).
    static var activeRun: String { defaults.string(forKey: "watchActiveRun") ?? "" }
    /// The run heard last, and whether its last line was its end.
    static var lastRun: String { defaults.string(forKey: "watchLastRun") ?? "" }
    static var lastEnded: Bool { defaults.bool(forKey: "watchLastEnded") }
    /// When an automation last ran (the phone was in use).
    static var lastInUse: Date? { defaults.object(forKey: "watchLastInUse") as? Date }
    /// How many times it told a watcher to stop (a newer one took over).
    static var stopsSent: Int { defaults.integer(forKey: "watchStopsSent") }

    /// For the app's screens: heard since the phone was last in use, and not ended.
    static var looksAlive: Bool {
        guard let heard = lastHeard, !lastEnded else { return false }
        if let used = lastInUse, used.timeIntervalSince(heard) > 30 { return false }
        return true
    }

    static var restartURL: URL {
        let name = shortcutName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "TT%20Watch"
        return URL(string: "shortcuts://run-shortcut?name=\(name)")!
    }

    // MARK: - Log TT Lines

    /// Lines handed over by Log TT Lines. Returns "stop" when they come from a
    /// watcher other than the newest one, else "ok".
    static func heard(_ lines: [String]) -> String {
        var run: String?
        var ended = false
        var started: String?
        var pinged = false
        for l in lines where l.contains("src=ios") {
            guard let kind = field("kind", in: l), ["start", "change", "beat", "ping", "end"].contains(kind) else { continue }
            if let r = field("run", in: l) { run = r }
            if kind == "start" { started = run; pinged = false }
            if kind == "ping" { pinged = true }
            ended = kind == "end"
        }
        guard let run else { return "ok" }
        lock.lock()
        defer { lock.unlock() }
        if let started {
            defaults.set(started, forKey: "watchActiveRun")
            defaults.set(false, forKey: "watchActivePings")
        }
        let active = activeRun
        if active.isEmpty { defaults.set(run, forKey: "watchActiveRun") }
        if !active.isEmpty && run != active {
            // A newer watcher took over. This one's lines are still recorded.
            defaults.set(stopsSent + 1, forKey: "watchStopsSent")
            return "stop"
        }
        if pinged { defaults.set(true, forKey: "watchActivePings") }
        defaults.set(Date(), forKey: "watchLastHeard")
        defaults.set(run, forKey: "watchLastRun")
        defaults.set(ended, forKey: "watchLastEnded")
        return "ok"
    }

    // MARK: - Log App Opened / Closed

    /// Heard this recently: alive (TT Watch checks in every ~12 s while unlocked).
    static let fresh: TimeInterval = 25

    /// Whether the active run sends pings (the TT Watch from 2026-11-26 on).
    static var activePings: Bool { defaults.bool(forKey: "watchActivePings") }

    struct Decision {
        /// Always false: an automation must never run TT Watch (see the top of this file).
        let start = false
        /// alive, dead, after-lock, locked or old-watcher, for the open/close line (watch=).
        var why: String
        /// SpringBoard lock state at the event: 1 locked, 0 not, - unreadable.
        var lockState: String
        /// Data protection: 1 files readable (unlocked), 0 not.
        var protectedData: String
    }

    /// Called by the open/close actions: what the watcher looks like right now, for the line.
    /// Never waits, and never asks the automation to start anything.
    static func decide(close: Bool) async -> Decision {
        let now = Date()
        let previousEvent = lastInUse
        markInUse(now)
        let lk = LockState.read()
        let pda = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        var d = Decision(why: "alive", lockState: lk.map(String.init) ?? "-", protectedData: pda ? "1" : "0")

        // Locked (or locking): a watcher can't be heard now.
        if !pda || (lk == 1 && LockState.trusted) { d.why = "locked"; return d }

        // A watcher that doesn't ping beats only every ~6 minutes, so it counts as dead
        // after 7 minutes of silence. Nothing here waits.
        let window = activePings || lastEnded || lastHeard == nil ? fresh : oldWatcherSilence
        if !activePings { d.why = "old-watcher" }
        if lastEnded || lastHeard == nil {
            d.why = "dead"
        } else if let h = lastHeard, now.timeIntervalSince(h) < window {
            return d
        } else if !close, let h = lastHeard, let p = previousEvent, h >= p.addingTimeInterval(-window) {
            // Alive at the previous open/close and quiet since: the phone was locked.
            d.why = "after-lock"
            return d
        } else {
            d.why = "dead"
        }
        return d
    }

    static let oldWatcherSilence: TimeInterval = 7 * 60

    /// Data protection's view: locked once complete-protection files can't be read
    /// (about 10 s after the screen locks, with a passcode set).
    static func isLocked() async -> Bool {
        let available = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        if !available { return true }
        return FileManager.default.fileExists(atPath: ProtectedCanary.url.path) && !ProtectedCanary.readable()
    }

    /// Records this automation run (the phone is in use), for the app's screens.
    private static func markInUse(_ now: Date) {
        lock.withLock { defaults.set(now, forKey: "watchLastInUse") }
    }

    static func field(_ key: String, in line: String) -> String? {
        for part in line.split(separator: "|") where part.hasPrefix(key + "=") {
            return String(part.dropFirst(key.count + 1))
        }
        return nil
    }
}

/// SpringBoard's lock state through notify(3): 1 locked, 0 unlocked, nil when
/// it can't be read. Not a public API, so the app only acts on it once it has
/// seen it read both 0 and 1 (it is logged on every open/close as lk=).
enum LockState {
    private static let defaults = UserDefaults.standard

    static func read() -> UInt64? {
        var token: Int32 = 0
        guard notify_register_check("com.apple.springboard.lockstate", &token) == 0 else { return nil }
        defer { notify_cancel(token) }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == 0 else { return nil }
        if state == 0 { defaults.set(true, forKey: "lockStateSeen0") }
        if state == 1 { defaults.set(true, forKey: "lockStateSeen1") }
        return state
    }

    static var trusted: Bool {
        defaults.bool(forKey: "lockStateSeen0") && defaults.bool(forKey: "lockStateSeen1")
    }

    private static var watchToken: Int32 = -1
    private static let queue = DispatchQueue(label: "tt.lockstate")

    /// Records a kind=lockstate line (lk=1 locked, 0 unlocked) each time SpringBoard's
    /// lock state changes while the app's process is running (it runs for every
    /// Shortcuts action, and in the background while the location track is on).
    /// A suspended app gets the change when it next runs, so ts is when the app saw
    /// it, which can be later than the lock itself. Safe to call again and again.
    static func watch() {
        queue.sync {
            guard watchToken == -1 else { return }
            var token: Int32 = -1
            let status = notify_register_dispatch("com.apple.springboard.lockstate", &token, queue) { t in
                var state: UInt64 = 0
                guard notify_get_state(t, &state) == 0 else { return }
                note(state)
            }
            if status == 0 { watchToken = token }
        }
    }

    /// Writes the line when the state differs from the last one written.
    private static func note(_ state: UInt64) {
        guard state == 0 || state == 1 else { return }
        if state == 0 { defaults.set(true, forKey: "lockStateSeen0") }
        if state == 1 { defaults.set(true, forKey: "lockStateSeen1") }
        let last = defaults.object(forKey: "lockStateLogged") as? Int
        guard last != Int(state) else { return }
        defaults.set(Int(state), forKey: "lockStateLogged")
        let line = TTLine.make(kind: "lockstate", [("lk", String(state))])
        Task { await TTLog.shared.record([line]) }
    }
}
