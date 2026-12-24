// Runs at each block's schedule edges, even with TimeTracker closed: puts the
// shield up at the start and takes it down at the end. This is what makes
// every block end on its own.

import DeviceActivity
import Foundation

final class TTBlockMonitor: DeviceActivityMonitor {
    private func blockID(_ activity: DeviceActivityName) -> String? {
        let raw = activity.rawValue
        return raw.hasPrefix("tt-") ? String(raw.dropFirst(3)) : nil
    }

    override func intervalDidStart(for activity: DeviceActivityName) {
        super.intervalDidStart(for: activity)
        guard let id = blockID(activity) else { return }
        TTBlockCore.begin(id: id)
    }

    override func intervalDidEnd(for activity: DeviceActivityName) {
        super.intervalDidEnd(for: activity)
        guard let id = blockID(activity) else { return }
        // A block that was extended has a later end than this schedule had.
        if let b = TTBlockCore.blocks().first(where: { $0.id == id }), b.end > Date().addingTimeInterval(60) {
            return
        }
        TTBlockCore.finish(id: id, how: "expired")
        TTBlockCore.sweep()
    }
}
