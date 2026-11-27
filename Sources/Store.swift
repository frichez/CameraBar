import Foundation
import Security

/// Files: events, ignore zones, alert settings, toolbar switches (same formats as the earlier Python watcher).
enum Store {
    static let project: URL = {
        if let p = UserDefaults.standard.string(forKey: "projectDir") { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects/home-cameras")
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

    /// Pause motion detection while someone is home (PresenceBar), on the cameras in `homePauseCameras`.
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

    struct NotifyConfig {
        var topic: String, ntfy: String, worker: String?, uploadKey: String?, priority: Int
        var names: [String: String], alertOn: Set<String>
    }

    static func notifyConfig() -> NotifyConfig? {
        guard let d = try? Data(contentsOf: notifyFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let topic = j["topic"] as? String, !topic.isEmpty else { return nil }
        return NotifyConfig(topic: topic, ntfy: j["ntfy"] as? String ?? "https://ntfy.sh",
                            worker: j["worker"] as? String, uploadKey: j["upload_key"] as? String,
                            priority: j["priority"] as? Int ?? 4, names: j["names"] as? [String: String] ?? [:],
                            alertOn: Set(j["alert_on"] as? [String] ?? ["person", "vehicle", "cat", "dog"]))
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

/// iPhone alert: the picture goes to the Cloudflare Worker (random link, deleted after 3 days), then the short
/// text + link goes through ntfy. If the picture can't be stored, the alert still goes out as text only.
enum Notifier {
    static let agent = "dazzle-motion-watch/1.0"  // Cloudflare refuses some default client names (error 1010)

    static func send(_ cfg: Store.NotifyConfig, cam: Int, time: Date, jpeg: Data, found: Set<String>?) throws {
        let name = cfg.names["\(cam)"] ?? "Camera \(cam)"
        let what = [("person", "Person"), ("vehicle", "Vehicle"), ("cat", "Cat"), ("dog", "Dog")]
            .filter { found?.contains($0.0) ?? false }.map(\.1).joined(separator: " + ")
        var msg: [String: Any] = ["topic": cfg.topic, "title": "\(what.isEmpty ? "Motion" : what): \(name)",
                                  "message": "\(name) at \(DateFormatter.hms.string(from: time))",
                                  "tags": ["rotating_light"], "priority": cfg.priority]
        var pictureError: String?
        if let worker = cfg.worker, let key = cfg.uploadKey {
            var bytes = [UInt8](repeating: 0, count: 24)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let id = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let url = "\(worker.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/img/\(id).jpg"
            var req = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
            req.httpMethod = "PUT"
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            req.setValue(agent, forHTTPHeaderField: "User-Agent")
            req.httpBody = jpeg
            if let e = sync(req) { pictureError = e } else {
                msg["attach"] = url
                msg["filename"] = "cam\(cam)_\(DateFormatter.fileTime.string(from: time)).jpg"
                msg["click"] = url
            }
        }
        var req = URLRequest(url: URL(string: cfg.ntfy)!, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(agent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: msg)
        if let e = sync(req) { throw NSError(domain: "ntfy", code: 1, userInfo: [NSLocalizedDescriptionKey: e]) }
        if let pictureError {
            throw NSError(domain: "worker", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "alert sent without picture (\(pictureError))"])
        }
    }

    /// nil on success, else the error text.
    private static func sync(_ req: URLRequest) -> String? {
        let done = DispatchSemaphore(value: 0)
        var err: String?
        URLSession.shared.dataTask(with: req) { _, resp, e in
            if let e { err = e.localizedDescription }
            else if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { err = "HTTP \(h.statusCode)" }
            done.signal()
        }.resume()
        done.wait()
        return err
    }
}
