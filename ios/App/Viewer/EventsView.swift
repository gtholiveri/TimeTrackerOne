// The day as events, the Day tab's timeline: "Lifted", "Went to CVS
// Pharmacy", "Researched road bikes", "Played MTGO", in order. The relay's
// LLM groups and names them (GET /tt/events); the app asks for a fresh set
// when today's is over 40 minutes old. Without one (offline, no LLM) the
// events are built here from what the day already loaded: sleep, workouts,
// places, Claude sittings and screen stretches. Tap an event for what was in it.

import SwiftUI

struct DayEvent: Decodable, Identifiable, Hashable {
    let start: String
    let end: String
    let kind: String
    let title: String
    let detail: String
    var id: String { start + title }
    var startDate: Date? { TTTime.parse(start) }
    var endDate: Date? { TTTime.parse(end) }

    var icon: String {
        switch kind {
        case "sleep": return "moon.zzz"
        case "workout": return "dumbbell"
        case "place": return "mappin.and.ellipse"
        case "travel": return "figure.walk"
        case "claude": return "bubble.left.and.text.bubble.right"
        case "work": return "laptopcomputer"
        case "study": return "book"
        case "browse": return "safari"
        case "game": return "gamecontroller"
        case "media": return "play.tv"
        case "social": return "message"
        case "chores": return "checklist"
        default: return "circle"
        }
    }

    var color: Color {
        switch kind {
        case "sleep": return .indigo
        case "workout": return .orange
        case "place", "travel": return .teal
        case "claude", "work", "study": return .blue
        case "game", "media": return .pink
        case "social": return .green
        default: return .gray
        }
    }
}

struct DayEvents: Decodable {
    let day: String
    let created: String?
    let model: String?
    let events: [DayEvent]
}

struct EventsSection: View {
    let day: String
    let data: FusedDay
    @State private var events: [DayEvent] = []
    @State private var created: Date?
    @State private var updating = false
    @State private var error: String?

    var body: some View {
        Section {
            let shown = events.isEmpty ? Self.fallback(data) : events
            if shown.isEmpty {
                Text(updating ? "Working out what happened…" : "Nothing recorded for this day yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(shown) { e in
                NavigationLink { EventDetailView(event: e, data: data) } label: { EventRow(event: e) }
            }
            if updating && !shown.isEmpty {
                Label("Updating…", systemImage: "arrow.triangle.2.circlepath").font(.footnote).foregroundStyle(.secondary)
            } else if !updating {
                Button("Update now") { Task { await refresh() } }.font(.footnote)
            }
        } header: {
            Text("What happened")
        } footer: {
            if let error {
                Text(error)
            } else if events.isEmpty && !Self.fallback(data).isEmpty {
                Text("A rough list from the raw data until the named one is ready.")
            } else if let created {
                Text("Grouped and named \(TTTime.ago(created)).")
            }
        }
        .task(id: day) { await load() }
    }

    private func load() async {
        events = []
        created = nil
        error = nil
        guard let client = try? TTRelayClient.fromSettings() else { return }
        if let got = try? await client.decode(DayEvents.self, "tt/events", ["day": day]) {
            events = got.events
            created = TTTime.parse(got.created)
        }
        // Today's: remake once it's 40 minutes old. Past days: make once if missing.
        let isToday = day == TTArchive.dayKey(Date())
        if events.isEmpty || (isToday && Date().timeIntervalSince(created ?? .distantPast) > 40 * 60) {
            await refresh()
        }
    }

    private func refresh() async {
        updating = true
        defer { updating = false }
        do {
            let got = try await TTRelayClient.fromSettings()
                .decode(DayEvents.self, "tt/events", ["day": day, "refresh": "1"], timeout: 150)
            events = got.events
            created = TTTime.parse(got.created)
            error = nil
        } catch {
            if case TTRelayClient.Failure.http(404, _) = error {
                self.error = "The relay doesn't name events yet (it needs updating)."
            } else {
                self.error = "Couldn't name the events: \(error.localizedDescription)"
            }
        }
    }

    /// Events from the loaded data alone: sleep, workouts, places, Claude sittings, trips.
    static func fallback(_ d: FusedDay) -> [DayEvent] {
        var out: [DayEvent] = []
        func add(_ a: Date, _ b: Date, _ kind: String, _ title: String, _ detail: String) {
            out.append(DayEvent(start: TTTime.iso(a), end: TTTime.iso(b), kind: kind, title: title, detail: detail))
        }
        for b in d.bars {
            switch b.lane {
            case "Sleep": add(b.start, b.end, "sleep", b.title, b.detail)
            case "Workout": add(b.start, b.end, "workout", b.title, b.detail)
            case "Places": add(b.start, b.end, "place", "At a place", b.detail)
            case "Claude": add(b.start, b.end, "claude", b.title, b.detail)
            case "Moving" where b.end.timeIntervalSince(b.start) >= 300:
                add(b.start, b.end, "travel", b.title, b.detail)
            default: break
            }
        }
        return out.sorted { $0.start < $1.start }
    }
}

private struct EventRow: View {
    let event: DayEvent
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: event.icon)
                .foregroundStyle(event.color)
                .frame(width: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(event.title).font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(TTTime.clock(event.startDate)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !event.detail.isEmpty {
                    Text(event.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let a = event.startDate, let b = event.endDate, b.timeIntervalSince(a) >= 60 {
                    Text("\(TTTime.clock(a))–\(TTTime.clock(b)) · \(TTTime.duration(b.timeIntervalSince(a)))")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// What was in one event: the screen stretches, Claude sittings, places and movement inside its time.
struct EventDetailView: View {
    let event: DayEvent
    let data: FusedDay
    @State private var segments: [TTSegment] = []
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        let a = event.startDate ?? Date(), b = event.endDate ?? a
        List {
            Section {
                Label(event.title, systemImage: event.icon).font(.headline).foregroundStyle(event.color)
                if !event.detail.isEmpty { Text(event.detail).font(.subheadline) }
                Text("\(TTTime.clock(a))–\(TTTime.clock(b)) · \(TTTime.duration(b.timeIntervalSince(a)))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            let claude = data.claude.filter { overlaps($0.startDate, $0.endDate, a, b) }
            if !claude.isEmpty {
                Section("In Claude") { ForEach(claude) { ClaudeBlockRow(block: $0) } }
            }
            let around = data.bars.filter { ["Places", "Moving", "Sleep", "Workout"].contains($0.lane) && overlaps($0.start, $0.end, a, b) }
            if !around.isEmpty {
                Section("Where and moving") {
                    ForEach(around) { bar in
                        LabeledContent(bar.title, value: "\(TTTime.clock(bar.start))–\(TTTime.clock(bar.end))")
                    }
                }
            }
            Section {
                if segments.isEmpty {
                    Text(loading ? "Loading…" : error ?? "No screen time in this stretch.").foregroundStyle(.secondary)
                }
                ForEach(segments) { s in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("\(TTTime.clock(s.startDate))–\(TTTime.clock(s.endDate))").font(.caption.monospacedDigit())
                            Spacer()
                            Text(TTTime.duration(s.seconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text([s.app, s.domain].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.subheadline).lineLimit(1)
                        if let t = s.title, !t.isEmpty { Text(t).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    }
                }
            } header: {
                Text("On screens")
            }
        }
        .navigationTitle(TTTime.clock(a))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            loading = true
            defer { loading = false }
            do {
                let q = ["start": TTTime.iso(a), "end": TTTime.iso(max(b, a.addingTimeInterval(60))),
                         "tz": TimeZone.current.identifier, "view": "attention", "min_seconds": "20"]
                segments = try await TTRelayClient.fromSettings().decode(TTActivity.self, "tt/activity", q).segments
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func overlaps(_ s: Date?, _ e: Date?, _ a: Date, _ b: Date) -> Bool {
        guard let s, let e else { return false }
        return s < b && e > a
    }
}
