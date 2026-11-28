import Foundation

/// Who is home, from PresenceBar through AppLink (AppLink.swift: "get PresenceBar", the family's iPhones on the
/// Wi-Fi, checked every 5 minutes). Same rules as HeaterBar's FamilyPhones: a reply is only trusted when PresenceBar
/// answers, could read the router, and checked it less than 25 minutes ago.
enum Presence {
    struct Reading: Equatable {
        var home: [String]   // who is home, in PresenceBar's order
        var checkedAt: Date
        var someoneHome: Bool { !home.isEmpty }
    }

    static let maxAge: TimeInterval = 25 * 60

    /// nil + the reason when nothing can be decided from it (then CameraBar keeps watching: safer for a camera).
    /// Blocks for up to 5 s, so never call it on the main thread.
    static func read(now: Date = Date()) -> (Reading?, String?) {
        guard !Thread.isMainThread else { return (nil, "presence read on the main thread") }
        nonisolated(unsafe) var response: AppLink.Response = .failed("no answer")
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            response = await AppLink.get("PresenceBar", timeout: 5)
            done.signal()
        }
        done.wait()
        guard let object = response.body else {
            return (nil, response.error == "not running" ? "PresenceBar not running" : "PresenceBar: \(response.error ?? "?")")
        }
        guard let checked = (object["checked_at"] as? NSNumber)?.doubleValue,
              let people = object["people"] as? [[String: Any]] else { return (nil, "unreadable reply") }
        guard object["router_ok"] as? Bool != false else { return (nil, "PresenceBar can't read the router") }
        let checkedAt = Date(timeIntervalSince1970: checked)
        let age = now.timeIntervalSince(checkedAt)
        guard age < maxAge else { return (nil, "PresenceBar's last check is \(Int(age / 60)) min old") }
        let home = people.compactMap { p in p["home"] as? Bool == true ? p["who"] as? String : nil }
        return (Reading(home: home, checkedAt: checkedAt), nil)
    }
}
