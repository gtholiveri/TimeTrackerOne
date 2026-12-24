// The app's side of blocking: Screen Time authorization, the relay inbox,
// checking each command (signature, enrolled decider, scope, limits), the
// override, and handing everything that happened to the local-first log.
//
// The phone is the final authority. A command only acts if it is signed by a
// decider he enrolled on this phone (Face ID), with a scope he approved, and
// inside the limits below, whatever the relay said. The relay is a mailbox.

import BackgroundTasks
import CryptoKit
import DeviceActivity
import FamilyControls
import Foundation
import LocalAuthentication
import ManagedSettings
import UserNotifications

/// The same limits the relay enforces (server/ttserver/blocking.py).
enum TTBlockLimits {
    static let minMinutes = 15
    static let maxMinutes = 240
    static let dayBudgetMinutes = 480
    static let createsPerHour = 6
    static let liftsPerHour = 6
    static let minActiveBeforeLift: TimeInterval = 5 * 60
    static let overrideCooldown: TimeInterval = 30 * 60
    static let maxStartAhead: TimeInterval = 7 * 24 * 3600

    /// What getting past a block costs on the phone: a typed reason, then this wait in the app.
    static func overrideWait(_ strength: String) -> TimeInterval {
        switch strength {
        case "soft": return 0
        case "hard": return 600
        default: return 120
        }
    }
}

struct TTDecider: Codable, Equatable, Identifiable {
    var name: String
    var scopes: [String]
    var publicKey: String       // base64 raw Ed25519
    var id: String { name }
}

/// One command from the relay inbox, exactly as signed.
struct TTBlockCommand: Codable {
    var seq: Int
    var decider: String
    var op: String
    var block: String
    var id: String
    var method: String
    var path: String
    var body: String
    var ts: String
    var nonce: String
    var sig: String
}

private struct TTInbox: Codable {
    var commands: [TTBlockCommand]
    var deciders: [TTInboxDecider]
}

private struct TTInboxDecider: Codable {
    var name: String
    var scopes: [String]
    var public_key: String
}

/// A record of what was accepted, for the phone's own rate limits.
private struct TTAccepted: Codable {
    var op: String
    var decider: String
    var at: Date
    var minutes: Int
}

private struct TTCooldown: Codable {
    var decider: String
    var sets: [String]
    var until: Date
}

@MainActor
final class TTBlockEngine: ObservableObject {
    static let shared = TTBlockEngine()

    @Published private(set) var authorization: String = "unknown"
    @Published private(set) var blocks: [TTBlock] = []
    @Published private(set) var sets: [String: TTBlockSet] = [:]
    @Published private(set) var enrolled: [TTDecider] = []
    @Published private(set) var waiting: [TTDecider] = []   // offered by the relay, not approved yet
    @Published private(set) var lastFetch: Date?
    @Published private(set) var lastError = ""
    @Published var openOverride = false

    private let defaults = TTBlockGroup.defaults
    private var fetching = false
    private var poller: Task<Void, Never>?

    private init() {
        reload()
    }

    static let refreshTask = "com.gtholiveri.timetracker.blocks"

    /// From anywhere (App Intents, the app delegate): wake blocking without waiting for it.
    nonisolated static func kick() {
        Task { @MainActor in TTBlockEngine.shared.wake() }
    }

    nonisolated static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTask)
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: - lifecycle

    /// Every wake of the app: the launch, coming to the front, an App Intent, a
    /// background refresh. Never waits on anything; never throws.
    func wake() {
        TTBlockGroup.defaults.set(TTSettings.deviceName, forKey: "deviceName")
        TTBlockCore.sweep()
        refreshAuthorization()
        drain()
        reload()
        Task { await fetch() }
    }

    /// While the app is on screen, check the inbox every 20 seconds.
    func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self else { return }
                TTBlockCore.sweep()
                self.drain()
                self.reload()
                await self.fetch()
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    func reload() {
        blocks = TTBlockCore.blocks().sorted { $0.start > $1.start }
        sets = TTBlockCore.sets()
        enrolled = load([TTDecider].self, "enrolledDeciders") ?? []
        waiting = load([TTDecider].self, "offeredDeciders")?.filter { offered in
            !enrolled.contains(offered)
        } ?? []
    }

    /// Moves what the extensions and the core wrote into the local-first log.
    func drain() {
        let lines = TTBlockCore.drainEvents()
        if !lines.isEmpty {
            Task { await TTLog.shared.record(lines) }
        }
    }

    // MARK: - authorization

    func refreshAuthorization() {
        let now: String
        switch AuthorizationCenter.shared.authorizationStatus {
        case .approved: now = "approved"
        case .denied: now = "denied"
        default: now = "notDetermined"
        }
        let last = defaults.string(forKey: "authReported")
        let lastAt = defaults.object(forKey: "authReportedAt") as? Date ?? .distantPast
        if now != last || Date().timeIntervalSince(lastAt) > 6 * 3600 {
            defaults.set(now, forKey: "authReported")
            defaults.set(Date(), forKey: "authReportedAt")
            TTBlockCore.log("blockauth", [("status", now), ("member", "individual")])
            drain()
        }
        authorization = now
    }

    func requestAuthorization() async {
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
            lastError = ""
        } catch {
            lastError = "Screen Time: \(error.localizedDescription)"
        }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        defaults.removeObject(forKey: "authReported")
        refreshAuthorization()
        reportSets()
    }

    // MARK: - sets

    func save(set: TTBlockSet) {
        var all = TTBlockCore.sets()
        all[set.name] = set
        TTBlockCore.saveSets(all)
        // Active blocks using it pick up the change at once.
        for b in TTBlockCore.blocks() where b.state == "active" && b.sets.contains(set.name) {
            TTBlockCore.apply(b)
        }
        reportSets()
        reload()
    }

    /// Tells the relay the set names (and sizes), never the tokens.
    func reportSets() {
        let names = TTBlockCore.sets().values.sorted { $0.name < $1.name }.map { "\($0.name):\($0.count)" }
        TTBlockCore.log("blocksets", [("names", names.joined(separator: ","))])
        drain()
    }

    // MARK: - deciders

    func approve(_ d: TTDecider) async -> Bool {
        let ctx = LAContext()
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication,
                                                  localizedReason: "Let \(d.name) block apps (\(d.scopes.joined(separator: ", ")))")
            guard ok else { return false }
        } catch {
            lastError = error.localizedDescription
            return false
        }
        var list = enrolled.filter { $0.name != d.name }
        list.append(d)
        store(list, "enrolledDeciders")
        TTBlockCore.log("blockdecider", [("ev", "enrolled"), ("name", d.name), ("scopes", d.scopes.joined(separator: "+"))])
        drain()
        reload()
        Task { await fetch(reprocessHeld: true) }
        return true
    }

    func remove(_ d: TTDecider) {
        store(enrolled.filter { $0.name != d.name }, "enrolledDeciders")
        TTBlockCore.log("blockdecider", [("ev", "removed"), ("name", d.name)])
        drain()
        reload()
    }

    // MARK: - the inbox

    func fetch(reprocessHeld: Bool = false) async {
        guard !fetching else { return }
        fetching = true
        defer { fetching = false }
        if reprocessHeld { processHeld() }
        do {
            let client = try TTRelayClient.fromSettings()
            let after = defaults.integer(forKey: "inboxSeq")
            let inbox = try await client.decode(TTInbox.self, "/tt/block/v1/inbox", ["after": String(after)], timeout: 15)
            store(inbox.deciders.map { TTDecider(name: $0.name, scopes: $0.scopes, publicKey: $0.public_key) },
                  "offeredDeciders")
            for cmd in inbox.commands {
                handle(cmd)
                defaults.set(max(defaults.integer(forKey: "inboxSeq"), cmd.seq), forKey: "inboxSeq")
            }
            lastFetch = Date()
            lastError = ""
        } catch {
            lastError = "Inbox: \(error.localizedDescription)"
        }
        drain()
        reload()
    }

    /// Commands from deciders not enrolled yet wait here until they are, or until they'd be over.
    private func hold(_ cmd: TTBlockCommand) {
        var held = load([TTBlockCommand].self, "heldCommands") ?? []
        if !held.contains(where: { $0.seq == cmd.seq }) { held.append(cmd) }
        store(held, "heldCommands")
    }

    private func processHeld() {
        let held = load([TTBlockCommand].self, "heldCommands") ?? []
        store([TTBlockCommand](), "heldCommands")
        for cmd in held { handle(cmd) }
    }

    private func reject(_ cmd: TTBlockCommand, _ why: String) {
        TTBlockCore.log("block", [("ev", "rejected"), ("id", cmd.block), ("cmd", cmd.id), ("op", cmd.op),
                                  ("decider", cmd.decider), ("why", why)])
    }

    /// Checks one command and carries it out. Every outcome is logged.
    func handle(_ cmd: TTBlockCommand) {
        var seen = Set(load([String].self, "seenCommands") ?? [])
        let key = "\(cmd.decider)/\(cmd.id)"
        guard !seen.contains(key) else { return }

        guard let decider = enrolled.first(where: { $0.name == cmd.decider }) else {
            // Not approved on this phone yet: keep it, unless the relay doesn't offer this decider at all.
            if waiting.contains(where: { $0.name == cmd.decider }) { hold(cmd) } else { reject(cmd, "unknown_decider") }
            return
        }
        guard verify(cmd, with: decider) else { return reject(cmd, "bad_signature") }
        let op = cmd.path.hasSuffix("/lift") ? "lift" : cmd.path.hasSuffix("/extend") ? "extend" : "create"
        guard op == cmd.op else { return reject(cmd, "bad_signature") }
        guard decider.scopes.contains(op) else { return reject(cmd, "scope") }
        guard let data = cmd.body.data(using: .utf8),
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (body["id"] as? String) == cmd.id else { return reject(cmd, "invalid") }

        seen.insert(key)
        store(Array(seen.suffix(2000)), "seenCommands")

        switch op {
        case "create": create(cmd, body)
        case "extend": extend(cmd, body)
        default: lift(cmd, body)
        }
    }

    private func verify(_ cmd: TTBlockCommand, with d: TTDecider) -> Bool {
        guard let raw = Data(base64Encoded: d.publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let sig = Data(base64Encoded: cmd.sig) else { return false }
        let hash = SHA256.hash(data: Data(cmd.body.utf8)).map { String(format: "%02x", $0) }.joined()
        let msg = ["ttblock/1", cmd.decider, cmd.ts, cmd.nonce, cmd.method.uppercased(), cmd.path, hash]
            .joined(separator: "\n")
        return key.isValidSignature(sig, for: Data(msg.utf8))
    }

    // MARK: - operations

    private func accepted() -> [TTAccepted] {
        (load([TTAccepted].self, "acceptedOps") ?? []).filter { $0.at > Date().addingTimeInterval(-86400) }
    }

    private func note(_ op: String, _ decider: String, _ minutes: Int) {
        var list = accepted()
        list.append(TTAccepted(op: op, decider: decider, at: Date(), minutes: minutes))
        store(list, "acceptedOps")
    }

    private func create(_ cmd: TTBlockCommand, _ body: [String: Any]) {
        let now = Date()
        let names = (body["sets"] as? [String]) ?? []
        let known = TTBlockCore.sets()
        guard !names.isEmpty, names.allSatisfy({ known[$0] != nil }) else { return reject(cmd, "unknown_set") }
        let start: Date
        if let s = body["start"] as? String, s != "now" {
            guard let d = Self.parseDate(s) else { return reject(cmd, "invalid") }
            start = d
        } else {
            start = now
        }
        let minutes = (body["duration_min"] as? Int) ?? 0
        guard minutes >= TTBlockLimits.minMinutes, minutes <= TTBlockLimits.maxMinutes else {
            return reject(cmd, "max_duration")
        }
        guard start.timeIntervalSince(now) <= TTBlockLimits.maxStartAhead else { return reject(cmd, "max_start_ahead") }
        let end = start.addingTimeInterval(Double(minutes) * 60)
        guard end > now.addingTimeInterval(60) else {
            TTBlockCore.log("block", [("ev", "missed"), ("id", cmd.block), ("decider", cmd.decider)])
            return
        }
        if body["dry_run"] as? Bool == true { return }
        let recent = accepted()
        guard recent.filter({ $0.op == "create" && $0.at > now.addingTimeInterval(-3600) }).count
                < TTBlockLimits.createsPerHour else { return reject(cmd, "budget_hour") }
        guard recent.reduce(0, { $0 + $1.minutes }) + minutes <= TTBlockLimits.dayBudgetMinutes else {
            return reject(cmd, "budget_day")
        }
        // He overrode this decider on these sets recently: respect it.
        let cooldowns = (load([TTCooldown].self, "cooldowns") ?? []).filter { $0.until > now }
        if cooldowns.contains(where: { $0.decider == cmd.decider && !Set($0.sets).isDisjoint(with: names) }) {
            return reject(cmd, "override_cooldown")
        }
        guard TTBlockCore.blocks().first(where: { $0.id == cmd.block }) == nil else { return }
        let strength = (body["strength"] as? String) == "soft" ? "soft" : "firm"
        let block = TTBlock(id: cmd.block, decider: cmd.decider, sets: names,
                            domains: (body["extra_domains"] as? [String]) ?? [], start: start, end: end,
                            strength: strength, reason: String(((body["reason"] as? String) ?? "").prefix(140)),
                            lifter: body["lifter"] as? String, state: "scheduled")
        note("create", cmd.decider, minutes)
        add(block)
    }

    /// Stores a new block, schedules its edges, and shields at once if it has started.
    private func add(_ block: TTBlock) {
        TTBlockCore.update { $0.append(block) }
        TTBlockCore.logBlock("received", block)
        do {
            try TTBlockCore.schedule(block)
        } catch {
            TTBlockCore.log("block", [("ev", "schedule_failed"), ("id", block.id), ("why", "\(error)")])
        }
        if block.start <= Date() {
            TTBlockCore.begin(id: block.id)
        } else {
            TTBlockCore.logBlock("scheduled", block)
        }
    }

    private func extend(_ cmd: TTBlockCommand, _ body: [String: Any]) {
        guard var b = TTBlockCore.blocks().first(where: { $0.id == cmd.block }), b.state != "ended" else {
            return reject(cmd, "no_block")
        }
        guard cmd.decider == b.decider || cmd.decider == b.lifter else { return reject(cmd, "not_yours") }
        let add = (body["add_min"] as? Int) ?? 0
        let addSets = ((body["add_sets"] as? [String]) ?? []).filter { TTBlockCore.sets()[$0] != nil }
        let total = b.end.timeIntervalSince(b.start) / 60 + Double(add)
        guard add >= 0, total <= Double(TTBlockLimits.maxMinutes) else { return reject(cmd, "max_duration") }
        guard accepted().reduce(0, { $0 + $1.minutes }) + add <= TTBlockLimits.dayBudgetMinutes else {
            return reject(cmd, "budget_day")
        }
        b.end = b.end.addingTimeInterval(Double(add) * 60)
        b.sets = Array(Set(b.sets).union(addSets)).sorted()
        if body["strength"] as? String == "firm" { b.strength = "firm" }
        let updated = b
        TTBlockCore.update { all in
            if let i = all.firstIndex(where: { $0.id == updated.id }) { all[i] = updated }
        }
        try? TTBlockCore.schedule(updated)
        if updated.state == "active" { TTBlockCore.apply(updated) }
        note("extend", cmd.decider, add)
        TTBlockCore.logBlock("extended", updated, [("add_min", String(add))])
    }

    private func lift(_ cmd: TTBlockCommand, _ body: [String: Any]) {
        guard let b = TTBlockCore.blocks().first(where: { $0.id == cmd.block }), b.state != "ended" else {
            return reject(cmd, "no_block")
        }
        guard cmd.decider == b.decider || cmd.decider == b.lifter else { return reject(cmd, "not_yours") }
        guard let basis = body["basis"] as? [String: Any], basis["state_at"] != nil else { return reject(cmd, "no_basis") }
        if let since = b.activeSince, Date().timeIntervalSince(since) < TTBlockLimits.minActiveBeforeLift {
            return reject(cmd, "min_active_before_lift")
        }
        guard accepted().filter({ $0.op == "lift" && $0.at > Date().addingTimeInterval(-3600) }).count
                < TTBlockLimits.liftsPerHour else { return reject(cmd, "budget_lift") }
        note("lift", cmd.decider, 0)
        let signals = (basis["signals"] as? [String])?.joined(separator: "; ") ?? ""
        TTBlockCore.finish(id: b.id, how: "lifted", extra: [("by", cmd.decider),
                                                            ("reason", (body["reason"] as? String) ?? ""),
                                                            ("basis", signals)])
    }

    // MARK: - on the phone

    /// The phone's own test block (decider "phone"), for checking it works end to end.
    func manualBlock(sets names: [String], minutes: Int) {
        let now = Date()
        let block = TTBlock(id: "phone-\(UUID().uuidString.prefix(8))", decider: "phone", sets: names, domains: [],
                            start: now, end: now.addingTimeInterval(Double(minutes) * 60), strength: "firm",
                            reason: "Started on the phone", lifter: nil, state: "scheduled")
        add(block)
        drain()
        reload()
    }

    /// The override, after the reason and the wait: the block ends and the
    /// decider that made it can't re-block those sets for a while.
    func override(_ b: TTBlock, reason: String, waited: TimeInterval) {
        TTBlockCore.finish(id: b.id, how: "overridden",
                           extra: [("reason", reason), ("waited", String(Int(waited)))])
        var cooldowns = (load([TTCooldown].self, "cooldowns") ?? []).filter { $0.until > Date() }
        cooldowns.append(TTCooldown(decider: b.decider, sets: b.sets, until: Date().addingTimeInterval(TTBlockLimits.overrideCooldown)))
        store(cooldowns, "cooldowns")
        drain()
        reload()
    }

    // MARK: - helpers

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    private func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(T.self, from: data)
    }

    private func store<T: Encodable>(_ value: T, _ key: String) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        if let data = try? e.encode(value) { defaults.set(data, forKey: key) }
    }
}
