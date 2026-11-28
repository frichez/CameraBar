import Foundation

/// CameraBar's AppLink API (AppLink.swift), for the other apps on this Mac (AlexaBridge, …).
///
///   get CameraBar          cameras watched / paused / held while someone is home, problems, today's incidents
///   do  CameraBar pause    {"cameras": [1, 2]}  (all cameras without it)
///   do  CameraBar resume   {"cameras": [1, 2]}  (all paused cameras without it)
///   event incident         {"camera": 4, "found": ["person"], "time": "…", "alerts_on": true}
///                          once per incident, when a person, vehicle or pet is first recognised
extension CameraModel {
    func startAppLink() {
        AppLink.serve(get: { [weak self] _ in self?.apiState() ?? [:] },
                      perform: { [weak self] action, args, reply in
            guard let self else { return reply(.failed("not ready")) }
            let cams = Set((args["cameras"] as? [Int]) ?? []).intersection(watched)
            switch action {
            case "pause":
                for c in (cams.isEmpty ? watched : cams) where paused[c] == nil { toggle(c) }
                reply(.ok(apiState()))
            case "resume":
                for c in (cams.isEmpty ? Set(paused.keys) : cams) where paused[c] != nil { toggle(c) }
                reply(.ok(apiState()))
            default:
                reply(.failed("unknown action \(action): use pause or resume"))
            }
        })
    }

    func apiState() -> [String: Any] {
        let f = ISO8601DateFormatter.local
        let today = DateFormatter.day.string(from: Date())
        let incidents = Store.recentIncidents(500).filter { $0.start.hasPrefix(today) }.reversed().map { r -> [String: Any] in
            ["start": r.start, "seconds": r.seconds, "camera": Int(r.cameras.dropFirst(3)) ?? 0,
             "recognised": r.recognised == "nothing recognised" ? [] : r.recognised.components(separatedBy: " + "),
             "real": r.real, "alert_sent": r.alert]
        }
        return ["cameras": watched.sorted(),
                "paused": paused.reduce(into: [String: String]()) { $0["\($1.key)"] = f.string(from: $1.value) },
                "home_hold": snapshot.homeHold.sorted(),
                "problem": snapshot.problem ?? NSNull(),
                "no_picture": snapshot.noPicture, "no_dazzle": snapshot.noDazzle,
                "alerts_on": alertsOn,
                "incidents_today": Array(incidents)]
    }
}
