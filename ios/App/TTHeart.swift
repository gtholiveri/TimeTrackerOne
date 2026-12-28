// Heart rate, beat to beat, from any Bluetooth heart rate sensor: WHOOP with
// Heart Rate Broadcast turned on (WHOOP app > Device > Heart Rate Broadcast),
// a chest strap, anything that speaks the standard Heart Rate Service.
//
// The sensor notifies about once a second with the current bpm and, when it
// has them, the RR intervals (ms between beats, what HRV is computed from).
// Samples are buffered in memory and written as one line per minute (or per
// 60 samples), local first through TTLog like everything else:
//     tt|src=ios|kind=hr|...|ts=<first sample>|n=58|bpm=72,72,73,...|t=0,10,20,...|rr=812/799,805,,...|sensor=WHOOP 4A0...
// t is each sample's offset from ts in tenths of a second, rr is each sample's
// RR intervals in ms joined by "/" (empty when the sensor sent none), and
// contact (when the sensor reports skin contact) is the share of samples with it.
// Link changes are their own lines:
//     tt|src=ios|kind=hrlink|...|state=connected|sensor=WHOOP 4A0...
//
// Staying connected: iOS keeps a connected Bluetooth sensor talking to the app
// while it's in the background (UIBackgroundModes bluetooth-central), and a
// pending connect never expires, so after the sensor drops (out of range,
// broadcast off, WHOOP charging) iOS reconnects by itself whenever it's back
// and wakes the app. State restoration relaunches the app for it after iOS
// ends it in the background. Only a swipe-up force quit stops all of this.

import CoreBluetooth
import Foundation
import UIKit

@MainActor
final class TTHeart: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = TTHeart()

    static let hrService = CBUUID(string: "180D")
    static let hrMeasurement = CBUUID(string: "2A37")
    /// WHOOP's own services (5.0/MG and 4.0). The strap is already connected to
    /// the phone by the WHOOP app and doesn't advertise to the same phone, so
    /// scanning never finds it; asking iOS for connected peripherals that carry
    /// one of these (or the common Device Information / Battery services) does.
    static let whoopServices = [CBUUID(string: "FD4B0001-CCE1-4033-93CE-002D5875F58A"),
                                CBUUID(string: "61080001-8D6D-82B8-614A-1C8CB0F8DCC6")]
    static let commonServices = [CBUUID(string: "180A"), CBUUID(string: "180F")]
    private static let restoreID = "com.gtholiveri.timetracker.heart"
    private static let enabledKey = "hrEnabled"
    private static let sensorKey = "hrSensorID"

    private var central: CBCentralManager?
    private var sensor: CBPeripheral?
    private var buffer: [(at: Date, bpm: Int, rr: [Int], contact: Bool?)] = []

    /// What the viewer shows.
    private(set) var state = "Off"
    private(set) var sensorName = ""
    private(set) var lastBPM: Int?
    private(set) var lastSample: Date?

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// At every launch. Brings Bluetooth up only once it has been turned on
    /// here, so a background launch never shows the permission prompt; a
    /// relaunch for Bluetooth state restoration lands here too.
    func start() {
        guard enabled else { return }
        makeCentral()
    }

    /// The Setup button: asks for Bluetooth and starts looking for a sensor.
    func enable() {
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        link("enabled")
        if central == nil { makeCentral() } else { connectOrScan() }
    }

    /// Forget the sensor and look for one again (another WHOOP, a strap).
    func forgetSensor() {
        if let s = sensor { central?.cancelPeripheralConnection(s) }
        sensor = nil
        UserDefaults.standard.removeObject(forKey: Self.sensorKey)
        connectOrScan()
    }

    /// Writes whatever is buffered. Called when the app goes to the background.
    func flush() {
        guard !buffer.isEmpty else { return }
        let samples = buffer
        buffer.removeAll()
        let start = samples[0].at
        var fields: [(String, String)] = [
            ("n", "\(samples.count)"),
            ("bpm", samples.map { "\($0.bpm)" }.joined(separator: ",")),
            ("t", samples.map { "\(Int(($0.at.timeIntervalSince(start) * 10).rounded()))" }.joined(separator: ",")),
        ]
        if samples.contains(where: { !$0.rr.isEmpty }) {
            fields.append(("rr", samples.map { $0.rr.map(String.init).joined(separator: "/") }.joined(separator: ",")))
        }
        let reported = samples.compactMap(\.contact)
        if !reported.isEmpty {
            fields.append(("contact", String(format: "%.2f", Double(reported.filter { $0 }.count) / Double(reported.count))))
        }
        fields.append(("sensor", sensorName))
        let line = TTLine.make(kind: "hr", at: start, fields)
        Task { await TTLog.shared.record([line], uploadNow: false) }
    }

    // MARK: - connecting

    private func makeCentral() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID,
            CBCentralManagerOptionShowPowerAlertKey: false,
        ])
    }

    private func connectOrScan() {
        guard let central, central.state == .poweredOn else { return }
        if let s = sensor, s.state == .connected || s.state == .connecting { return }
        // 1. The sensor used before: a pending connect waits for it forever.
        if let id = UserDefaults.standard.string(forKey: Self.sensorKey).flatMap(UUID.init(uuidString:)),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            use(known)
            return
        }
        // 2. A sensor already connected to the phone: the WHOOP app's own link.
        //    The strap doesn't advertise to a phone it's connected to, so this
        //    is how a WHOOP on the same phone is found.
        let hr = central.retrieveConnectedPeripherals(withServices: [Self.hrService])
        let others = central.retrieveConnectedPeripherals(withServices: Self.whoopServices + Self.commonServices)
        if let s = (hr + others).first(where: Self.isWhoop) ?? hr.first {
            use(s)
            return
        }
        // 3. Look for one broadcasting (a strap, or a WHOOP not tied to this phone).
        state = "Looking for a heart rate sensor"
        let seen = Set((hr + others).map { $0.name ?? "?" }).sorted().joined(separator: ",")
        if lastSearchLog != seen {
            lastSearchLog = seen
            link("searching", [("connected", seen)])
        }
        central.scanForPeripherals(withServices: [Self.hrService])
    }

    /// The app came to the front: try again if nothing is connected.
    func retry() {
        guard enabled, central != nil else { return }
        if let s = sensor, s.state == .connected { return }
        connectOrScan()
    }

    private var lastSearchLog: String?

    private static func isWhoop(_ p: CBPeripheral) -> Bool {
        (p.name ?? "").localizedCaseInsensitiveContains("whoop")
            || p.services?.contains(where: { whoopServices.contains($0.uuid) }) == true
    }

    private func use(_ p: CBPeripheral) {
        sensor = p
        p.delegate = self
        sensorName = p.name ?? "heart rate sensor"
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.sensorKey)
        central?.stopScan()
        // Always go through connect: for a peripheral another app holds, iOS
        // answers didConnect at once and the link is shared.
        if p.state == .connected {
            link("found", [("how", "already-connected")])
            central?.connect(p)
        } else {
            state = "Waiting for \(sensorName)"
            central?.connect(p)
        }
    }

    private func link(_ s: String, _ extra: [(String, String)] = []) {
        let line = TTLine.make(kind: "hrlink", [("state", s), ("sensor", sensorName)] + extra)
        Task { await TTLog.shared.record([line], uploadNow: false) }
    }

    // MARK: - CBCentralManagerDelegate

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        MainActor.assumeIsolated {
            if let p = restored.first {
                sensor = p
                p.delegate = self
                sensorName = p.name ?? "heart rate sensor"
            }
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn:
                if let s = sensor, s.state == .connected {
                    s.discoverServices([Self.hrService])
                } else {
                    connectOrScan()
                }
            case .poweredOff:
                flush()
                state = "Bluetooth is off"
                link("bt-off")
            case .unauthorized:
                state = "Bluetooth not allowed (Settings > TimeTracker > Bluetooth)"
                link("bt-unauthorized")
            case .unsupported:
                state = "No Bluetooth"
            default:
                break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            // Take a WHOOP, or any sensor while the app is open and someone is
            // setting it up. In the background, a stranger's strap at the gym
            // shouldn't become the sensor.
            let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
            let whoop = name.localizedCaseInsensitiveContains("whoop")
            if whoop || UIApplication.shared.applicationState == .active { use(peripheral) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            state = "Connected to \(sensorName)"
            link("connected")
            askedAllServices = false
            peripheral.discoverServices([Self.hrService])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            link("failed", [("err", error?.localizedDescription ?? "")])
            central.connect(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            flush()
            link("disconnected", [("err", error?.localizedDescription ?? "")])
            state = "Waiting for \(sensorName)"
            // Pending until the sensor is back; iOS reconnects and wakes the app.
            if sensor == peripheral { central.connect(peripheral) }
        }
    }

    // MARK: - CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            let services = peripheral.services ?? []
            if let s = services.first(where: { $0.uuid == Self.hrService }) {
                peripheral.discoverCharacteristics([Self.hrMeasurement], for: s)
                return
            }
            // No heart rate service on it (yet): broadcast is off on the strap,
            // or iOS only knows part of its services. Record what it has, and
            // look at every service once in case the filtered lookup missed it.
            let list = services.map(\.uuid.uuidString).joined(separator: ",")
            state = "\(sensorName) has no heart rate service. Is Broadcast Heart Rate on?"
            link("no-hr-service", [("services", list), ("err", error?.localizedDescription ?? "")])
            if !askedAllServices {
                askedAllServices = true
                peripheral.discoverServices(nil)
            }
        }
    }

    private var askedAllServices = false

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            for c in service.characteristics ?? [] where c.uuid == Self.hrMeasurement {
                peripheral.setNotifyValue(true, for: c)
                state = "Connected to \(sensorName), waiting for the first beat"
                link("subscribed")
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.hrMeasurement, let data = characteristic.value,
              let m = Self.parse(data) else { return }
        let now = Date()
        MainActor.assumeIsolated {
            buffer.append((now, m.bpm, m.rr, m.contact))
            lastBPM = m.bpm
            lastSample = now
            state = "Connected to \(sensorName)"
            // Timers don't run while suspended, but every notification wakes the
            // app, so the minute is checked here.
            if buffer.count >= 60 || now.timeIntervalSince(buffer[0].at) >= 60 { flush() }
        }
    }

    /// The Heart Rate Measurement characteristic (Bluetooth GATT 0x2A37).
    nonisolated static func parse(_ data: Data) -> (bpm: Int, rr: [Int], contact: Bool?)? {
        let b = [UInt8](data)
        guard b.count >= 2 else { return nil }
        let flags = b[0]
        var i = 1
        let bpm: Int
        if flags & 0x01 != 0 {
            guard b.count >= 3 else { return nil }
            bpm = Int(b[1]) | Int(b[2]) << 8
            i = 3
        } else {
            bpm = Int(b[1])
            i = 2
        }
        let contact: Bool? = flags & 0x04 != 0 ? flags & 0x02 != 0 : nil
        if flags & 0x08 != 0 { i += 2 }  // energy expended
        var rr: [Int] = []
        if flags & 0x10 != 0 {
            while i + 1 < b.count {
                let raw = Int(b[i]) | Int(b[i + 1]) << 8  // 1/1024 s
                rr.append(Int((Double(raw) * 1000 / 1024).rounded()))
                i += 2
            }
        }
        return (bpm, rr, contact)
    }
}
