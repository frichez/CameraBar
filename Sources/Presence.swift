import Foundation

/// Who is home, from PresenceBar's local service (http://127.0.0.1:8787/presence: the family's iPhones on the Wi-Fi,
/// checked every 5 minutes). Same rules as HeaterBar's FamilyPhones: a reply is only trusted when the service
/// answers, could read the router, and checked it less than 25 minutes ago.
enum Presence {
    struct Reading: Equatable {
        var home: [String]   // who is home, in the service's order
        var checkedAt: Date
        var someoneHome: Bool { !home.isEmpty }
    }

    /// testing: `open CameraBar.app --args -presenceURL http://127.0.0.1:8799/presence`
    static let url = URL(string: UserDefaults.standard.string(forKey: "presenceURL")
                         ?? "http://127.0.0.1:8787/presence")!
    static let maxAge: TimeInterval = 25 * 60

    /// nil + the reason when nothing can be decided from it (then CameraBar keeps watching: safer for a camera).
    static func read(now: Date = Date()) -> (Reading?, String?) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        var body: Data?, failure: String?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let e = error as? URLError {
                failure = e.code == .cannotConnectToHost ? "PresenceBar not running" : "network error \(e.code.rawValue)"
            } else if let error {
                failure = "\(error)"
            } else if (response as? HTTPURLResponse)?.statusCode != 200 {
                failure = "http \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            } else { body = data }
            done.signal()
        }.resume()
        done.wait()
        guard let body else { return (nil, failure) }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let checked = (object["checked_at"] as? NSNumber)?.doubleValue,
              let people = object["people"] as? [[String: Any]] else { return (nil, "unreadable reply") }
        guard object["router_ok"] as? Bool != false else { return (nil, "PresenceBar can't read the router") }
        let checkedAt = Date(timeIntervalSince1970: checked)
        let age = now.timeIntervalSince(checkedAt)
        guard age < maxAge else { return (nil, "PresenceBar's last check is \(Int(age / 60)) min old") }
        let home = people.compactMap { p in p["home"] as? Bool == true ? p["who"] as? String : nil }
        return (Reading(home: home, checkedAt: checkedAt), nil)
    }
}
