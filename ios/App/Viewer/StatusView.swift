// The "Status" tab: is everything still recording, and is it reaching the
// relay? Every one-time setting (permissions, heart rate, Safari, blocking
// deciders, the relay, TT Watch) is one tap down, and so are the debug views.

import Charts
import SwiftUI

struct StatusView: View {
    @ObservedObject private var engine = TTBlockEngine.shared
    @State private var latest: [String: Date] = [:]
    @State private var coverage: TTCoverage?
    @State private var relayError: String?
    @State private var pending = 0
    /// What this phone records itself, by line kind, and how stale is too stale.
    private static let sources: [(title: String, icon: String, kinds: [String], staleAfter: TimeInterval)] = [
        ("App switches", "apps.iphone", ["open", "close"], 6 * 3600),
        ("Lock and unlock", "lock", ["lockstate"], 6 * 3600),
        ("Location", "location", ["loc", "visit"], 12 * 3600),
        ("Motion", "figure.walk", ["motion"], 12 * 3600),
        ("Heart rate", "heart", ["hr"], 30 * 60),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Self.sources, id: \.title) { s in
                        let last = s.kinds.compactMap { latest[$0] }.max()
                        SourceRow(title: s.title, icon: s.icon, last: last,
                                  ok: last.map { Date().timeIntervalSince($0) < s.staleAfter })
                    }
                } header: {
                    Text("Recording on this phone")
                } footer: {
                    Text("Red means nothing new for a while. Heart rate needs the strap nearby with Heart Rate Broadcast on.")
                }

                Section {
                    LabeledContent("Waiting to upload", value: "\(pending) lines")
                    LabeledContent("Last upload", value: TTTime.ago(TTSettings.lastUploadOK))
                    if !TTSettings.lastError.isEmpty {
                        Text(TTSettings.lastError).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let last = coverage?.last_received {
                        ForEach(last.keys.sorted(), id: \.self) { k in
                            LabeledContent("Relay heard from \(k == "ios" ? "phone" : k)",
                                           value: TTTime.ago(TTTime.parse(last[k])))
                        }
                    }
                    if let relayError { Text(relayError).font(.footnote).foregroundStyle(.secondary) }
                    Button("Upload now") { Task { await TTLog.shared.flush(); await refresh() } }
                } header: {
                    Text("Relay")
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
                        SetupRow("Screen Time and deciders", "hand.raised", ok: engine.authorization == "approved")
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
            coverage = try await TTRelayClient.fromSettings()
                .decode(TTCoverage.self, "tt/coverage", ["days": "8", "tz": TimeZone.current.identifier])
            relayError = nil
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

private struct SourceRow: View {
    let title: String
    let icon: String
    let last: Date?
    let ok: Bool?
    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Text(TTTime.ago(last))
                Image(systemName: ok == true ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(ok == true ? .green : .red)
            }
        } label: {
            Label(title, systemImage: icon)
        }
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
                Text(ok ? "On" : "Needs setup").foregroundStyle(ok ? Color.secondary : Color.orange)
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
