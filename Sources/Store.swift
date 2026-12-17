import Foundation
import Security

/// Files: events, ignore zones, alert settings, toolbar switches (same formats as the earlier Python watcher).
/// They live in the CameraBar folder itself (the one holding build/; until 29/11 in ~/Projects/home-cameras).
enum Store {
    static let project: URL = {
        if let p = UserDefaults.standard.string(forKey: "projectDir") { return URL(fileURLWithPath: p) }
        let here = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()  // build/..
        if FileManager.default.fileExists(atPath: here.appendingPathComponent("Sources").path) { return here }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects/CameraBar")
    }()
    static var events: URL { project.appendingPathComponent("events") }
    static var zonesFile: URL { project.appendingPathComponent("zones.json") }
    static var notifyFile: URL { project.appendingPathComponent("notify/notify.json") }
    static let settingsFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/home-cameras/settings.json")

    // MARK: settings.json (toolbar switches, kept across restarts)

    static func settings() -> [String: Any] {
        guard let d = try? Data(contentsOf: settingsFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return j
    }

    static func saveSettings(_ changes: [String: Any]) {
        var s = settings()
        for (k, v) in changes { s[k] = v }
        try? FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: s, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: settingsFile, options: .atomic)
        }
    }

    static var alertsOn: Bool {
        get { settings()["alerts"] as? Bool ?? true }
        set { saveSettings(["alerts": newValue]) }
    }


    /// Pause motion detection while someone is home (Presence.swift), on the cameras in `homePauseCameras`.
    static var pauseWhenHome: Bool {
        get { settings()["pause_when_home"] as? Bool ?? true }
        set { saveSettings(["pause_when_home": newValue]) }
    }

    /// Which cameras that pause applies to (settings.json "home_pause_cameras", default camera 1, the indoor one).
    static var homePauseCameras: Set<Int> {
        Set((settings()["home_pause_cameras"] as? [Int]) ?? [1])
    }

    /// camera -> paused since
    static var paused: [Int: Date] {
        get {
            let f = ISO8601DateFormatter.local
            return (settings()["paused"] as? [String: String] ?? [:]).reduce(into: [:]) { out, kv in
                if let c = Int(kv.key) { out[c] = f.date(from: kv.value) ?? Date() }
            }
        }
        set {
            let f = ISO8601DateFormatter.local
            saveSettings(["paused": Dictionary(uniqueKeysWithValues: newValue.map { ("\($0.key)", f.string(from: $0.value)) })])
        }
    }

    // MARK: notify.json

    /// Camera names and what alerts (`names`, `alert_on`). The alerts themselves are sent by CommandBridge.
    struct NotifyConfig {
        var names: [String: String], alertOn: Set<String>
    }

    /// Defaults (no names, person + vehicle) when notify.json is missing. Never nil.
    static func notifyConfig() -> NotifyConfig? {
        let j = (try? Data(contentsOf: notifyFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return NotifyConfig(names: j["names"] as? [String: String] ?? [:],
                            alertOn: Set(j["alert_on"] as? [String] ?? ["person", "vehicle"]))
    }

    // MARK: watch.log and CSV logs

    private static let lock = NSLock()
    nonisolated(unsafe) static var onLog: ((String) -> Void)?

    static func log(_ text: String) {
        let line = "\(DateFormatter.logTime.string(from: Date()))  \(text)"
        lock.lock()
        try? FileManager.default.createDirectory(at: events, withIntermediateDirectories: true)
        append(line + "\n", to: events.appendingPathComponent("watch.log"))
        lock.unlock()
        print(line)
        onLog?(text)
    }

    static func append(_ text: String, to url: URL) {
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(text.data(using: .utf8)!)
            try? h.close()
        } else {
            try? text.data(using: .utf8)!.write(to: url)
        }
    }

    static func csvRow(_ file: String, header: [String], _ fields: [String]) {
        let url = events.appendingPathComponent(file)
        lock.lock(); defer { lock.unlock() }
        if !FileManager.default.fileExists(atPath: url.path) { append(header.joined(separator: ",") + "\n", to: url) }
        append(fields.map { $0.contains(",") ? "\"\($0)\"" : $0 }.joined(separator: ",") + "\n", to: url)
    }

    /// Incidents where nothing was recognised (motion only) are kept this long, then moved to the Trash.
    static let nothingKeep: TimeInterval = 24 * 3600

    /// Moves the folders of "nothing recognised" incidents that ended over `nothingKeep` ago to the Trash and drops
    /// their rows from incidents.csv (events.csv keeps its trigger rows). Returns how many incidents were removed.
    @discardableResult
    static func purgeNothingIncidents(now: Date = Date()) -> Int {
        let url = events.appendingPathComponent("incidents.csv")
        var trashed: [URL] = []
        lock.lock()
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            var keep: [Substring] = []
            for (i, line) in text.split(separator: "\n").enumerated() {
                let f = line.split(separator: ",", omittingEmptySubsequences: false)
                if i > 0, f.count >= 8, f[5] == "nothing recognised",
                   let end = DateFormatter.isoSeconds.date(from: String(f[1])), now.timeIntervalSince(end) > nothingKeep {
                    let dir = URL(fileURLWithPath: String(f[7]))
                    if dir.path.hasPrefix(events.path + "/") { trashed.append(dir) }
                    continue
                }
                keep.append(line)
            }
            if !trashed.isEmpty {
                try? (keep.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            }
        }
        lock.unlock()
        let fm = FileManager.default
        var moved = 0
        for dir in trashed where fm.fileExists(atPath: dir.path) {
            guard (try? fm.trashItem(at: dir, resultingItemURL: nil)) != nil else { continue }
            moved += 1
            let day = dir.deletingLastPathComponent()  // the day folder, once it holds nothing else
            if ((try? fm.contentsOfDirectory(atPath: day.path)) ?? ["?"]).allSatisfy({ $0 == ".DS_Store" }) {
                try? fm.trashItem(at: day, resultingItemURL: nil)
            }
        }
        if moved > 0 { log("moved \(moved) incident(s) with nothing recognised, older than a day, to the Trash") }
        return trashed.count
    }

    /// Deletes one incident (the trash button in the list): drops its row from incidents.csv and moves its folder,
    /// and the day folder once empty, to the Trash. events.csv keeps its trigger rows.
    static func deleteIncident(_ folder: URL) {
        let url = events.appendingPathComponent("incidents.csv")
        lock.lock()
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            let keep = text.split(separator: "\n").filter { line in
                let f = line.split(separator: ",", omittingEmptySubsequences: false)
                return !(f.count >= 8 && String(f[7]) == folder.path)
            }
            try? (keep.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        lock.unlock()
        let fm = FileManager.default
        guard folder.path.hasPrefix(events.path + "/"), fm.fileExists(atPath: folder.path),
              (try? fm.trashItem(at: folder, resultingItemURL: nil)) != nil else { return }
        let day = folder.deletingLastPathComponent()
        if ((try? fm.contentsOfDirectory(atPath: day.path)) ?? ["?"]).allSatisfy({ $0 == ".DS_Store" }) {
            try? fm.trashItem(at: day, resultingItemURL: nil)
        }
        log("moved incident \(folder.lastPathComponent) to the Trash (deleted from the list)")
    }

    /// Last `n` incidents from incidents.csv (newest first).
    static func recentIncidents(_ n: Int) -> [IncidentRow] {
        guard let s = try? String(contentsOf: events.appendingPathComponent("incidents.csv"), encoding: .utf8)
        else { return [] }
        return s.split(separator: "\n").dropFirst().suffix(n).reversed().compactMap { line in
            let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 8 else { return nil }
            return IncidentRow(start: f[0], seconds: Int(f[2]) ?? 0, cameras: f[3], recognised: f[5],
                               alert: f[6] == "yes", folder: URL(fileURLWithPath: f[7]))
        }
    }
}

struct IncidentRow: Identifiable, Hashable {
    var id: String { folder.path }
    let start: String, seconds: Int, cameras: String, recognised: String, alert: Bool, folder: URL
    var video: URL { folder.appendingPathComponent("video.mp4") }
    /// "2026-11-30/incident_07-18-38_cam4", how other apps name it (Store.incidentID)
    var incidentID: String { Store.incidentID(folder) }
    var falseAlarm: Bool { Store.falseAlarms.contains(incidentID) }
    /// A person or vehicle was recognised (or the check failed, which alerts anyway); not just motion.
    var real: Bool { recognised != "nothing recognised" }
}

extension DateFormatter {
    static func make(_ f: String) -> DateFormatter {
        let d = DateFormatter(); d.locale = Locale(identifier: "en_US_POSIX"); d.dateFormat = f; return d
    }
    static let logTime = make("yyyy-MM-dd HH:mm:ss")
    static let hms = make("HH:mm:ss")
    static let hm = make("HH:mm")
    static let fileTime = make("HH-mm-ss")
    static let day = make("yyyy-MM-dd")
    static let isoSeconds = make("yyyy-MM-dd'T'HH:mm:ss")
}

extension ISO8601DateFormatter {
    /// "2026-11-27T12:24:36" in local time, as Python's isoformat(timespec="seconds") writes it.
    static let local: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
        f.timeZone = .current
        return f
    }()
}

extension Store {
    /// An incident's folder under events/ as other apps name it (AppLink): "2026-11-30/incident_07-18-38_cam4".
    static func incidentID(_ folder: URL) -> String {
        folder.deletingLastPathComponent().lastPathComponent + "/" + folder.lastPathComponent
    }

    /// The folder of an incident id; nil when the id isn't one (nothing else under events/ can be reached).
    static func incidentFolder(_ id: String) -> URL? {
        guard id.range(of: #"^\d{4}-\d{2}-\d{2}/incident_\d{2}-\d{2}-\d{2}_cam\d$"#, options: .regularExpression) != nil
        else { return nil }
        return events.appendingPathComponent(id)
    }

    /// Incidents marked as a false alarm (Telegram's "False alarm" button, through AppLink): events/false-alarms.csv,
    /// one row per mark or undo, the last one counts. Kept as examples for tuning the detection.
    nonisolated(unsafe) private(set) static var falseAlarms: Set<String> = {
        guard let text = try? String(contentsOf: events.appendingPathComponent("false-alarms.csv"), encoding: .utf8)
        else { return [] }
        var set = Set<String>()
        for line in text.split(separator: "\n").dropFirst() {
            let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3 else { continue }
            if f[2] == "false alarm" { set.insert(f[1]) } else { set.remove(f[1]) }
        }
        return set
    }()

    /// Marks (or unmarks) an incident as a false alarm. Main thread.
    static func setFalseAlarm(_ id: String, _ on: Bool, row: IncidentRow?, why: String) {
        if on { falseAlarms.insert(id) } else { falseAlarms.remove(id) }
        csvRow("false-alarms.csv", header: ["time", "incident", "mark", "recognised", "by"],
               [DateFormatter.isoSeconds.string(from: Date()), id, on ? "false alarm" : "undone", row?.recognised ?? "", why])
        log("incident \(id) (\(row?.recognised ?? "?")) \(on ? "marked as a false alarm" : "no longer a false alarm") (\(why))")
    }
}

/// iPhone alert: CameraBar asks CommandBridge (`do CommandBridge alert`, AppLink), which sends the picture to the
/// Telegram chat. The picture goes as a temporary file (camerabar-alert-*.jpg) that CommandBridge deletes.
/// Throws when it wasn't sent (CommandBridge not running, Telegram refused): the next trigger tries again.
/// (Until 29/11 CameraBar called Telegram itself, and before that also ntfy.)
enum Notifier {
    /// Returns "" (kept for the caller).
    @discardableResult
    static func send(_ cfg: Store.NotifyConfig, cam: Int, time: Date, jpeg: Data, found: Set<String>?,
                     incident: String) throws -> String {
        let name = cfg.names["\(cam)"] ?? "Camera \(cam)"
        let what = [("person", "Person"), ("vehicle", "Vehicle")]
            .filter { found?.contains($0.0) ?? false }.map(\.1).joined(separator: " + ")
        let title = "\(what.isEmpty ? "Motion" : what): \(name)"
        let text = "\(name) at \(DateFormatter.hms.string(from: time))"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("camerabar-alert-\(UUID().uuidString).jpg")
        try jpeg.write(to: file)
        nonisolated(unsafe) let args: [String: Any] = [
            "file": file.path, "title": title, "text": text, "camera": cam, "incident": incident,
            "filename": "cam\(cam)_\(DateFormatter.fileTime.string(from: time)).jpg"]
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var error: String?
        Task { @MainActor in  // called on the events queue: wait for CommandBridge's answer here
            error = await AppLink.perform("CommandBridge", "alert", args, timeout: 45).error
            done.signal()
        }
        done.wait()
        if let error {
            try? FileManager.default.removeItem(at: file)
            let why = error == "not running" ? "CommandBridge is not running" : "CommandBridge: \(error)"
            throw NSError(domain: "notify", code: 1, userInfo: [NSLocalizedDescriptionKey: why])
        }
        return ""
    }
}
