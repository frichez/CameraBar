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
        var topic: String?, ntfy: String, worker: String?, uploadKey: String?, priority: Int
        var telegramToken: String?, telegramChat: String?
        var names: [String: String], alertOn: Set<String>
        var telegram: Bool { telegramToken != nil && telegramChat != nil }
    }

    /// nil when neither ntfy (`topic`) nor Telegram (`telegram_token` + `telegram_chat`) is set up.
    static func notifyConfig() -> NotifyConfig? {
        guard let d = try? Data(contentsOf: notifyFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        let text = { (k: String) -> String? in
            if let n = j[k] as? NSNumber { return n.stringValue }  // a chat id may be written as a number
            return (j[k] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        let cfg = NotifyConfig(topic: text("topic"), ntfy: text("ntfy") ?? "https://ntfy.sh",
                               worker: text("worker"), uploadKey: text("upload_key"),
                               priority: j["priority"] as? Int ?? 4,
                               telegramToken: text("telegram_token"), telegramChat: text("telegram_chat"),
                               names: j["names"] as? [String: String] ?? [:],
                               alertOn: Set(j["alert_on"] as? [String] ?? ["person", "vehicle", "cat", "dog"]))
        return cfg.topic != nil || cfg.telegram ? cfg : nil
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
    /// A person, vehicle or pet was recognised (or the check failed, which alerts anyway); not just motion.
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

/// iPhone alert, through each channel set up in notify.json:
///   - Telegram: the picture itself goes to the bot chat (sendPhoto) with the text as caption;
///   - ntfy: the picture goes to the Cloudflare Worker (random link, deleted after 3 days), then the short text + link
///     goes through ntfy. If the picture can't be stored, the ntfy alert still goes out as text only.
/// Throws only when no channel delivered; a channel that failed while another worked is reported in `partial`.
enum Notifier {
    static let agent = "dazzle-motion-watch/1.0"  // Cloudflare refuses some default client names (error 1010)

    /// Returns the failures of channels that didn't work while at least one did ("" when all worked).
    @discardableResult
    static func send(_ cfg: Store.NotifyConfig, cam: Int, time: Date, jpeg: Data, found: Set<String>?) throws -> String {
        let name = cfg.names["\(cam)"] ?? "Camera \(cam)"
        let what = [("person", "Person"), ("vehicle", "Vehicle"), ("cat", "Cat"), ("dog", "Dog")]
            .filter { found?.contains($0.0) ?? false }.map(\.1).joined(separator: " + ")
        let title = "\(what.isEmpty ? "Motion" : what): \(name)"
        let text = "\(name) at \(DateFormatter.hms.string(from: time))"
        var sent: [String] = [], failed: [String] = []
        if cfg.telegram {
            if let e = telegram(cfg, title: title, text: text, jpeg: jpeg,
                                filename: "cam\(cam)_\(DateFormatter.fileTime.string(from: time)).jpg") {
                failed.append("Telegram: \(e)")
            } else { sent.append("Telegram") }
        }
        if let topic = cfg.topic {
            do { try ntfy(cfg, topic: topic, cam: cam, time: time, title: title, text: text, jpeg: jpeg); sent.append("ntfy") }
            catch { failed.append("ntfy: \(error.localizedDescription)") }
        }
        if sent.isEmpty {
            throw NSError(domain: "notify", code: 1, userInfo: [NSLocalizedDescriptionKey: failed.joined(separator: "; ")])
        }
        return failed.joined(separator: "; ")
    }

    /// Telegram bot: the photo in the chat, title in bold. nil on success.
    private static func telegram(_ cfg: Store.NotifyConfig, title: String, text: String, jpeg: Data,
                                 filename: String) -> String? {
        guard let token = cfg.telegramToken, let chat = cfg.telegramChat,
              let url = URL(string: "https://api.telegram.org/bot\(token)/sendPhoto") else { return "not set up" }
        let boundary = "camerabar-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        let esc = { (s: String) in s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;") }
        field("chat_id", chat)
        field("caption", "<b>\(esc(title))</b>\n\(esc(text))")
        field("parse_mode", "HTML")
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(jpeg)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        // never log the URL: it holds the bot token
        return sync(req, describe: { data in
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["description"] as? String })
    }

    private static func ntfy(_ cfg: Store.NotifyConfig, topic: String, cam: Int, time: Date, title: String,
                             text: String, jpeg: Data) throws {
        var msg: [String: Any] = ["topic": topic, "title": title, "message": text,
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
                          userInfo: [NSLocalizedDescriptionKey: "sent without picture (\(pictureError))"])
        }
    }

    /// nil on success, else the error text (`describe` can turn an error reply into a readable reason).
    private static func sync(_ req: URLRequest, describe: ((Data) -> String?)? = nil) -> String? {
        let done = DispatchSemaphore(value: 0)
        var err: String?
        URLSession.shared.dataTask(with: req) { data, resp, e in
            if let e { err = (e as? URLError).map { "network error \($0.code.rawValue)" } ?? "network error" }
            else if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                err = "HTTP \(h.statusCode)" + (data.flatMap { describe?($0) }.map { " \($0)" } ?? "")
            }
            done.signal()
        }.resume()
        done.wait()
        return err
    }
}
