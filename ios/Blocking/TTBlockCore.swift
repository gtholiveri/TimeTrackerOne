// Blocking on the phone, the part shared by the app and its Screen Time
// extensions (the activity monitor and the two shield extensions).
//
// A block is one bounded shield: some block sets (apps, categories and sites
// he picked in the app, by name: video, social, ...), plus plain domains, from
// a start to an end. Each block gets its own named ManagedSettingsStore, so
// ending one never touches another, and its own DeviceActivity schedule, so
// the monitor extension starts and ends it at the right times whether or not
// the app is running. Nothing here waits on the network.
//
// State lives in the app group's container (blocks.json, sets.json), so the
// extensions see what the app decided. What happens is written as tt| lines
// to block-events.txt there; the app moves them into its local-first log
// (TTLog) whenever it runs. The plan: https://claude.ai/artifact/NFHwdGo4oA4RH6AvEZg1r3

import DeviceActivity
import FamilyControls
import Foundation
import ManagedSettings

enum TTBlockGroup {
    static let id = "group.com.gtholiveri.timetracker"

    /// The app group's folder, or the process's own folder if the group isn't
    /// in the build's entitlements (then the extensions can't see the app's sets).
    static let dir: URL = {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("blocking", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static var shared: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil
    }

    static let defaults = UserDefaults(suiteName: id) ?? .standard
}

/// A named group of things to block, picked on the phone. Tokens never leave it.
struct TTBlockSet: Codable, Equatable {
    var name: String
    var selection = FamilyActivitySelection()
    var domains: [String] = []

    var count: Int {
        selection.applicationTokens.count + selection.categoryTokens.count
            + selection.webDomainTokens.count + domains.count
    }

    /// The set that is never blocked: whatever is in it is taken out of every block.
    static let essentials = "essentials"
    static let defaults = ["video", "social", "games", "browsers", essentials]
}

struct TTBlock: Codable, Identifiable, Equatable {
    var id: String
    var decider: String
    var sets: [String]
    var domains: [String]
    var start: Date
    var end: Date
    var strength: String        // soft | firm | hard
    var reason: String
    var lifter: String?
    var state: String           // scheduled | active | ended
    var activeSince: Date?
    var endedHow: String?       // expired | lifted | overridden | superseded
    var endedAt: Date?

    var activityName: DeviceActivityName { DeviceActivityName("tt-\(id)") }
    var storeName: ManagedSettingsStore.Name { ManagedSettingsStore.Name("tt-\(id)") }
    var isOver: Bool { state == "ended" || end <= Date() }
}

enum TTBlockCore {
    private static let blocksURL = TTBlockGroup.dir.appendingPathComponent("blocks.json")
    private static let setsURL = TTBlockGroup.dir.appendingPathComponent("sets.json")
    static let eventsURL = TTBlockGroup.dir.appendingPathComponent("block-events.txt")
    private static let lock = NSLock()

    // MARK: - storage

    static func blocks() -> [TTBlock] {
        guard let data = try? Data(contentsOf: blocksURL) else { return [] }
        return (try? decoder.decode([TTBlock].self, from: data)) ?? []
    }

    static func save(_ blocks: [TTBlock]) {
        // Keep ended blocks for a week, for the app's history and the shield's text.
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        let kept = blocks.filter { $0.state != "ended" || ($0.endedAt ?? $0.end) > cutoff }
        if let data = try? encoder.encode(kept) {
            try? data.write(to: blocksURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Read, change and write blocks.json in one go.
    @discardableResult
    static func update<T>(_ change: (inout [TTBlock]) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        var all = blocks()
        let out = change(&all)
        save(all)
        return out
    }

    static func sets() -> [String: TTBlockSet] {
        guard let data = try? Data(contentsOf: setsURL),
              let list = try? decoder.decode([TTBlockSet].self, from: data) else {
            return Dictionary(uniqueKeysWithValues: TTBlockSet.defaults.map { ($0, TTBlockSet(name: $0)) })
        }
        var out = Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
        for name in TTBlockSet.defaults where out[name] == nil { out[name] = TTBlockSet(name: name) }
        return out
    }

    static func saveSets(_ sets: [String: TTBlockSet]) {
        let list = sets.values.sorted { $0.name < $1.name }
        if let data = try? encoder.encode(list) {
            try? data.write(to: setsURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    // MARK: - lines

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSXXX"
        return f
    }()

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// A tt| line in the format the relay parses, written to the group's
    /// events file. The app moves these into TTLog (local first, then uploaded).
    static func log(_ kind: String, _ fields: [(String, String)]) {
        let dev = TTBlockGroup.defaults.string(forKey: "deviceName") ?? "iPhone"
        let clean = { (s: String) in s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "/") }
        var parts = ["tt", "src=ios", "kind=\(kind)", "dev=\(clean(dev))", "ts=\(stamp.string(from: Date()))"]
        for (k, v) in fields { parts.append("\(k)=\(clean(v))") }
        let data = Data((parts.joined(separator: "|") + "\n").utf8)
        lock.lock()
        defer { lock.unlock() }
        if let h = try? FileHandle(forWritingTo: eventsURL) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: eventsURL, options: [.completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func logBlock(_ ev: String, _ b: TTBlock, _ extra: [(String, String)] = []) {
        log("block", [("ev", ev), ("id", b.id), ("decider", b.decider), ("sets", b.sets.joined(separator: ",")),
                      ("start", iso.string(from: b.start)), ("end", iso.string(from: b.end)),
                      ("strength", b.strength)] + extra)
    }

    /// Takes the lines written so far (the app calls this, then records them).
    static func drainEvents() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try? String(contentsOf: eventsURL, encoding: .utf8), !text.isEmpty else { return [] }
        try? Data().write(to: eventsURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return text.split(separator: "\n").map(String.init)
    }

    // MARK: - shields

    /// Puts the block's shield up in its own store.
    static func apply(_ b: TTBlock) {
        let sets = sets()
        let never = sets[TTBlockSet.essentials]?.selection ?? FamilyActivitySelection()
        var apps = Set<ApplicationToken>()
        var cats = Set<ActivityCategoryToken>()
        var webs = Set<WebDomainToken>()
        var domains = Set(b.domains)
        for name in b.sets where name != TTBlockSet.essentials {
            guard let s = sets[name] else { continue }
            apps.formUnion(s.selection.applicationTokens)
            cats.formUnion(s.selection.categoryTokens)
            webs.formUnion(s.selection.webDomainTokens)
            domains.formUnion(s.domains)
        }
        apps.subtract(never.applicationTokens)
        webs.subtract(never.webDomainTokens)
        let store = ManagedSettingsStore(named: b.storeName)
        store.shield.applications = apps.isEmpty ? nil : apps
        store.shield.applicationCategories = cats.isEmpty ? nil : .specific(cats, except: never.applicationTokens)
        store.shield.webDomains = webs.isEmpty ? nil : webs
        store.shield.webDomainCategories = cats.isEmpty ? nil : .specific(cats, except: never.webDomainTokens)
        store.webContent.blockedByFilter = domains.isEmpty ? nil
            : .specific(Set(domains.map { WebDomain(domain: $0) }))
    }

    static func clear(_ b: TTBlock) {
        ManagedSettingsStore(named: b.storeName).clearAllSettings()
    }

    // MARK: - schedule edges (the monitor extension and the app both call these)

    /// The schedule's start time came: shield it if it's still due.
    static func begin(id: String) {
        let started: TTBlock? = update { all in
            guard let i = all.firstIndex(where: { $0.id == id }), all[i].state == "scheduled" else { return nil }
            let now = Date()
            guard all[i].start <= now.addingTimeInterval(5), all[i].end > now else { return nil }
            all[i].state = "active"
            all[i].activeSince = now
            return all[i]
        }
        if let b = started {
            apply(b)
            logBlock("active", b)
        }
    }

    /// The block is over, however it ended: take the shield down and stop its schedule.
    @discardableResult
    static func finish(id: String, how: String, extra: [(String, String)] = []) -> TTBlock? {
        let ended: TTBlock? = update { all in
            guard let i = all.firstIndex(where: { $0.id == id }), all[i].state != "ended" else { return nil }
            all[i].state = "ended"
            all[i].endedHow = how
            all[i].endedAt = Date()
            return all[i]
        }
        guard let b = ended else { return nil }
        clear(b)
        DeviceActivityCenter().stopMonitoring([b.activityName])
        logBlock(how, b, extra)
        return b
    }

    /// Registers (or re-registers) the block's schedule. Screen Time schedules
    /// last at least 15 minutes, so a block with less than that left gets a
    /// schedule that starts earlier; begin() still checks the real start.
    static func schedule(_ b: TTBlock) throws {
        let center = DeviceActivityCenter()
        center.stopMonitoring([b.activityName])
        let now = Date()
        let from = min(max(b.start, now), b.end.addingTimeInterval(-15 * 60 - 5))
        let cal = Calendar.current
        let parts: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        let schedule = DeviceActivitySchedule(intervalStart: cal.dateComponents(parts, from: from),
                                              intervalEnd: cal.dateComponents(parts, from: b.end),
                                              repeats: false)
        try center.startMonitoring(b.activityName, during: schedule)
    }

    /// Catches up on anything a schedule edge missed: starts due blocks, ends
    /// expired ones. Safe to call any time, from anywhere.
    static func sweep() {
        let now = Date()
        for b in blocks() where b.state != "ended" {
            if b.end <= now {
                finish(id: b.id, how: "expired")
            } else if b.state == "scheduled" && b.start <= now {
                begin(id: b.id)
            } else if b.state == "active" {
                apply(b)  // re-assert, in case anything cleared it
            }
        }
    }

    /// The active block to name on a shield: the one ending last.
    static func shieldBlock() -> TTBlock? {
        blocks().filter { $0.state == "active" && $0.end > Date() }.max { $0.end < $1.end }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
