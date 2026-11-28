import Foundation

/// What CameraBar says on the Echo through AlexaBridge (AlexaLink.swift). Without AlexaBridge running, nothing.
enum Voice {
    /// "dans l'allée": camera 1 salon, 2 jardin/piscine, 3 terrasse, 4 allée.
    static func place(_ cam: Int) -> String {
        [1: "dans le salon", 2: "au jardin", 3: "sur la terrasse", 4: "dans l'allée"][cam] ?? "caméra \(cam)"
    }

    /// "personne et chat" from "cat + person" (incidents.csv) or a set of Vision labels.
    static func things(_ found: [String]) -> String {
        let fr = ["person": "personne", "vehicle": "véhicule", "cat": "chat", "dog": "chien"]
        let order = ["person", "vehicle", "cat", "dog"]
        let words = order.filter { k in found.contains { $0.hasPrefix(k) } }.map { fr[$0]! }
        return words.isEmpty ? "mouvement" : words.joined(separator: " et ")
    }

    /// Spoken once per incident, when a person, vehicle or pet is first recognised: "Personne détectée dans l'allée."
    static func alert(cam: Int, found: Set<String>) {
        let order = ["person", "vehicle", "cat", "dog"]
        guard let first = order.first(where: found.contains) else { return }
        let word = ["person": "Personne détectée", "vehicle": "Véhicule détecté", "cat": "Chat détecté", "dog": "Chien détecté"][first]!
        AlexaLink.say("\(word) \(place(cam)).")
    }

    /// Today's real incidents (person, vehicle, pet), as the earlier listen-test.sh said them.
    static func summary() -> String {
        let today = DateFormatter.day.string(from: Date())
        let rows = Store.recentIncidents(500).filter { $0.real && $0.start.hasPrefix(today) }  // newest first
        guard let last = rows.first else { return "Aucun incident aujourd'hui." }
        let t = last.start.split(separator: "T").last.map(String.init) ?? ""
        let cam = Int(last.cameras.dropFirst(3)) ?? 0
        let what = things(last.recognised.components(separatedBy: " + "))
        let n = rows.count
        return "\(n) incident\(n > 1 ? "s" : "") aujourd'hui. Dernier à \(t.prefix(2)) heures \(t.dropFirst(3).prefix(2)) : "
            + "\(what) \(place(cam))."
    }
}

extension CameraModel {
    /// "Alexa, quoi de neuf caméras" / "caméras en pause" / "caméras reprise".
    func answer(_ text: String) -> String? {
        let has = { (words: [String]) in words.contains { text.contains($0) } }
        if has(["quoi de neuf", "du nouveau", "resume", "incident"]) { return Voice.summary() }
        if has(["pause", "arrete", "stop", "coupe"]) {
            if !allPaused { toggleAll() }
            return "Caméras en pause."
        }
        if has(["reprise", "reprend", "relance", "active", "surveille", "remets"]) {
            for cam in Array(paused.keys) { toggle(cam) }
            return "Caméras relancées."
        }
        return "Pour les caméras, dites : quoi de neuf, en pause, ou reprise."
    }
}
