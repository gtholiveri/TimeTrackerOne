// The "Day" tab: how one day went. First the verdict (time on screens,
// compared with the week before), then what happened as named events, the
// story and where the time went. Everything else about the day is one tap down, and all
// of it follows the day picked here (the Trends tab can pick it too).

import Charts
import SwiftUI

struct FusedDayView: View {
    @Binding var day: String
    @State private var data = FusedDay.empty
    @State private var loading = false

    var body: some View {
        NavigationStack {
            List {
                Section { DayPicker(day: $day) }
                VerdictSection(data: data)
                EventsSection(day: day, data: data)
                StorySection(day: day, stories: $data.stories)
                if let sum = data.summary { WhereItWentSection(sum: sum) }
                details
                if !data.errors.isEmpty {
                    Section("Couldn't load") {
                        ForEach(data.errors, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle(DayTitle.title(day))
            .overlay { if loading && data.isEmpty { ProgressView() } }
            .refreshable { await load() }
            .task(id: day) { await load() }
        }
    }

    /// One row per kind of detail, each with its headline number.
    @ViewBuilder private var details: some View {
        Section("Details") {
            NavigationLink { LanesView(data: data) } label: {
                DetailRow("Every source on one timeline", "calendar.day.timeline.left", nil)
            }
            NavigationLink { TimelineView(day: day) } label: {
                DetailRow("Every stretch of activity", "list.bullet.rectangle",
                          data.summary.map { TTTime.duration($0.attention_seconds) })
            }
            if !data.claude.isEmpty {
                NavigationLink { ClaudeListView(blocks: data.claude, title: DayTitle.title(day)) } label: {
                    DetailRow("In Claude", "bubble.left.and.text.bubble.right",
                              "\(data.claude.count) · \(TTTime.duration(data.claude.reduce(0) { $0 + $1.seconds }))")
                }
            }
            NavigationLink { MapDayView(day: day) } label: {
                DetailRow("Places and route", "map", data.visits.isEmpty ? nil : "\(data.visits.count) places")
            }
            NavigationLink { MotionView(day: day) } label: {
                DetailRow("Moving", "figure.walk", data.moving > 0 ? TTTime.duration(data.moving) : nil)
            }
            NavigationLink { BodyDayView(day: day, whoop: data.whoop) } label: {
                DetailRow("Heart and sleep", "heart", data.recovery.map { "recovery \(Int($0))%" })
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        // Look up names for the day's places alongside (new spots only; the names reach the
        // relay with the next upload, for the next naming of the events).
        async let naming: Void = TTPlaces.nameVisits(day: day)
        data = await FusedDay.load(day)
        await naming
    }
}

/// The lanes chart (screen per device, Claude, places, moving, sleep, workouts) on its own page.
private struct LanesView: View {
    let data: FusedDay
    @State private var picked: FusedDay.Bar?
    var body: some View {
        List {
            Section {
                LanesChart(data: data, picked: $picked)
                if let b = picked { PickedBar(bar: b) }
            } footer: {
                Text("Tap a bar for what it was.")
            }
        }
        .navigationTitle("Timeline")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DetailRow: View {
    let title: String
    let icon: String
    let value: String?
    init(_ title: String, _ icon: String, _ value: String?) { self.title = title; self.icon = icon; self.value = value }
    var body: some View {
        LabeledContent { Text(value ?? "") } label: { Label(title, systemImage: icon) }
    }
}

// MARK: - the verdict

/// How a day's screen time is split for the bars: by rating (productive,
/// neutral, distracting) once the relay's categories rate a real share of it,
/// otherwise by device, so the bars never come out one flat colour.
struct Split {
    struct Part: Identifiable {
        let key: String
        let label: String
        let color: Color
        let seconds: Double
        var id: String { key }
    }

    let rated: Bool

    /// Rated when at least a tenth of all the time in these days is productive or distracting.
    init(_ days: [TTSummary.Day]) {
        let total = days.reduce(0) { $0 + $1.attention_seconds }
        let r = days.reduce(0) { $0 + ($1.by_rating["productive"] ?? 0) + ($1.by_rating["distracting"] ?? 0) }
        rated = total > 0 && r / total >= 0.1
    }

    private static let ratings: [(String, String, Color)] = [
        ("productive", "Productive", .green), ("neutral", "Neutral", .blue),
        ("distracting", "Distracting", .red), ("", "Unrated", .gray)]
    private static let devices: [(String, String, Color)] = [
        ("desktop", "Laptop", .indigo), ("phone", "Phone", .orange), ("", "Other", .gray)]

    var legend: [(key: String, label: String, color: Color)] { (rated ? Self.ratings : Self.devices).map { ($0.0, $0.1, $0.2) } }

    func parts(_ d: TTSummary.Day) -> [Part] {
        let table = rated ? Self.ratings : Self.devices
        let source = rated ? d.by_rating : d.by_device_kind
        var folded: [String: Double] = [:]
        for (k, v) in source { folded[table.contains { $0.0 == k } ? k : "", default: 0] += v }
        return table.compactMap { k, label, color in
            folded[k].flatMap { $0 > 0 ? Part(key: k, label: label, color: color, seconds: $0) : nil }
        }
    }

    /// The two rows compared against the baseline: (label, key, more is good?).
    var compared: [(label: String, key: String, upIsGood: Bool?)] {
        rated ? [("Productive", "productive", true), ("Distracting", "distracting", false)]
              : [("Laptop", "desktop", nil), ("Phone", "phone", false)]
    }

    func seconds(_ d: TTSummary.Day, _ key: String) -> Double {
        (rated ? d.by_rating : d.by_device_kind)[key] ?? 0
    }

    /// Average seconds per day for each compared key.
    func average(_ days: [TTSummary.Day]) -> [String: Double] {
        let used = days.filter { $0.attention_seconds > 0 }
        guard !used.isEmpty else { return [:] }
        var out: [String: Double] = [:]
        for c in compared { out[c.key] = used.reduce(0) { $0 + seconds($1, c.key) } / Double(used.count) }
        return out
    }

    var note: String {
        rated ? "Green productive, blue neutral, red distracting."
              : "Split by device: the relay's categories don't rate apps yet, so there's no productive or distracting split."
    }
}

/// The day's time as one bar, its key numbers, and how it compares with the
/// seven days before.
private struct VerdictSection: View {
    let data: FusedDay

    var body: some View {
        if let s = data.summary {
            let split = data.split
            let parts = split.parts(s)
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(TTTime.duration(s.attention_seconds)).font(.largeTitle.bold().monospacedDigit())
                        Text("on screens").foregroundStyle(.secondary)
                    }
                    SplitBar(parts: parts, total: s.attention_seconds)
                    // The legend, unless the rows below already name each part.
                    if split.rated || data.baseline.isEmpty {
                    HStack(spacing: 14) {
                        ForEach(parts.filter { $0.seconds >= 60 }) { p in
                            HStack(spacing: 4) {
                                Circle().fill(p.color).frame(width: 8, height: 8)
                                Text("\(p.label) \(TTTime.duration(p.seconds))")
                            }
                        }
                    }
                    .font(.caption.monospacedDigit())
                    }
                }
                .padding(.vertical, 4)
                ForEach(split.compared, id: \.key) { c in
                    if let b = data.baseline[c.key] {
                        Compare(c.label, split.seconds(s, c.key), b, upIsGood: c.upIsGood)
                    }
                }
                LabeledContent("Phone unlocks", value: "\(s.phone_unlocks)")
                if split.rated {
                    LabeledContent("Longest focus", value: TTTime.duration(s.longest_productive_streak_seconds))
                }
                if let a = TTTime.parse(s.first_active), let e = TTTime.parse(s.last_active) {
                    LabeledContent("Active", value: "\(TTTime.clock(a)) to \(TTTime.clock(e))")
                }
                if let h = data.sleepHours {
                    LabeledContent("Slept", value: TTTime.duration(h * 3600))
                }
            } footer: {
                Text((data.baseline.isEmpty ? "" : "Arrows compare with the average of the 7 days before. ")
                     + (split.rated ? "" : split.note))
            }
        } else if !data.errors.isEmpty || !data.bars.isEmpty {
            Section { Text("No screen time for this day.").foregroundStyle(.secondary) }
        }
    }
}

struct SplitBar: View {
    let parts: [Split.Part]
    let total: Double
    var body: some View {
        GeometryReader { g in
            HStack(spacing: 1) {
                ForEach(parts) { p in
                    if total > 0 {
                        Rectangle().fill(p.color).frame(width: max(1, g.size.width * p.seconds / total))
                    }
                }
            }
        }
        .frame(height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// "Distracting  2h 10m  ↑ 40m" against a baseline.
struct Compare: View {
    let title: String
    let value: Double
    let base: Double
    /// nil: neither direction is good or bad, so the arrow stays grey.
    let upIsGood: Bool?
    init(_ title: String, _ value: Double, _ base: Double, upIsGood: Bool?) {
        self.title = title; self.value = value; self.base = base; self.upIsGood = upIsGood
    }
    var body: some View {
        let d = value - base
        LabeledContent(title) {
            HStack(spacing: 6) {
                Text(TTTime.duration(value)).monospacedDigit()
                if abs(d) >= 300 {
                    let tint: Color = upIsGood.map { (d > 0) == $0 ? .green : .red } ?? .secondary
                    Delta(text: TTTime.duration(abs(d)), up: d > 0, tint: tint)
                } else {
                    Text("as usual").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Names and durations as plain horizontal bars: the name on the left, the
/// bar scaled to the largest, the duration after it. (Swift Charts drew the
/// names over the bars, half a row off.)
struct BarList: View {
    let items: [TTNamed]
    var color: Color = .accentColor

    var body: some View {
        let top = items.map(\.seconds).max() ?? 1
        VStack(spacing: 8) {
            ForEach(items) { item in
                HStack(spacing: 8) {
                    Text(item.name.isEmpty ? "?" : item.name.replacingOccurrences(of: ".exe", with: ""))
                        .font(.subheadline).lineLimit(1).truncationMode(.middle)
                        .frame(width: 112, alignment: .leading)
                    GeometryReader { g in
                        Capsule().fill(color)
                            .frame(width: max(3, g.size.width * item.seconds / max(top, 1)), height: 10)
                            .frame(maxHeight: .infinity)
                    }
                    .frame(height: 18)
                    Text(TTTime.duration(item.seconds))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// "↑ 40m": an arrow and an amount, small. (A Label here lays out as its own row.)
struct Delta: View {
    let text: String
    let up: Bool
    let tint: Color
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: up ? "arrow.up" : "arrow.down")
            Text(text)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(tint)
    }
}

/// Top categories, apps or sites, as bars.
private struct WhereItWentSection: View {
    enum By: String, CaseIterable { case categories = "Categories", apps = "Apps", sites = "Sites" }
    let sum: TTSummary.Day
    @State private var by: By

    /// Opens on apps while the relay leaves most time uncategorized.
    init(sum: TTSummary.Day) {
        self.sum = sum
        let unc = sum.by_top_category.first { $0.name == "Uncategorized" || $0.name.isEmpty }?.seconds ?? 0
        _by = State(initialValue: unc > sum.attention_seconds / 2 ? .apps : .categories)
    }

    var body: some View {
        let items: [TTNamed] = switch by {
        case .categories: sum.by_top_category
        case .apps: sum.top_apps
        case .sites: sum.top_domains
        }
        Section("Where it went") {
            Picker("By", selection: $by) { ForEach(By.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented)
            let top = Array(items.filter { $0.seconds >= 60 }.prefix(8))
            if top.isEmpty {
                Text("Nothing yet.").foregroundStyle(.secondary)
            } else {
                BarList(items: top)
            }
        }
    }
}

// MARK: - one tap down

struct ClaudeListView: View {
    let blocks: [ClaudeBlock]
    let title: String
    var body: some View {
        List { ForEach(blocks) { ClaudeBlockRow(block: $0) } }
            .navigationTitle("In Claude")
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct BodyDayView: View {
    let day: String
    let whoop: [[String: Any]]
    var body: some View {
        List {
            Section("Heart rate (this phone)") { HeartDayChart(day: day) }
            Section("WHOOP") {
                if whoop.isEmpty {
                    Text("No WHOOP records for this day.").foregroundStyle(.secondary)
                } else {
                    WhoopDayRow(records: whoop)
                }
            }
        }
        .navigationTitle("Body")
    }
}

// MARK: - the data

struct FusedDay {
    struct Bar: Identifiable {
        let lane: String
        let start: Date
        let end: Date
        let color: Color
        let title: String
        let detail: String
        let id = UUID()
    }

    struct Visit: Identifiable {
        let start: Date
        let end: Date
        let open: Bool
        let lat: String?
        let lon: String?
        var id: Date { start }
        var mapsURL: URL? {
            guard let lat, let lon else { return nil }
            return URL(string: "https://maps.apple.com/?ll=\(lat),\(lon)&q=Visit")
        }
    }

    var dayStart: Date
    var dayEnd: Date
    var bars: [Bar] = []
    var claude: [ClaudeBlock] = []
    var whoop: [[String: Any]] = []
    var visits: [Visit] = []
    var stories: [DayStory] = []
    var summary: TTSummary.Day?
    /// How the bars split, decided over this day and the week before.
    var split = Split([])
    /// Average seconds per day of split.compared's keys over the 7 days before (3+ days of data).
    var baseline: [String: Double] = [:]
    var moving = 0.0
    var errors: [String] = []

    /// WHOOP records that count for this day (they end on it: last night's sleep, this morning's recovery).
    private var whoopOfDay: [[String: Any]] {
        whoop.filter { Whoop.when($0).map { $0 >= dayStart && $0 < dayEnd } ?? false }
    }
    var recovery: Double? { whoopOfDay.compactMap(Whoop.recovery).first }
    var sleepHours: Double? { whoopOfDay.compactMap(Whoop.sleepHours).max() }

    static let empty = FusedDay(dayStart: Date(), dayEnd: Date())
    var isEmpty: Bool { bars.isEmpty && claude.isEmpty && whoop.isEmpty && summary == nil }

    /// The lanes, top to bottom; a lane only shows when it has something.
    static let laneOrder = ["Phone", "Laptop", "Other", "Claude", "Places", "Moving", "Sleep", "Workout"]
    var lanes: [String] { Self.laneOrder.filter { l in bars.contains { $0.lane == l } } }

    static func load(_ day: String) async -> FusedDay {
        let (start, end) = DayLines.dayBounds(day)
        var out = FusedDay(dayStart: start, dayEnd: end)
        let stop = min(end, Date())
        let client: TTRelayClient
        do { client = try TTRelayClient.fromSettings() } catch {
            out.errors = [error.localizedDescription]
            return out
        }
        let range = ["start": TTTime.iso(start), "end": TTTime.iso(end), "tz": TimeZone.current.identifier]
        let daysBack = max(2, Int(Date().timeIntervalSince(start) / 86400) + 2)

        async let act = client.decode(TTActivity.self, "tt/activity", range.merging(["view": "devices", "min_seconds": "30"]) { $1 })
        async let blocks = client.decode(ClaudeBlocks.self, "tt/claude/blocks", range)
        async let whoopAll = client.json("tt/whoop", ["days": "\(daysBack)"])
        async let phone = DayLines.load(day, kinds: ["visit", "motion"])
        async let story = client.decode(DayStories.self, "tt/story", ["day": day])
        let weekBefore = TTArchive.dayKey(Calendar.current.date(byAdding: .day, value: -7, to: start)!)
        async let sums = client.decode(TTSummary.self, "tt/summary",
                                       ["start": weekBefore, "end": day, "tz": TimeZone.current.identifier, "top": "10"])

        do {
            let all = try await sums.days
            out.summary = all.first { $0.day == day }
            out.split = Split(all)
            let before = all.filter { $0.day < day && $0.attention_seconds > 0 }
            if before.count >= 3 { out.baseline = out.split.average(before) }
        } catch { out.errors.append("Screen time totals: \(error.localizedDescription)") }

        do { out.stories = try await story.stories } catch { out.errors.append("Story: \(error.localizedDescription)") }

        // Screen time per device.
        do {
            for s in try await act.segments {
                guard let a = s.startDate, let b = s.endDate else { continue }
                let lane = lane(of: s)
                out.bars.append(Bar(lane: lane, start: a, end: b, color: color(rating: s.rating),
                                    title: name(of: s), detail: [s.category, s.device].compactMap { $0 }.joined(separator: " · ")))
            }
        } catch { out.errors.append("Screen time: \(error.localizedDescription)") }

        // Claude.
        do {
            out.claude = try await blocks.blocks
            for b in out.claude {
                guard let a = b.startDate, let e = b.endDate else { continue }
                out.bars.append(Bar(lane: "Claude", start: a, end: e, color: color(kind: b.kind),
                                    title: b.label ?? "Claude", detail: b.summary ?? b.kind ?? ""))
            }
        } catch { out.errors.append("Claude: \(error.localizedDescription)") }

        // WHOOP: what overlaps the day.
        do {
            let all = try await whoopAll as? [[String: Any]] ?? []
            out.whoop = all.filter { r in
                let a = TTTime.parse(r["start"] as? String), e = TTTime.parse(r["end"] as? String)
                if let a, let e { return a < end && e > start }
                return Whoop.when(r).map { $0 >= start && $0 < end } ?? false
            }
            for r in out.whoop {
                guard let a = TTTime.parse(r["start"] as? String), let e = TTTime.parse(r["end"] as? String) else { continue }
                switch r["kind"] as? String {
                case "sleep":
                    let nap = (r["nap"] as? Bool) == true
                    let perf = (r["score"] as? [String: Any])?["sleep_performance_percentage"] as? Double
                    out.bars.append(Bar(lane: "Sleep", start: a, end: e, color: .indigo, title: nap ? "Nap" : "Sleep",
                                        detail: perf.map { "performance \(Int($0))%" } ?? ""))
                case "workout":
                    out.bars.append(Bar(lane: "Workout", start: a, end: e, color: .orange,
                                        title: ((r["sport_name"] as? String) ?? "Workout").capitalized, detail: ""))
                default: break
                }
            }
        } catch { out.errors.append("WHOOP: \(error.localizedDescription)") }

        // Phone lines: places and motion.
        let lines = await phone
        if let e = lines.relayError { out.errors.append("Phone lines from this phone only (relay: \(e))") }
        for v in lines.of(["visit"]) {
            guard let a = TTTime.parse(v["arrive"]) else { continue }
            let open = v["depart"] == "-" || v["depart"] == nil
            let d = open ? stop : (TTTime.parse(v["depart"]) ?? stop)
            guard d > start, a < end else { continue }
            out.visits.append(Visit(start: max(a, start), end: min(d, end), open: open, lat: v["lat"], lon: v["lon"]))
        }
        // A visit can be logged twice (arrival, then departure): keep the most complete one per arrival.
        out.visits = Dictionary(grouping: out.visits, by: \.start).values
            .compactMap { $0.min { a, b in !a.open && b.open } }.sorted { $0.start < $1.start }
        for v in out.visits {
            out.bars.append(Bar(lane: "Places", start: v.start, end: v.end, color: .teal, title: "At a place",
                                detail: TTTime.duration(v.end.timeIntervalSince(v.start))))
        }

        let motion = lines.of(["motion"]).filter { $0.date != nil }
        for (i, m) in motion.enumerated() {
            let a = m.date!, e = i + 1 < motion.count ? motion[i + 1].date! : max(stop, a)
            let what = m["activity"] ?? "?"
            guard !["stationary", "unknown", "?"].contains(what) else { continue }
            out.moving += e.timeIntervalSince(a)
            out.bars.append(Bar(lane: "Moving", start: a, end: e, color: color(motion: what), title: what.capitalized,
                                detail: "\(m["conf"] ?? "?") confidence"))
        }

        return out
    }

    private static func lane(of s: TTSegment) -> String {
        let text = "\(s.kind ?? "") \(s.device ?? "")".lowercased()
        if text.contains("phone") || text.contains("ios") { return "Phone" }
        if text.contains("desktop") || text.contains("laptop") || text.contains("window") || text.contains("mac") { return "Laptop" }
        return "Other"
    }

    private static func name(of s: TTSegment) -> String {
        if let d = s.domain, !d.isEmpty { return d }
        if let a = s.app, !a.isEmpty { return a }
        return s.title ?? "?"
    }

    static func color(rating: String?) -> Color {
        switch rating {
        case "productive": return .green
        case "distracting": return .red
        case "neutral": return .blue
        default: return .gray
        }
    }

    static func color(kind: String?) -> Color {
        switch kind {
        case "building", "writing", "learning", "research": return .green
        case "debugging", "planning", "admin": return .blue
        case "tinkering", "venting": return .red
        default: return .purple
        }
    }

    private static func color(motion: String) -> Color {
        switch motion {
        case "walking", "running", "cycling": return .mint
        case "automotive": return .brown
        default: return .secondary
        }
    }
}

// MARK: - Claude blocks (GET /tt/claude/blocks)

struct ClaudeBlocks: Decodable {
    let blocks: [ClaudeBlock]
}

struct ClaudeBlock: Decodable, Identifiable {
    struct Session: Decodable, Hashable {
        let title: String?
        let surface: String?
        let you: Int
        let claude: Int
    }
    struct Typed: Decodable, Hashable {
        let ts: String
        let session: String?
        let text: String
    }
    let start: String
    let end: String
    let seconds: Double
    let devices: [String: Double]?
    let sessions: [Session]
    let typed: [Typed]
    /// "project: goal", or an older free-form label.
    let label: String?
    let project: String?
    let goal: String?
    let summary: String?
    let kind: String?
    /// productive, mixed, unproductive or unclear.
    let verdict: String?
    var id: String { start }
    var startDate: Date? { TTTime.parse(start) }
    var endDate: Date? { TTTime.parse(end) }
}

struct ClaudeBlockRow: View {
    let block: ClaudeBlock
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(TTTime.clock(block.startDate))–\(TTTime.clock(block.endDate))").font(.caption.monospacedDigit())
                if let k = block.kind {
                    Text(k).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 1)
                        .background(FusedDay.color(kind: k).opacity(0.2), in: Capsule())
                }
                if let v = block.verdict {
                    Text(v).font(.caption2)
                        .foregroundStyle(v == "productive" ? Color.green : v == "unproductive" ? Color.red : Color.secondary)
                }
                Spacer()
                Text(TTTime.duration(block.seconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let p = block.project, let g = block.goal {
                (Text(p).bold() + Text(" · " + g)).font(.headline)
            } else {
                Text(block.label ?? (block.typed.isEmpty ? "Nothing typed" : "Not labeled yet")).font(.headline)
            }
            if let s = block.summary, !s.isEmpty { Text(s).font(.subheadline) }
            let titles = block.sessions.compactMap(\.title).filter { !$0.isEmpty }
            if !titles.isEmpty {
                Text(titles.prefix(4).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if !block.typed.isEmpty {
                DisclosureGroup("What you typed (\(block.typed.count))", isExpanded: $open) {
                    ForEach(block.typed, id: \.self) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(TTTime.clock(TTTime.parse(t.ts)))\(t.session.map { " · \($0)" } ?? "")")
                                .font(.caption2).foregroundStyle(.secondary)
                            Text(t.text).font(.caption).lineLimit(8)
                        }
                        .textSelection(.enabled)
                    }
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - the lanes

private struct LanesChart: View {
    static let laneHeight: CGFloat = 30
    let data: FusedDay
    @Binding var picked: FusedDay.Bar?

    var body: some View {
        let lanes = data.lanes
        if lanes.isEmpty {
            Text("Nothing recorded for this day yet.").foregroundStyle(.secondary)
        } else {
            Chart(data.bars) { b in
                RectangleMark(xStart: .value("Start", max(b.start, data.dayStart)),
                              xEnd: .value("End", min(max(b.end, b.start.addingTimeInterval(90)), data.dayEnd)),
                              y: .value("Lane", b.lane), height: .ratio(0.7))
                    .foregroundStyle(b.color.opacity(picked == nil || picked?.id == b.id ? 0.9 : 0.35))
            }
            .chartXScale(domain: data.dayStart...data.dayEnd)
            .chartYScale(domain: lanes)
            .chartYAxis(.hidden)
            .chartPlotStyle { $0.frame(height: CGFloat(lanes.count) * Self.laneHeight) }
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onTapGesture { p in
                            guard let frame = proxy.plotFrame else { return }
                            let origin = geo[frame].origin
                            let x = p.x - origin.x, y = p.y - origin.y
                            guard let t: Date = proxy.value(atX: x), let lane: String = proxy.value(atY: y) else { return }
                            let slack = (data.dayEnd.timeIntervalSince(data.dayStart)) / 150
                            picked = data.bars.filter { $0.lane == lane }
                                .min { distance($0, t) < distance($1, t) }
                                .flatMap { distance($0, t) <= slack ? $0 : nil }
                        }
                }
            }
            .padding(.leading, 64)
            .overlay(alignment: .topLeading) {
                // Lane names beside the plot, one per lane band.
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(lanes, id: \.self) { l in
                        Text(l).font(.caption).foregroundStyle(.secondary)
                            .frame(width: 60, height: Self.laneHeight, alignment: .leading)
                    }
                }
            }
        }
    }

    private func distance(_ b: FusedDay.Bar, _ t: Date) -> TimeInterval {
        if t >= b.start && t <= b.end { return 0 }
        return min(abs(t.timeIntervalSince(b.start)), abs(t.timeIntervalSince(b.end)))
    }
}

private struct PickedBar: View {
    let bar: FusedDay.Bar
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(bar.lane).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(TTTime.clock(bar.start))–\(TTTime.clock(bar.end)) · \(TTTime.duration(bar.end.timeIntervalSince(bar.start)))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(bar.title).font(.subheadline.weight(.semibold))
            if !bar.detail.isEmpty { Text(bar.detail).font(.caption) }
        }
    }
}

// MARK: - the story of the day

struct DayStories: Decodable {
    let day: String
    let stories: [DayStory]
}

struct DayStory: Decodable, Hashable {
    let slot: String
    let created: String
    let model: String?
    let text: String
}

/// The relay's story of the day (newest first): written 6 hours into the day and
/// once the day is verifiably over. "Write it now" asks for one on the spot.
private struct StorySection: View {
    let day: String
    @Binding var stories: [DayStory]
    @State private var shown = 0
    @State private var expanded = false
    @State private var writing = false
    @State private var error: String?

    var body: some View {
        Section {
            if let s = stories.indices.contains(shown) ? stories[shown] : nil {
                let short = Self.firstPart(s.text)
                StoryText(text: expanded ? s.text : short)
                if short != s.text {
                    Button(expanded ? "Show less" : "Read the whole story") { expanded.toggle() }
                }
                Text("Written \(TTTime.clock(TTTime.parse(s.created))) (\(s.slot))")
                    .font(.caption2).foregroundStyle(.secondary)
                if stories.count > 1 {
                    Picker("Version", selection: $shown) {
                        ForEach(stories.indices, id: \.self) { i in
                            Text("\(stories[i].slot) \(TTTime.clock(TTTime.parse(stories[i].created)))").tag(i)
                        }
                    }
                }
            } else {
                Text("No story yet. One is written 6 hours into the day and one after you fall asleep.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            Button(writing ? "Writing…" : "Write it now") { Task { await write() } }.disabled(writing)
        } header: {
            Text("The story of the day")
        }
        .onChange(of: day) { shown = 0; expanded = false }
    }

    /// The story up to its second heading: the opening section, so the day's
    /// numbers and lanes stay near the top.
    static func firstPart(_ text: String) -> String {
        var out: [Substring] = []
        var headings = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                headings += 1
                if headings == 2 || (headings == 1 && out.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { break }
            }
            out.append(line)
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write() async {
        writing = true
        error = nil
        defer { writing = false }
        do {
            let client = try TTRelayClient.fromSettings()
            stories = try await client.decode(DayStories.self, "tt/story", ["day": day, "refresh": "1"], timeout: 120).stories
            shown = 0
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// The little Markdown a story uses: ### headings, - bullets, **bold**.
private struct StoryText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#") {
                    Text(inline(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
                        .font(.headline).padding(.top, 4)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                        Text(inline(String(line.dropFirst(2))))
                    }
                    .font(.subheadline)
                } else if !line.isEmpty {
                    Text(inline(line)).font(.subheadline)
                }
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 2)
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
