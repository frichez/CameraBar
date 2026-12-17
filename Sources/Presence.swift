import Foundation

/// Who is home, as CommandBridge tells it (AppLink event "home": {"home": ["Alex"]}, or {"home": null, "why": "…"} when it
/// can't tell). It comes from PresenceBar (the family's iPhones on the Wi-Fi, checked every 5 minutes); CameraBar doesn't
/// talk to PresenceBar itself. CommandBridge decides when a result is too old to be trusted.
enum Presence {
    struct Reading: Equatable {
        var home: [String]   // who is home, in PresenceBar's order
        var someoneHome: Bool { !home.isEmpty }
    }

    /// CommandBridge sends it at least every 25 minutes while it is known: after this long without, it's unknown.
    static let maxSilence: TimeInterval = 30 * 60

    /// nil + the reason when nothing can be decided from it (then CameraBar keeps watching: safer for a camera).
    static func parse(_ body: [String: Any]) -> (Reading?, String?) {
        if let home = body["home"] as? [String] { return (Reading(home: home), nil) }
        return (nil, body["why"] as? String ?? "unreadable event from CommandBridge")
    }
}
