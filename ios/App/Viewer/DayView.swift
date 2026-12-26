// The "Day" tab: how one day went. First the verdict (productive against
// distracting, compared with the week before), then the story, the lanes and
// where the time went. Everything else about the day is one tap down, and all
// of it follows the day picked here (the Trends tab can pick it too).

import Charts
import SwiftUI

struct FusedDayView: View {
    @Binding var day: String
    @State private var data = FusedDay.empty
    @State private var loading = false
    @State private var picked: FusedDay.Bar?

    var body: some View {
        NavigationStack {
            List {
                Section { DayPicker(day: $day) }
                VerdictSection(data: data)
                StorySection(day: day, stories: $data.stories)
                Section {
                    LanesChart(data: data, picked: $picked)
                    if let b = picked { PickedBar(bar: b) }
                } header: {
                    Text("Timeline")
                } footer: {
                    Text("Tap a bar for what it was.")
                }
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
                DetailRow("Heart rate, sleep, recovery", "heart", data.recovery.map { "recovery \(Int($0))%" })
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        picked = nil
        data = await FusedDay.load(day)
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

enum Rating {
    static let order = ["productive", "neutral", "distracting", ""]
    static func name(_ r: String) -> String { r.isEmpty ? "unrated" : r }
    static func color(_ r: String) -> Color {
        switch r {
        case "productive": return .green
        case "distracting": return .red
        case "neutral": return .blue
        default: return .gray
        }
    }
    /// by_rating with every unknown key folded into "".
    static func folded(_ m: [String: Double]) -> [String: Double] {
        var out: [String: Double] = [:]
        for (k, v) in m { out[order.contains(k) ? k : "", default: 0] += v }
        return out
    }
}

/// Productive against distracting as one bar, the day's key numbers, and how
/// it compares with the seven days before.
private struct VerdictSection: View {
    let data: FusedDay

    var body: some View {
        if let s = data.summary {
            let r = Rating.folded(s.by_rating)
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(TTTime.duration(s.attention_seconds)).font(.largeTitle.bold().monospacedDigit())
                        Text("on screens").foregroundStyle(.secondary)
                    }
                    RatingBar(byRating: r, total: s.attention_seconds)
                    HStack(spacing: 14) {
                        ForEach(Rating.order, id: \.self) { k in
                            if let v = r[k], v >= 60 {
                                Label(TTTime.duration(v), systemImage: "circle.fill")
                                    .labelStyle(DotLabel(color: Rating.color(k)))
                            }
                        }
                    }
                    .font(.caption.monospacedDigit())
                }
                .padding(.vertical, 4)
                if let b = data.baseline {
                    Compare("Productive", r["productive"] ?? 0, b.productive, upIsGood: true)
                    Compare("Distracting", r["distracting"] ?? 0, b.distracting, upIsGood: false)
                }
                LabeledContent("Longest focus", value: TTTime.duration(s.longest_productive_streak_seconds))
                LabeledContent("Phone unlocks", value: "\(s.phone_unlocks)")
                if let a = TTTime.parse(s.first_active), let e = TTTime.parse(s.last_active) {
                    LabeledContent("Active", value: "\(TTTime.clock(a)) to \(TTTime.clock(e))")
                }
                if let h = data.sleepHours {
                    LabeledContent("Slept", value: TTTime.duration(h * 3600))
                }
            } footer: {
                if data.baseline != nil { Text("Arrows compare with the average of the 7 days before.") }
            }
        } else if !data.errors.isEmpty || !data.bars.isEmpty {
            Section { Text("No screen time for this day.").foregroundStyle(.secondary) }
        }
    }
}

struct RatingBar: View {
    let byRating: [String: Double]
    let total: Double
    var body: some View {
        GeometryReader { g in
            HStack(spacing: 1) {
                ForEach(Rating.order, id: \.self) { k in
                    if let v = byRating[k], v > 0, total > 0 {
                        Rectangle().fill(Rating.color(k)).frame(width: max(1, g.size.width * v / total))
                    }
                }
            }
        }
        .frame(height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct DotLabel: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            configuration.title
        }
    }
}

/// "Distracting  2h 10m  ↑ 40m" against a baseline.
struct Compare: View {
    let title: String
    let value: Double
    let base: Double
    let upIsGood: Bool
    init(_ title: String, _ value: Double, _ base: Double, upIsGood: Bool) {
        self.title = title; self.value = value; self.base = base; self.upIsGood = upIsGood
    }
    var body: some View {
        let d = value - base
        LabeledContent(title) {
            HStack(spacing: 6) {
                Text(TTTime.duration(value)).monospacedDigit()
                if abs(d) >= 300 {
                    let good = (d > 0) == upIsGood
                    Label(TTTime.duration(abs(d)), systemImage: d > 0 ? "arrow.up" : "arrow.down")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(good ? .green : .red)
                } else {
                    Text("as usual").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Top categories, apps or sites, as bars.
private struct WhereItWentSection: View {
    enum By: String, CaseIterable { case categories = "Categories", apps = "Apps", sites = "Sites" }
    let sum: TTSummary.Day
    @State private var by = By.categories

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
                Chart(top) { item in
                    BarMark(x: .value("Minutes", item.seconds / 60), y: .value("Name", item.name.isEmpty ? "?" : item.name))
                        .annotation(position: .trailing) {
                            Text(TTTime.duration(item.seconds)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                }
                .chartXAxis(.hidden)
                .frame(height: CGFloat(top.count) * 30 + 10)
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
    /// Average productive and distracting seconds over the 7 days before.
    var baseline: (productive: Double, distracting: Double)?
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
            let before = all.filter { $0.day < day && $0.attention_seconds > 0 }
            if before.count >= 3 {
                let n = Double(before.count)
                out.baseline = (before.reduce(0) { $0 + ($1.by_rating["productive"] ?? 0) } / n,
                                before.reduce(0) { $0 + ($1.by_rating["distracting"] ?? 0) } / n)
            }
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
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 3)) { _ in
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
            .frame(height: CGFloat(lanes.count) * 34 + 30)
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
    @State private var writing = false
    @State private var error: String?

    var body: some View {
        Section {
            if let s = stories.indices.contains(shown) ? stories[shown] : nil {
                StoryText(text: s.text)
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
        .onChange(of: day) { shown = 0 }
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
