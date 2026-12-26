// WHOOP as the relay pulled it (recovery, sleep, strain, workouts) and the
// phone's own beat-to-beat heart rate, for the Day and Trends tabs.

import Charts
import SwiftUI

enum Whoop {
    /// When a record happened: its end (sleeps and cycles end on the morning they count for), else start or creation.
    static func when(_ r: [String: Any]) -> Date? {
        TTTime.parse(r["end"] as? String) ?? TTTime.parse(r["start"] as? String) ?? TTTime.parse(r["created_at"] as? String)
    }

    static func num(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) }
    static func score(_ r: [String: Any]) -> [String: Any] { r["score"] as? [String: Any] ?? [:] }

    /// Recovery % of a record, if it is a scored recovery.
    static func recovery(_ r: [String: Any]) -> Double? {
        r["kind"] as? String == "recovery" ? num(score(r)["recovery_score"]) : nil
    }

    /// Hours asleep of a main (non-nap) sleep.
    static func sleepHours(_ r: [String: Any]) -> Double? {
        guard r["kind"] as? String == "sleep", (r["nap"] as? Bool) != true else { return nil }
        let stages = score(r)["stage_summary"] as? [String: Any] ?? [:]
        guard let inBed = num(stages["total_in_bed_time_milli"]) else { return nil }
        return (inBed - (num(stages["total_awake_time_milli"]) ?? 0)) / 3_600_000
    }
}

struct WhoopDayRow: View {
    let records: [[String: Any]]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                Text(l).font(.subheadline)
            }
        }
    }

    private func score(_ r: [String: Any]) -> [String: Any] { Whoop.score(r) }
    private func num(_ v: Any?) -> Double? { Whoop.num(v) }

    private var lines: [String] {
        var out: [String] = []
        for r in records {
            let s = score(r)
            switch r["kind"] as? String {
            case "recovery":
                var parts: [String] = []
                if let v = num(s["recovery_score"]) { parts.append("Recovery \(Int(v))%") }
                if let v = num(s["hrv_rmssd_milli"]) { parts.append("HRV \(Int(v)) ms") }
                if let v = num(s["resting_heart_rate"]) { parts.append("RHR \(Int(v))") }
                if let v = num(s["spo2_percentage"]) { parts.append("SpO2 \(String(format: "%.0f", v))%") }
                if !parts.isEmpty { out.append(parts.joined(separator: " · ")) }
            case "sleep":
                let stages = s["stage_summary"] as? [String: Any] ?? [:]
                let inBed = num(stages["total_in_bed_time_milli"]) ?? 0, awake = num(stages["total_awake_time_milli"]) ?? 0
                var parts = [((r["nap"] as? Bool) == true ? "Nap " : "Sleep ") + TTTime.duration((inBed - awake) / 1000)]
                if let v = num(s["sleep_performance_percentage"]) { parts.append("performance \(Int(v))%") }
                if let v = num(stages["total_rem_sleep_time_milli"]) { parts.append("REM \(TTTime.duration(v / 1000))") }
                if let v = num(stages["total_slow_wave_sleep_time_milli"]) { parts.append("deep \(TTTime.duration(v / 1000))") }
                out.append(parts.joined(separator: " · "))
            case "cycle":
                if let v = num(s["strain"]) {
                    out.append("Strain \(String(format: "%.1f", v))" + (num(s["average_heart_rate"]).map { " · avg HR \(Int($0))" } ?? ""))
                }
            case "workout":
                let name = (r["sport_name"] as? String) ?? "Workout"
                out.append("\(name.capitalized)" + (num(s["strain"]).map { " · strain \(String(format: "%.1f", $0))" } ?? ""))
            default:
                break
            }
        }
        return out
    }
}

/// A day's beat-to-beat heart rate from the phone's own archive, averaged per minute to draw.
struct HeartDayChart: View {
    let day: String
    private struct Point: Identifiable { let date: Date; let bpm: Double; var id: Date { date } }
    @State private var points: [Point] = []
    @State private var samples = 0

    var body: some View {
        Group {
            if points.isEmpty {
                Text("No heart rate recorded on this phone for this day.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("Time", p.date), y: .value("bpm", p.bpm))
                        .foregroundStyle(.red)
                }
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 160)
                Text("\(samples) samples").font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: day) { load() }
    }

    private func load() {
        var byMinute: [Date: (sum: Double, n: Int)] = [:]
        var count = 0
        for raw in TTArchive.lines(day: day) where raw.contains("|kind=hr|") {
            guard let line = PhoneLine(raw), let start = line.date,
                  let bpms = line["bpm"]?.split(separator: ",") else { continue }
            let offsets = (line["t"] ?? "").split(separator: ",", omittingEmptySubsequences: false)
            for (i, b) in bpms.enumerated() {
                guard let bpm = Double(b) else { continue }
                let dt = i < offsets.count ? (Double(offsets[i]) ?? 0) / 10 : Double(i)
                let at = start.addingTimeInterval(dt)
                let minute = Date(timeIntervalSince1970: (at.timeIntervalSince1970 / 60).rounded(.down) * 60)
                byMinute[minute, default: (0, 0)].sum += bpm
                byMinute[minute, default: (0, 0)].n += 1
                count += 1
            }
        }
        points = byMinute.map { Point(date: $0.key, bpm: $0.value.sum / Double($0.value.n)) }.sorted { $0.date < $1.date }
        samples = count
    }
}
