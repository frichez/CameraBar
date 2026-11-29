import Foundation

/// CameraBar's AppLink API (AppLink.swift), for the other apps on this Mac (CommandBridge, …).
///
///   get CameraBar          cameras watched / paused / held while someone is home, their names and live status,
///                          problems, the lamp, today's incidents
///   do  CameraBar pause    {"cameras": [1, 2]}  (all cameras without it)
///   do  CameraBar resume   {"cameras": [1, 2]}  (all paused cameras without it)
///   do  CameraBar photo    {"camera": 2}        the live picture as a JPEG file (all 4 cameras without "camera";
///                                               one camera at twice the size): {"file", "caption"}. The caller
///                                               deletes the file once used.
///   do  CameraBar lamp     {"on": true}         switch the Wi-Fi lamp (without "on": read it): {"on", "auto"}
///   event incident         {"camera": 4, "found": ["person"], "time": "…", "alerts_on": true}
///                          once per incident, when a person or vehicle is first recognised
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
            case "photo":
                switch photo(args["camera"] as? Int) {
                case .success(let p): reply(.ok(["file": p.file.path, "caption": p.caption]))
                case .failure(let e): reply(.failed(e.description))
                }
            case "lamp":
                guard lamp != nil else { return reply(.failed("no lamp set up")) }
                let on = args["on"] as? Bool
                setLamp(on, why: on == nil ? nil : (args["why"] as? String ?? "AppLink")) { [lampAuto] result in
                    switch result {
                    case .success(let state): reply(.ok(["on": state, "auto": lampAuto]))
                    case .failure(let e): reply(.failed("\(e)"))
                    }
                }
            default:
                reply(.failed("unknown action \(action): use pause, resume, photo or lamp"))
            }
        })
    }

    struct APIError: Error, CustomStringConvertible { let description: String }

    /// The live picture: all 4 cameras, or one camera's tile at twice the size, saved as a temporary JPEG.
    func photo(_ cam: Int?) -> Result<(file: URL, caption: String), APIError> {
        if snapshot.noDazzle { return .failure(APIError(description: "no picture: the Dazzle is not plugged in")) }
        if snapshot.noPicture { return .failure(APIError(description: "no picture: the CS74Q is off")) }
        guard let frame = snapshot.frame else { return .failure(APIError(description: "no picture yet")) }
        let time = DateFormatter.hms.string(from: Date())
        var img = frame, caption = (snapshot.quad ? "All cameras" : "CS74Q (one camera full screen)") + " at \(time)"
        if let cam {
            guard watched.contains(cam), let r = tiles[cam] else {
                return .failure(APIError(description: "cameras are " + watched.sorted().map(String.init).joined(separator: ", ")))
            }
            guard snapshot.quad else {
                return .failure(APIError(description: "the CS74Q shows one camera full screen, not the 4"))
            }
            img = frame.crop(r).resized(r.w * 2, r.h * 2)
            caption = "\(name(cam)) at \(time): \(camState(cam))"
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("camerabar-photo-\(UUID().uuidString).jpg")
        guard img.writeJPEG(file, quality: 0.9) else { return .failure(APIError(description: "could not save the picture")) }
        return .success((file, caption))
    }

    /// paused since 19:20 / held, someone is home / watching / motion / learning / no picture …
    func camState(_ cam: Int) -> String {
        if let since = paused[cam] { return "paused since \(DateFormatter.hm.string(from: since))" }
        if snapshot.homeHold.contains(cam) { return "held, someone is home" }
        return snapshot.status[cam] ?? "watching"
    }

    func apiState() -> [String: Any] {
        let f = ISO8601DateFormatter.local
        let today = DateFormatter.day.string(from: Date())
        let incidents = Store.recentIncidents(500).filter { $0.start.hasPrefix(today) }.reversed().map { r -> [String: Any] in
            ["start": r.start, "seconds": r.seconds, "camera": Int(r.cameras.dropFirst(3)) ?? 0,
             "recognised": r.recognised == "nothing recognised" ? [] : r.recognised.components(separatedBy: " + "),
             "real": r.real, "alert_sent": r.alert]
        }
        var state: [String: Any] = [
            "cameras": watched.sorted(),
            "names": Dictionary(uniqueKeysWithValues: watched.map { ("\($0)", name($0)) }),
            "camera_status": Dictionary(uniqueKeysWithValues: watched.map { ("\($0)", camState($0)) }),
            "paused": paused.reduce(into: [String: String]()) { $0["\($1.key)"] = f.string(from: $1.value) },
            "home_hold": snapshot.homeHold.sorted(),
            "motion_now": snapshot.activeIncidents.sorted(),
            "problem": snapshot.problem ?? NSNull(),
            "no_picture": snapshot.noPicture, "no_dazzle": snapshot.noDazzle,
            "alerts_on": alertsOn,
            "incidents_today": Array(incidents)]
        if lamp != nil {
            state["lamp"] = ["on": lampOn ?? NSNull(), "auto": lampAuto, "problem": lampProblem ?? NSNull()] as [String: Any]
        }
        return state
    }
}
