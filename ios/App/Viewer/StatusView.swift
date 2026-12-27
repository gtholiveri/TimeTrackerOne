// The "Status" tab, the first one: is every source still recording and
// reaching the relay (phone shortcuts and sensors, TT Safari, the laptop,
// Claude, WHOOP), with the last 7 days' counts. Every one-time setting is one
// tap down, and so are the debug views.

import Charts
import SwiftUI

struct StatusView: View {
    @ObservedObject private var engine = TTBlockEngine.shared
    @State private var latest: [String: Date] = [:]
    @State private var coverage: TTCoverage?
    @State private var whoopSync: Date?
    @State private var relayError: String?
    @State private var pending = 0

    var body: some View {
        NavigationStack {
            List {
                let checks = Check.all(latest: latest, coverage: coverage, whoopSync: whoopSync)
                let bad = checks.filter { $0.state == .bad }
                Section {
                    Label(bad.isEmpty ? "Everything is arriving" : "\(bad.count) need\(bad.count == 1 ? "s" : "") a look",
                          systemImage: bad.isEmpty ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(bad.isEmpty ? .green : .orange)
                    ForEach(checks) { CheckRow(check: $0, days: coverage?.lastDays(7) ?? []) }
                } footer: {
                    Text("Each row: when it last recorded, and the lines the relay got on each of the last 7 days (today on the right). Tap a red one for what to check.")
                }

                Section {
                    LabeledContent("Waiting to upload", value: "\(pending) lines")
                    LabeledContent("Last upload", value: TTTime.ago(TTSettings.lastUploadOK))
                    if !TTSettings.lastError.isEmpty {
                        Text(TTSettings.lastError).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let relayError { Text("Relay: \(relayError)").font(.footnote).foregroundStyle(.red) }
                    Button("Upload now") { Task { await TTLog.shared.flush(); await refresh() } }
                } header: {
                    Text("Uploads")
                } footer: {
                    Text("Everything is kept on the phone first and uploads in the background when there's signal.")
                }

                Section("Setup") {
                    NavigationLink { SensorsSetupView() } label: {
                        SetupRow("Location and motion", "location", ok: TTSensors.shared.locationStatus == "Always"
                                 && TTSensors.shared.motionStatus == "Allowed")
                    }
                    NavigationLink { HeartSetupView() } label: {
                        SetupRow("Heart rate", "heart", ok: TTHeart.shared.enabled)
                    }
                    NavigationLink { BlockSetupView() } label: {
                        SetupRow("Screen Time", "hand.raised", ok: engine.authorization == "approved")
                    }
                    NavigationLink { SafariSetupView() } label: { Label("TT Safari", systemImage: "safari") }
                    NavigationLink { WatchSetupView() } label: {
                        SetupRow("TT Watch (optional)", "applewatch.radiowaves.left.and.right", ok: nil)
                    }
                    NavigationLink { RelaySetupView() } label: { Label("Relay and device name", systemImage: "network") }
                }

                Section("Debug") {
                    NavigationLink { CoverageView(coverage: coverage) } label: {
                        Label("Lines received per day", systemImage: "tablecells")
                    }
                    NavigationLink { RawLinesView() } label: { Label("Raw lines", systemImage: "text.alignleft") }
                    LabeledContent("Kept on this phone",
                                   value: "\(TTArchive.days().count) days, "
                                   + ByteCountFormatter.string(fromByteCount: Int64(TTArchive.size()), countStyle: .file))
                    LabeledContent("Lock canary", value: ProtectedCanary.readable() ? "ready" : "missing")
                }
            }
            .navigationTitle("Status")
            .onAppear { Task { await refresh() } }
            .refreshable { await TTLog.shared.flush(); await refresh() }
        }
    }

    private func refresh() async {
        pending = await TTLog.shared.pendingCount()
        latest = await Task.detached(priority: .utility) { Self.latestByKind() }.value
        do {
            let client = try TTRelayClient.fromSettings()
            async let cov = client.decode(TTCoverage.self, "tt/coverage", ["days": "8", "tz": TimeZone.current.identifier])
            async let w = client.json("tt/whoop/status")
            coverage = try await cov
            relayError = nil
            if let st = (try? await w) as? [String: Any], let t = st["last_sync"] as? Double {
                whoopSync = Date(timeIntervalSince1970: t)
            }
        } catch {
            relayError = error.localizedDescription
        }
    }

    /// The newest line of each kind in the last two days of the phone's own archive.
    nonisolated private static func latestByKind() -> [String: Date] {
        var out: [String: Date] = [:]
        let today = Date()
        for d in [today, Calendar.current.date(byAdding: .day, value: -1, to: today)!] {
            for raw in TTArchive.lines(day: TTArchive.dayKey(d)) {
                guard let l = PhoneLine(raw), let t = l.date else { continue }
                if t > (out[l.kind] ?? .distantPast) { out[l.kind] = t }
            }
        }
        return out
    }
}

/// One source of data and whether it's arriving.
struct Check: Identifiable {
    enum Health { case ok, bad, off }
    let title: String
    let icon: String
    let last: Date?
    let state: Health
    /// Lines (or records) per day, oldest first, matching coverage.lastDays.
    let perDay: [Int]?
    let fix: String
    var id: String { title }

    @MainActor static func all(latest: [String: Date], coverage: TTCoverage?, whoopSync: Date?) -> [Check] {
        let days = coverage?.lastDays(7) ?? []
        func count(_ kinds: [String]) -> [Int]? {
            coverage == nil ? nil : days.map { d in kinds.reduce(0) { $0 + (d?.ios[$1] ?? 0) } }
        }
        func relay(_ key: String) -> Date? { TTTime.parse(coverage?.last_received[key]) }
        func make(_ title: String, _ icon: String, _ local: Date?, within hours: Double, _ perDay: [Int]?,
                  _ fix: String, off: Bool = false) -> Check {
            // Without a local line (a reinstall, or a source only the relay sees), the relay counting
            // some today means it's arriving: use when the relay last heard from the phone.
            let last = local ?? ((perDay?.last ?? 0) > 0 ? relay("ios") : nil)
            let fresh = last.map { Date().timeIntervalSince($0) < hours * 3600 } ?? false
            return Check(title: title, icon: icon, last: last, state: off ? .off : fresh ? .ok : .bad,
                         perDay: perDay, fix: fix)
        }
        let laptop = coverage?.laptops?.values.compactMap { TTTime.parse($0) }.max()
        return [
            make("App open/close shortcuts", "apps.iphone", latest["open"].map { max($0, latest["close"] ?? $0) } ?? latest["close"],
                 within: 6, count(["open", "close"]),
                 "The two automations (Get Current App, then Log App Opened or Closed) haven't run. In Shortcuts > Automation check both are on and set to Run Immediately. If a banner says TimeTracker is restricted, add it to Screen Time > Always Allowed."),
            make("Lock and unlock", "lock", latest["lockstate"], within: 6, count(["lockstate"]),
                 "Recorded by the app itself whenever it's running. Open TimeTracker once; if it stays red, the app isn't being woken (check location is Always)."),
            make("Location", "location", [latest["loc"], latest["visit"]].compactMap { $0 }.max(), within: 12,
                 count(["loc", "visit"]),
                 "Needs Location set to Always (Status > Setup > Location and motion)."),
            make("Motion", "figure.walk", latest["motion"], within: 12, count(["motion"]),
                 "Needs Motion & Fitness allowed (Status > Setup > Location and motion)."),
            make("Heart rate", "heart", latest["hr"], within: 0.5, count(["hr"]),
                 "Turn on Heart Rate Broadcast in the WHOOP app and keep the strap near the phone, then Status > Setup > Heart rate.",
                 off: !TTHeart.shared.enabled),
            make("TT Safari", "safari", relay("safari"), within: 24,
                 coverage == nil ? nil : days.map { $0?.safari ?? 0 },
                 "Settings > Apps > Safari > Extensions > TT Safari: on, All Websites: Allow. Red is also normal after a day without Safari."),
            make("Laptop (ActivityWatch)", "laptopcomputer", laptop, within: 24, nil,
                 "ActivityWatch on the laptop hasn't synced to the relay. Check its tray icon is running and the laptop has been on."),
            make("Claude transcripts", "bubble.left.and.text.bubble.right", relay("claude"), within: 48,
                 coverage == nil ? nil : days.map { $0?.claude ?? 0 },
                 "The laptop's Claude sync (every 10 minutes) hasn't sent anything. Red is normal if you haven't used Claude on the laptop."),
            make("WHOOP", "heart.text.square", whoopSync, within: 36, nil,
                 "The relay's WHOOP pull hasn't run. It may need reconnecting at the relay's /tt/whoop/connect."),
            make("Relay heard from phone", "antenna.radiowaves.left.and.right", relay("ios"), within: 6, nil,
                 "Uploads aren't reaching the relay. Check the error under Uploads, or tap Upload now."),
        ]
    }
}

private struct CheckRow: View {
    let check: Check
    let days: [TTCoverage.Day?]
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(check.title, systemImage: check.icon)
                Spacer()
                Text(check.state == .off ? "off" : TTTime.ago(check.last))
                    .font(.subheadline).foregroundStyle(.secondary)
                Image(systemName: check.state == .ok ? "checkmark.circle.fill"
                      : check.state == .off ? "minus.circle" : "exclamationmark.circle.fill")
                    .foregroundStyle(check.state == .ok ? Color.green : check.state == .off ? Color.secondary : Color.red)
            }
            if let per = check.perDay {
                HStack(spacing: 3) {
                    ForEach(Array(per.enumerated()), id: \.offset) { _, n in
                        Text(n == 0 ? "–" : n >= 1000 ? "\(n / 1000)k" : "\(n)")
                            .font(.caption2.monospacedDigit())
                            .frame(maxWidth: .infinity, minHeight: 18)
                            .background((n == 0 ? Color.red : Color.green).opacity(n == 0 ? 0.15 : 0.2),
                                        in: RoundedRectangle(cornerRadius: 3))
                    }
                }
                .padding(.leading, 32)
            }
            if open && check.state == .bad {
                Text(check.fix).font(.footnote).foregroundStyle(.secondary).padding(.leading, 32)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { open.toggle() } }
    }
}

private struct SetupRow: View {
    let title: String
    let icon: String
    let ok: Bool?
    init(_ title: String, _ icon: String, ok: Bool?) { self.title = title; self.icon = icon; self.ok = ok }
    var body: some View {
        LabeledContent {
            if let ok {
                Text(ok ? "On" : "Set up").foregroundStyle(ok ? Color.secondary : Color.orange)
            }
        } label: {
            Label(title, systemImage: icon)
        }
    }
}

// MARK: - setup pages

private struct SensorsSetupView: View {
    @State private var tick = 0
    var body: some View {
        Form {
            Section {
                LabeledContent("Location", value: TTSensors.shared.locationStatus)
                LabeledContent("Motion & Fitness", value: TTSensors.shared.motionStatus)
                Button("Allow location and motion") { TTSensors.shared.requestPermissions(); tick += 1 }
            } footer: {
                Text("Choose \"Allow While Using App\", then \"Change to Always Allow\" when iOS asks again. Always is what lets TimeTracker record places and movement while it's closed.")
            }
        }
        .navigationTitle("Location and motion")
        .id(tick)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
    }
}

private struct HeartSetupView: View {
    var body: some View {
        Form {
            Section {
                HeartStatusRows()
            } footer: {
                Text("Turn on Heart Rate Broadcast in the WHOOP app (Device settings), then tap Connect. Every beat is kept on the phone and uploaded like everything else. It reconnects by itself; only force-quitting TimeTracker stops it.")
            }
            Section("Today") { HeartDayChart(day: TTArchive.dayKey(Date())) }
        }
        .navigationTitle("Heart rate")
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

private struct SafariSetupView: View {
    var body: some View {
        Form {
            Section {
                Text("Settings → Apps → Safari → Extensions → TT Safari → on, All Websites: Allow.")
            } footer: {
                Text("The relay and key are built in, so there is nothing to type. If the toggle is greyed out, set Screen Time → Content & Privacy → Web Content to Unrestricted first (you can limit it again after).")
            }
        }
        .navigationTitle("TT Safari")
    }
}

private struct BlockSetupView: View {
    @ObservedObject private var engine = TTBlockEngine.shared
    @State private var testSet = "video"

    var body: some View {
        Form {
            Section {
                LabeledContent("Screen Time", value: engine.authorization)
                if engine.authorization != "approved" {
                    Button("Allow Screen Time access") { Task { await engine.requestAuthorization() } }
                }
            } footer: {
                Text("Blocks always end on their own at their end time, even with the app closed and no network.")
            }
            Section {
                if engine.enrolled.isEmpty { Text("None yet.").foregroundStyle(.secondary) }
                ForEach(engine.enrolled) { d in
                    LabeledContent(d.name, value: d.scopes.joined(separator: ", "))
                        .swipeActions { Button("Remove", role: .destructive) { engine.remove(d) } }
                }
            } header: {
                Text("Deciders")
            } footer: {
                Text("Only approved deciders can block. Their commands are checked against their key on this phone. Swipe to remove one.")
            }
            Section {
                LabeledContent("Inbox checked", value: engine.lastFetch.map { TTTime.ago($0) } ?? "never")
                if !engine.lastError.isEmpty { Text(engine.lastError).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("Try it") {
                Picker("Set", selection: $testSet) {
                    ForEach(engine.sets.keys.sorted().filter { $0 != TTBlockSet.essentials }, id: \.self) { Text($0) }
                }
                Button("Block \(testSet) for 15 minutes") { engine.manualBlock(sets: [testSet], minutes: 15) }
            }
        }
        .navigationTitle("Screen Time")
        .onAppear { engine.wake() }
    }
}

private struct WatchSetupView: View {
    var body: some View {
        Form {
            Section {
                WatchStatusRows()
                LabeledContent("Extra copies told to stop", value: "\(TTWatchGuard.stopsSent)")
            } footer: {
                Text("Optional, and only ever started by hand. The open/close automations are just Get Current App, then Log App Opened (or Closed); an automation that runs TT Watch fails with \"took too long to run\".")
            }
        }
        .navigationTitle("TT Watch")
    }
}

struct WatchStatusRows: View {
    @State private var tick = 0

    var body: some View {
        let alive = TTWatchGuard.looksAlive
        Group {
            LabeledContent("Status") {
                Label(alive ? "Running" : "Not running", systemImage: alive ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(alive ? .green : .secondary)
            }
            LabeledContent("Last line", value: TTTime.ago(TTWatchGuard.lastHeard))
            if !TTWatchGuard.lastRun.isEmpty {
                LabeledContent("Run", value: TTWatchGuard.lastRun + (TTWatchGuard.lastEnded ? " (ended)" : ""))
            }
            Link(destination: TTWatchGuard.restartURL) {
                Label("Start TT Watch now", systemImage: "play.circle")
            }
        }
        .id(tick)
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
    }
}

private struct RelaySetupView: View {
    @State private var relay = TTSettings.relayURL
    @State private var device = TTSettings.deviceName

    var body: some View {
        Form {
            Section {
                TextField("https://<relay>/tt/ingest?key=…", text: $relay, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                    .onChange(of: relay) { _, v in TTSettings.relayURL = v }
            } header: {
                Text("Relay")
            } footer: {
                Text("Built into the app. Only change it if the relay moves.")
            }
            Section("Device name") {
                TextField("Device name", text: $device)
                    .onChange(of: device) { _, v in TTSettings.deviceName = v }
            }
        }
        .navigationTitle("Relay")
    }
}

// MARK: - debug: lines per day

private struct CoverageView: View {
    let coverage: TTCoverage?

    var body: some View {
        List {
            if let coverage {
                Section {
                    ForEach(coverage.days.sorted { $0.day > $1.day }) { CoverageRow(cov: $0) }
                } footer: {
                    Text("What the relay received from the phone and TT Safari each day. Red is zero.")
                }
                if !coverage.watch_runs.isEmpty {
                    Section("TT Watch runs") {
                        ForEach(coverage.watch_runs.reversed()) { WatchRunRow(run: $0) }
                    }
                }
            } else {
                Text("The relay didn't answer.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Lines per day")
    }
}

private struct CoverageRow: View {
    let cov: TTCoverage.Day
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(DayTitle.title(cov.day)).font(.headline)
            HStack(spacing: 10) {
                Chip("apps", (cov.ios["open"] ?? 0) + (cov.ios["close"] ?? 0))
                Chip("lock", cov.ios["lockstate"] ?? 0)
                Chip("gps", (cov.ios["loc"] ?? 0) + (cov.ios["visit"] ?? 0))
                Chip("motion", cov.ios["motion"] ?? 0)
                Chip("hr", cov.ios["hr"] ?? 0)
                Chip("safari", cov.safari)
                Chip("claude", cov.claude ?? 0)
            }
            .font(.caption)
        }
    }
}

private struct Chip: View {
    let label: String
    let n: Int
    init(_ label: String, _ n: Int) { self.label = label; self.n = n }
    var body: some View {
        VStack(spacing: 0) {
            Text("\(n)").monospacedDigit().foregroundStyle(n == 0 ? .red : .primary)
            Text(label).foregroundStyle(.secondary)
        }
    }
}

private struct WatchRunRow: View {
    let run: TTCoverage.Run
    var body: some View {
        let first = TTTime.parse(run.first), last = TTTime.parse(run.last)
        VStack(alignment: .leading, spacing: 2) {
            Text("\(first?.formatted(date: .abbreviated, time: .shortened) ?? run.first) to \(TTTime.clock(last))")
            Text("\(String(format: "%.1f", run.hours)) h · \(run.lines) lines\(run.ended ? " · reached its end" : "")")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

enum DayTitle {
    static func title(_ day: String) -> String {
        guard let d = TTArchive.date(ofDay: day) else { return day }
        if Calendar.current.isDateInToday(d) { return "Today" }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }
}
