// Names for the places the phone stayed: each visit line gets one
// kind=placename line (same time, same coordinates) with what Apple Maps calls
// the spot (a business or landmark, else the street address). The relay
// gives the names to the day's events and story, so they can say "Went to
// CVS Pharmacy" instead of "place B". Local-first like everything else: the
// line goes into the archive and the upload queue; names are cached on the
// phone by rounded coordinate so each spot is looked up once.

import CoreLocation
import Foundation

enum TTPlaces {
    private static let cacheKey = "placeNames"
    private static let defaults = UserDefaults.standard

    /// Names every visit recorded on this phone for the day that has no name yet.
    static func nameVisits(day: String) async {
        let lines = TTArchive.lines(day: day).compactMap(PhoneLine.init)
        let named = Set(lines.filter { $0.kind == "placename" }.map { spot($0["lat"], $0["lon"]) + ($0["ts"] ?? "") })
        var cache = defaults.dictionary(forKey: cacheKey) as? [String: String] ?? [:]
        var out: [String] = []
        for v in lines where v.kind == "visit" {
            guard let lat = v["lat"], let lon = v["lon"], let at = v.date,
                  !named.contains(spot(lat, lon) + (v["ts"] ?? "")) else { continue }
            let key = spot(lat, lon)
            if cache[key] == nil, let c = v.coordinate {
                guard let name = await lookUp(c) else { continue }
                cache[key] = name
            }
            guard let name = cache[key], !name.isEmpty else { continue }
            out.append(TTLine.make(kind: "placename", at: at, [("lat", lat), ("lon", lon), ("name", name)]))
        }
        defaults.set(cache, forKey: cacheKey)
        if !out.isEmpty { await TTLog.shared.record(out) }
    }

    /// The same spot within ~100 m.
    private static func spot(_ lat: String?, _ lon: String?) -> String {
        let r = { (s: String?) in String(format: "%.3f", Double(s ?? "") ?? 0) }
        return "\(r(lat)),\(r(lon))"
    }

    private static func lookUp(_ c: CLLocationCoordinate2D) async -> String? {
        let placemarks = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude))
        guard let p = placemarks?.first else { return nil }
        let name = p.areasOfInterest?.first ?? p.name ?? p.thoroughfare ?? p.locality ?? ""
        return name.replacingOccurrences(of: "|", with: "/")
    }
}
