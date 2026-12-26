// The "Trends" tab: which way things are going. Productive against
// distracting per day, this period against the one before, sleep and
// recovery beside it, and where the time went overall. Tap a day to open it.

import Charts
import SwiftUI

struct TrendsView: View {
    /// Tapping a day sets this and switches to the Day tab.
    let open: (String) -> Void
    @State private var span = 7
    @State private var days: [TTSummary.Day] = []
    @State private var whoop: [[String: Any]] = []
    @State private var error: String?
    @State private var loading = false

    /// The days in view and the same number of days before them.
    private var recent: [TTSummary.Day] { Array(days.suffix(span)) }
    private var earlier: [TTSummary.Day] { Array(days.dropLast(span).suffix(span)) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Span", selection: $span) {
                        Text("7 days").tag(7); Text("14 days").tag(14)
                    }
                    .pickerStyle(.segmented)
                }
                if let error { Section { Text(error).font(.footnote).foregroundStyle(.secondary) } }
                if !recent.isEmpty {
                    let split = Split(recent)
                    Section {
                        DailyChart(days: recent, split: split, open: open)
                    } header: {
                        Text("Screen time per day")
                    } footer: {
                        Text(split.note + " Tap a bar to open that day.")
                    }
                    comparison(split)
                    sleepSection(recent)
                    TopCategories(days: recent)
                    Section("Days") {
                        ForEach(recent.reversed()) { d in
                            Button { open(d.day) } label: { DaySummaryRow(day: d, split: split) }
                                .tint(.primary)
                        }
                    }
                }
            }
            .navigationTitle("Trends")
            .overlay { if loading && days.isEmpty { ProgressView() } }
            .refreshable { await load() }
            .task(id: span) { await load() }
        }
    }

    /// Averages per day, against the period before.
    @ViewBuilder private func comparison(_ split: Split) -> some View {
        let now = Avg(recent), before = earlier.count >= 3 ? Avg(earlier) : nil
        let nowSplit = split.average(recent), beforeSplit = earlier.count >= 3 ? split.average(earlier) : [:]
        Section {
            row("All screens", now.total, before?.total, upIsGood: false)
            ForEach(split.compared, id: \.key) { c in
                row(c.label, nowSplit[c.key] ?? 0, beforeSplit[c.key], upIsGood: c.upIsGood)
            }
            row("Phone unlocks", now.unlocks, before?.unlocks, upIsGood: false, count: true)
            if split.rated { LabeledContent("Longest focus", value: TTTime.duration(now.focus)) }
        } header: {
            Text("Average day")
        } footer: {
            if before != nil { Text("Arrows compare with the \(span) days before.") }
        }
    }

    @ViewBuilder private func row(_ t: String, _ v: Double, _ b: Double?, upIsGood: Bool?, count: Bool = false) -> some View {
        if count {
            LabeledContent(t) {
                HStack(spacing: 6) {
                    Text("\(Int(v.rounded()))").monospacedDigit()
                    if let b, abs(v - b) >= 1 {
                        Label("\(Int(abs(v - b).rounded()))", systemImage: v > b ? "arrow.up" : "arrow.down")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(upIsGood.map { (v > b) == $0 ? Color.green : Color.red } ?? .secondary)
                    }
                }
            }
        } else if let b {
            Compare(t, v, b, upIsGood: upIsGood)
        } else {
            LabeledContent(t, value: TTTime.duration(v))
        }
    }

    /// Sleep and recovery per morning, from WHOOP.
    @ViewBuilder private func sleepSection(_ shown: [TTSummary.Day]) -> some View {
        let keys = Set(shown.map(\.day))
        let points: [(day: String, sleep: Double?, recovery: Double?)] = shown.map { d in
            let recs = whoop.filter { Whoop.when($0).map(TTArchive.dayKey) == d.day }
            return (d.day, recs.compactMap(Whoop.sleepHours).max(), recs.compactMap(Whoop.recovery).first)
        }
        if points.contains(where: { $0.sleep != nil || $0.recovery != nil }), !keys.isEmpty {
            Section {
                Chart {
                    ForEach(points, id: \.day) { p in
                        if let d = TTArchive.date(ofDay: p.day) {
                            if let h = p.sleep {
                                BarMark(x: .value("Day", d, unit: .day), y: .value("Hours", h))
                                    .foregroundStyle(.indigo.opacity(0.7))
                            }
                            if let r = p.recovery {
                                PointMark(x: .value("Day", d, unit: .day), y: .value("Hours", r / 10))
                                    .foregroundStyle(r >= 67 ? .green : r >= 34 ? .yellow : .red)
                                    .symbolSize(60)
                            }
                        }
                    }
                }
                .chartYScale(domain: 0...10)
                .chartYAxis { AxisMarks(values: [0, 4, 8]) { v in AxisGridLine(); AxisValueLabel("\(v.as(Int.self) ?? 0) h") } }
                .frame(height: 140)
            } header: {
                Text("Sleep and recovery")
            } footer: {
                Text("Bars are hours asleep. Dots are recovery (top is 100%).")
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let client = try TTRelayClient.fromSettings()
            let today = TTArchive.dayKey(Date())
            let first = TTArchive.dayKey(Calendar.current.date(byAdding: .day, value: -(2 * span - 1), to: Date())!)
            async let sums = client.decode(TTSummary.self, "tt/summary",
                                           ["start": first, "end": today, "tz": TimeZone.current.identifier, "top": "10"],
                                           timeout: 60)
            async let w = client.json("tt/whoop", ["days": "\(span + 1)"])
            days = try await sums.days.sorted { $0.day < $1.day }
            whoop = (try? await w) as? [[String: Any]] ?? []
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct Avg {
    var total = 0.0, focus = 0.0, unlocks = 0.0
    init(_ days: [TTSummary.Day]) {
        let used = days.filter { $0.attention_seconds > 0 }
        guard !used.isEmpty else { return }
        let n = Double(used.count)
        for d in used {
            total += d.attention_seconds / n
            focus += d.longest_productive_streak_seconds / n
            unlocks += Double(d.phone_unlocks) / n
        }
    }
}

private struct DailyChart: View {
    let days: [TTSummary.Day]
    let split: Split
    let open: (String) -> Void

    private struct Piece: Identifiable {
        let date: Date
        let day: String
        let rating: String
        let hours: Double
        var id: String { day + rating }
    }

    var body: some View {
        let pieces: [Piece] = days.flatMap { d -> [Piece] in
            guard let date = TTArchive.date(ofDay: d.day) else { return [] }
            return split.parts(d).map { Piece(date: date, day: d.day, rating: $0.label, hours: $0.seconds / 3600) }
        }
        Chart(pieces) { p in
            BarMark(x: .value("Day", p.date, unit: .day), y: .value("Hours", p.hours))
                .foregroundStyle(by: .value("Split", p.rating))
        }
        .chartForegroundStyleScale(domain: split.legend.map(\.label), range: split.legend.map(\.color))
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: days.count > 7 ? 2 : 1)) { _ in
                AxisValueLabel(format: .dateTime.weekday(.narrow))
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onTapGesture { p in
                        guard let frame = proxy.plotFrame else { return }
                        let x = p.x - geo[frame].origin.x
                        guard let d: Date = proxy.value(atX: x) else { return }
                        open(TTArchive.dayKey(d))
                    }
            }
        }
        .frame(height: 180)
    }
}

private struct TopCategories: View {
    let days: [TTSummary.Day]
    var body: some View {
        var totals: [String: Double] = [:]
        for d in days { for c in d.by_top_category { totals[c.name, default: 0] += c.seconds } }
        let all = days.reduce(0) { $0 + $1.attention_seconds }
        // While the relay leaves most time uncategorized, rank apps instead.
        let byApps = (totals["Uncategorized"] ?? 0) > all / 2
        if byApps {
            totals = [:]
            for d in days { for a in d.top_apps { totals[a.name, default: 0] += a.seconds } }
        }
        let n = Double(max(1, days.filter { $0.attention_seconds > 0 }.count))
        let top = totals.sorted { $0.value > $1.value }.prefix(8).map { TTNamed(name: $0.key, seconds: $0.value / n) }
        return Group {
            if !top.isEmpty {
                Section(byApps ? "Top apps, per day" : "Where it goes, per day") {
                    Chart(top) { item in
                        BarMark(x: .value("Minutes", item.seconds / 60), y: .value("Category", item.name.isEmpty ? "?" : item.name))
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
}

private struct DaySummaryRow: View {
    let day: TTSummary.Day
    let split: Split
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(DayTitle.title(day.day)).font(.headline)
                Spacer()
                Text(TTTime.duration(day.attention_seconds)).font(.headline.monospacedDigit())
            }
            SplitBar(parts: split.parts(day), total: day.attention_seconds)
            Text((["\(day.phone_unlocks) unlocks"]
                  + split.parts(day).map { "\($0.label) \(TTTime.duration($0.seconds))" }).joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 2)
    }
}
