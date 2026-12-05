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
///   do  CameraBar video    {"incident": id}     that incident's video (the latest with a person or vehicle
///                                               without it): a copy of its video.mp4 as a temporary file,
///                                               {"file", "caption", "seconds"}. The caller deletes the file.
///                                               Still being filmed: fails with "still_filming": true, or with
///                                               "wait": true answers when it ends (give it a long timeout).
///   do  CameraBar false_alarm {"incident": id, "false": true}   mark it as a false alarm (false: undo)
///                          An incident id is its folder under events/, "2026-11-30/incident_07-18-38_cam4": in
///                          the alerts sent through CommandBridge ("incident") and in incidents_today ("id").
///   do  CameraBar lamp     {"on": true}         switch the Wi-Fi lamp (without "on": read it): {"on", "auto"}
///   event incident         {"camera": 4, "found": ["person"], "time": "…", "alerts_on": true}
///                          once per incident, when a person or vehicle is first recognised
///   event picture          {"ok": false, "why": "frozen" | "no_picture", "seconds": 120} after 2 minutes with no live
///                          picture (frozen or lost video, Dazzle error / CS74Q off), then {"ok": true} once it is back.
///                          Not for an unplugged Dazzle (the laptop taken away).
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
            case "video":
                let id = args["incident"] as? String
                switch video(id) {
                case .success(let v): reply(.ok(["file": v.file.path, "caption": v.caption, "seconds": v.seconds]))
                case .failure(let e) where e.stillFilming && args["wait"] as? Bool == true:
                    videoWaiters.append((id!, Date(), reply))  // answered when it ends (answerVideoWaiters)
                case .failure(let e): reply(e.stillFilming ? .ok(["still_filming": true]) : .failed(e.description))
                }
            case "false_alarm":
                guard let id = args["incident"] as? String, let folder = Store.incidentFolder(id),
                      FileManager.default.fileExists(atPath: folder.path) else { return reply(.failed("no such incident")) }
                let on = args["false"] as? Bool ?? true
                Store.setFalseAlarm(id, on, row: recent.first { $0.incidentID == id }, why: args["why"] as? String ?? "AppLink")
                recent = Store.recentIncidents(5000)  // the panel's list shows it
                reply(.ok(["incident": id, "false_alarm": on]))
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
                reply(.failed("unknown action \(action): use pause, resume, photo, video, false_alarm or lamp"))
            }
        })
    }

    struct APIError: Error, CustomStringConvertible {
        let description: String
        var stillFilming = false
    }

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

    /// A copy of the video of incident `id` (the latest with a person or vehicle without it), to send and delete.
    /// An incident gets its row in incidents.csv when it ends: until then it is still being filmed.
    func video(_ id: String?) -> Result<(file: URL, caption: String, seconds: Int), APIError> {
        let rows = Store.recentIncidents(5000)
        let r: IncidentRow
        if let id {
            guard let folder = Store.incidentFolder(id) else { return .failure(APIError(description: "not an incident: \(id)")) }
            guard let row = rows.first(where: { $0.incidentID == id }) else {
                let cam = Int(id.suffix(1)) ?? 0
                if FileManager.default.fileExists(atPath: folder.path), snapshot.activeIncidents.contains(cam) {
                    return .failure(APIError(description: "still being filmed", stillFilming: true))
                }
                return .failure(APIError(description: "that incident was deleted"))
            }
            r = row
        } else {
            guard let row = rows.first(where: \.real) else {
                return .failure(APIError(description: "no incident with a person or vehicle yet"))
            }
            r = row
        }
        guard FileManager.default.fileExists(atPath: r.video.path) else {
            return .failure(APIError(description: "that incident has no video any more"))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("camerabar-video-\(UUID().uuidString).mp4")
        do { try FileManager.default.copyItem(at: r.video, to: file) }
        catch { return .failure(APIError(description: "could not copy the video")) }
        let parts = r.start.split(separator: "T").map(String.init)
        let today = parts.first == DateFormatter.day.string(from: Date())
        let time = (today ? "" : parts.first.map { "\($0.suffix(2))/\($0.dropFirst(5).prefix(2)) " } ?? "") + (parts.last ?? r.start)
        let cam = Int(r.cameras.dropFirst(3)) ?? 0
        return .success((file, "\(name(cam)) \(time): \(r.recognised), \(r.seconds / 60) min \(r.seconds % 60) s", r.seconds))
    }

    /// The "video" requests that waited for their incident to end (incidents.csv has a new row).
    func answerVideoWaiters() {
        let waiting = videoWaiters
        videoWaiters = []
        for w in waiting {
            switch video(w.id) {
            case .success(let v): w.reply(.ok(["file": v.file.path, "caption": v.caption, "seconds": v.seconds]))
            case .failure(let e) where e.stillFilming && Date().timeIntervalSince(w.since) < 20 * 60: videoWaiters.append(w)
            case .failure(let e): w.reply(.failed(e.description))
            }
        }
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
            ["id": r.incidentID, "start": r.start, "seconds": r.seconds, "camera": Int(r.cameras.dropFirst(3)) ?? 0,
             "recognised": r.recognised == "nothing recognised" ? [] : r.recognised.components(separatedBy: " + "),
             "real": r.real, "alert_sent": r.alert, "false_alarm": r.falseAlarm]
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
