import AppKit
import SwiftUI

/// Menu bar app for the ELRO CS74Q cameras through the Pinnacle Dazzle DVC100: live picture, motion detection
/// per camera, incidents with video, Apple AI pictures, Vision checks and iPhone alerts. 100% Swift
/// (files in this folder: events/, zones.json, notify/notify.json; ~/.config/home-cameras/settings.json).
@main
struct CameraBarApp: App {
    @NSApplicationDelegateAdaptor(ReopenDelegate.self) private var delegate
    @StateObject private var model = CameraModel()

    var body: some Scene {
        MenuBarExtra {
            CameraPanel(model: model)
        } label: {
            MenuIcon(model: model)
        }
        .menuBarExtraStyle(.window)

        // The same panel in a normal window, for when the menu bar icon is hidden (behind the notch on the
        // laptop screen): opening CameraBar again from Finder or Spotlight while it runs shows this window.
        Window("CameraBar", id: "panel") {
            CameraPanel(model: model)
        }
        .windowResizability(.contentSize)

        Window("Cameras", id: "live") {
            LiveView(model: model, large: true)
                .frame(minWidth: 720, minHeight: 576)
                .aspectRatio(720.0 / 576.0, contentMode: .fit)
        }
        .windowResizability(.contentSize)
    }
}

extension Notification.Name { static let showCameraPanel = Notification.Name("CameraBar.showPanel") }

/// Opening the app again while it runs (Finder, Spotlight, `open`) asks for the panel window.
final class ReopenDelegate: NSObject, NSApplicationDelegate {
    private var termSource: DispatchSourceSignal?

    /// pkill / kill (build.sh --run, a shutdown) quit like the Quit button, so a running incident is finished:
    /// its video closed and its row written. Without this, SIGTERM ended the app on the spot.
    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        termSource = src
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: .showCameraPanel, object: nil)
        return false
    }
}

/// The menu bar icon; it is always alive, so it is the view that opens the panel window on request.
struct MenuIcon: View {
    @ObservedObject var model: CameraModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: model.menuIcon)
            .onReceive(NotificationCenter.default.publisher(for: .showCameraPanel)) { _ in
                openWindow(id: "panel")
                NSApp.activate()
            }
    }
}

@MainActor
final class CameraModel: ObservableObject {
    @Published var snapshot = WatchSnapshot()
    @Published var image: NSImage?
    @Published var paused: [Int: Date] = Store.paused
    @Published var alertsOn = Store.alertsOn
    @Published var pauseWhenHome = Store.pauseWhenHome
    @Published var recent: [IncidentRow] = Store.recentIncidents(5000)
    /// "video" requests for incidents still being filmed: answered when they end (CameraAPI.swift)
    var videoWaiters: [(id: String, since: Date, reply: @MainActor (AppLink.Response) -> Void)] = []
    @Published var showAll = false  // incidents list: real only unless the "Show all" box is ticked
    let alertsSetUp = Store.notifyConfig() != nil
    let zones = Zones.load(Store.zonesFile)  // ignore zones per camera, drawn on the live picture
    let names: [String: String] = Store.notifyConfig()?.names ?? [:]
    private let watcher = Watcher()

    // the Wi-Fi bulb (Lamp.swift), when ~/.config/home-lamp/devices.json exists
    let lamp = TuyaLamp()
    @Published var lampOn: Bool?  // nil: not known yet or not reachable
    @Published var lampProblem: String?
    @Published var lampAuto = UserDefaults.standard.bool(forKey: "lampAuto")
    private var lampAutoWanted: Bool?
    private var lampTimer: Timer?

    init() {
        watcher.onSnapshot = { [weak self] s in
            guard let self else { return }
            self.snapshot = s
            if let cg = s.frame?.cgImage { self.image = NSImage(cgImage: cg, size: NSSize(width: 720, height: 576)) }
            self.applyLampAuto()
        }
        watcher.onIncidentFinished = { [weak self] in
            self?.recent = Store.recentIncidents(5000)
            self?.answerVideoWaiters()
        }
        watcher.onAutoResume = { [weak self] cams in
            for c in cams { self?.paused[c] = nil }
            self?.applyLampAuto()
        }
        watcher.start()
        startAppLink()  // the API for the other apps (CameraAPI.swift)
        startLamp()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: nil) { [watcher] _ in watcher.stop() }
    }

    var menuIcon: String {
        if snapshot.noPicture || snapshot.noDazzle { return "video.slash" }
        if snapshot.problem != nil { return "exclamationmark.triangle" }
        if !snapshot.activeIncidents.isEmpty { return "record.circle" }
        if Set(paused.keys) == watcher.watch { return "pause.circle" }
        if alertsSetUp && !alertsOn { return "video.badge.ellipsis" }
        return "video"
    }

    func name(_ cam: Int) -> String { names["\(cam)"] ?? "Camera \(cam)" }

    func toggle(_ cam: Int) {
        let pause = paused[cam] == nil
        if pause { paused[cam] = Date() } else { paused[cam] = nil }
        watcher.setPaused([cam], pause)
        applyLampAuto()
    }

    var allPaused: Bool { Set(paused.keys) == watcher.watch }
    var watched: Set<Int> { watcher.watch }

    func toggleAll() {
        let pause = !allPaused
        if pause { for c in watcher.watch where paused[c] == nil { paused[c] = Date() } } else { paused.removeAll() }
        watcher.setPaused(watcher.watch, pause)
        applyLampAuto()
    }

    // MARK: lamp

    /// Camera 1 is watching: watched, not paused by hand, not held because someone is home.
    var cam1Watching: Bool { watcher.watch.contains(1) && paused[1] == nil && !snapshot.homeHold.contains(1) }

    private func startLamp() {
        guard lamp != nil else { return }
        setLamp(nil, why: nil)
        lampTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.setLamp(nil, why: nil) }  // also picks up changes made in Smart Life
        }
    }

    /// Reads (on == nil) or switches the lamp; `why` goes to the log.
    func setLamp(_ on: Bool?, why: String?, done: ((Result<Bool, TuyaLamp.LampError>) -> Void)? = nil) {
        lamp?.run(on) { result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { done?(result) }
                switch result {
                case .success(let state):
                    self.lampOn = state
                    self.lampProblem = nil
                    if let on, let why { Store.log("lamp \(on ? "on" : "off") (\(why))") }
                case .failure(let e):
                    self.lampOn = nil
                    self.lampProblem = "\(e)"
                    if let on, let why { Store.log("lamp: could not switch it \(on ? "on" : "off") (\(why)): \(e)") }
                }
            }
        }
    }

    func toggleLamp() { setLamp(!(lampOn ?? false), why: "by hand") }

    func setLampAuto(_ on: Bool) {
        lampAuto = on
        UserDefaults.standard.set(on, forKey: "lampAuto")
        Store.log("lamp auto (on while camera 1 watches): \(on ? "on" : "off")")
        lampAutoWanted = nil
        applyLampAuto(now: true)
    }

    /// Auto: the lamp follows camera 1's watching state, switched only when that state changes (so a click by hand
    /// holds until the next change). At start-up it only notes the state: a restart leaves the lamp as it is.
    /// Ticking Auto (`now`) applies it at once. Waits for the first news of who is home, else it would flash on.
    func applyLampAuto(now: Bool = false) {
        guard lamp != nil, lampAuto else { return }
        if pauseWhenHome && snapshot.home == nil && snapshot.presenceProblem == nil { return }  // still checking
        let want = cam1Watching
        if lampAutoWanted == nil && !now { lampAutoWanted = want; return }
        guard want != lampAutoWanted else { return }
        lampAutoWanted = want
        setLamp(want, why: want ? "auto: camera 1 watching" : "auto: camera 1 not watching")
    }

    func setAlerts(_ on: Bool) {
        alertsOn = on
        Store.alertsOn = on
        Store.log("iPhone alerts \(on ? "on" : "off")")
    }

    func setPauseWhenHome(_ on: Bool) {
        pauseWhenHome = on
        Store.pauseWhenHome = on
        Store.log("pause while someone is home: \(on ? "on" : "off")")
        watcher.reapplyPresence()
    }

    /// "Home: Alex", "Nobody home" or why it's unknown.
    var presenceText: String {
        if let home = snapshot.home { return home.isEmpty ? "Nobody home" : "Home: " + home.joined(separator: ", ") }
        return snapshot.presenceProblem.map { "Unknown: \($0)" } ?? "Checking who is home…"
    }

    /// The incidents the list shows: real ones, or all with the "Show all" box ticked.
    var shown: [IncidentRow] { showAll ? recent : recent.filter(\.real) }

    func open(_ row: IncidentRow) {
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: row.video.path) ? row.video : row.folder)
    }

    func delete(_ row: IncidentRow) {
        Store.deleteIncident(row.folder)
        recent.removeAll { $0.id == row.id }
    }

    func openEvents() { NSWorkspace.shared.open(Store.events) }

    /// view.sh / record.sh (the C driver dvc100) hold the Dazzle: stop it so CameraBar can take over.
    func stopOtherCapture() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-x", "dvc100"]
        try? p.run()
    }

    func quit() {
        watcher.stop()
        NSApp.terminate(nil)
    }
}

struct LiveView: View {
    @ObservedObject var model: CameraModel
    var large = false

    var body: some View {
        ZStack {
            Color.black
            if let img = model.image {
                Image(nsImage: img).resizable().interpolation(.high).aspectRatio(720.0 / 576.0, contentMode: .fit)
                    .overlay(GeometryReader { geo in
                        let s = geo.size.width / 720
                        ZStack(alignment: .topLeading) {
                            if model.snapshot.quad && large {  // ignore zones (live window only): darkened, yellow outline
                                ForEach(model.zones.keys.sorted(), id: \.self) { cam in
                                    let path = zonePath(cam, scale: s)
                                    path.fill(Color.black.opacity(0.45))
                                    path.stroke(Color.yellow, lineWidth: 1)
                                }
                            }
                            ForEach(Array(model.snapshot.boxes.enumerated()), id: \.offset) { _, b in
                                Rectangle().stroke(Color.red, lineWidth: 2)
                                    .frame(width: CGFloat(b.w) * s, height: CGFloat(b.h) * s)
                                    .offset(x: CGFloat(b.x) * s, y: CGFloat(b.y) * s)
                            }
                            if model.snapshot.quad {
                                ForEach([1, 2, 3, 4], id: \.self) { cam in
                                    let r = tiles[cam]!
                                    camLabel(cam).font(.system(size: large ? 13 : 9, weight: .semibold))
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                                        .offset(x: CGFloat(r.x + 4) * s, y: CGFloat(r.y + 4) * s)
                                }
                            }
                        }
                    })
            } else {
                Text(model.snapshot.problem ?? "Starting…").foregroundStyle(.secondary).padding()
            }
        }
    }

    private func zonePath(_ cam: Int, scale s: CGFloat) -> Path {
        var path = Path()
        guard let r = tiles[cam] else { return path }
        for poly in model.zones[cam] ?? [] where poly.count > 2 {
            path.addLines(poly.map { CGPoint(x: (CGFloat(r.x) + $0.x) * s, y: (CGFloat(r.y) + $0.y) * s) })
            path.closeSubpath()
        }
        return path
    }

    private func camLabel(_ cam: Int) -> some View {
        let st = model.snapshot.status[cam] ?? "starting"
        let color: Color = st == "paused" ? .orange : st == "home" ? .cyan : st == "motion" ? .red
            : st == "watching" ? .green : .yellow
        let rec = model.snapshot.activeIncidents.contains(cam) ? " ●" : ""
        return Text("\(cam) \(model.name(cam)): \(st)\(rec)").foregroundStyle(color)
    }
}

struct CameraPanel: View {
    @ObservedObject var model: CameraModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: model.menuIcon)
                Text("Home cameras").font(.headline)
                Spacer()
                Text(statusText).font(.caption).foregroundStyle(model.snapshot.problem == nil ? Color.secondary : Color.orange)
            }

            if !model.snapshot.noPicture && !model.snapshot.noDazzle {  // CS74Q off or Dazzle unplugged (said above): only the incidents
                LiveView(model: model)
                    .frame(width: 360, height: 288)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .onTapGesture { openWindow(id: "live"); NSApp.activate() }
                    .help("Click for a larger live view")

                if let p = model.snapshot.problem {
                    HStack {
                        Text(p).font(.caption).foregroundStyle(.orange)
                        if p.contains("in use") {
                            Button("Stop view.sh / record.sh") { model.stopOtherCapture() }.controlSize(.small)
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button(model.allPaused ? "Resume all" : "Pause all") { model.toggleAll() }.buttonStyle(.borderedProminent)
                    ForEach([1, 2, 3, 4], id: \.self) { cam in
                        let home = model.paused[cam] == nil && model.snapshot.homeHold.contains(cam)
                        Button { model.toggle(cam) } label: {
                            Label("\(cam)", systemImage: model.paused[cam] != nil ? "pause.fill" : home ? "house.fill" : "eye")
                        }
                        .tint(model.paused[cam] != nil ? .orange : home ? .cyan : .green)
                        .help("\(model.name(cam)): " + (model.paused[cam] != nil ? "paused - click to resume"
                              : home ? "paused while someone is home - click to pause it also when nobody is"
                              : "watching - click to pause"))
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                    Toggle("Alerts", isOn: Binding(get: { model.alertsOn }, set: { model.setAlerts($0) }))
                        .disabled(!model.alertsSetUp)
                        .help("iPhone alerts for people and vehicles")
                }
                .controlSize(.small)

                HStack(spacing: 6) {
                    Toggle("Pause while someone is home",
                           isOn: Binding(get: { model.pauseWhenHome }, set: { model.setPauseWhenHome($0) }))
                        .help("From PresenceBar (the family's iPhones on the Wi-Fi), through CommandBridge. When it can't tell, the cameras are watched.")
                    Spacer()
                    Text(model.presenceText).font(.caption)
                        .foregroundStyle(model.snapshot.home == nil ? Color.orange : Color.secondary).lineLimit(1)
                }
                .controlSize(.small)
            }

            // hidden while the lamp isn't found (switched off at the wall, away): back by itself within a minute
            if model.lamp != nil, model.lampOn != nil {
                HStack(spacing: 6) {
                    Button { model.toggleLamp() } label: {
                        Label("Lamp", systemImage: model.lampOn == true ? "lightbulb.fill" : "lightbulb")
                            .foregroundStyle(model.lampOn == true ? Color.black : Color.white)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(model.lampOn == true ? .yellow : .gray)
                    .help(model.lampOn == true ? "Lamp on - click to switch it off" : "Lamp off - click to switch it on")
                    Toggle("Auto", isOn: Binding(get: { model.lampAuto }, set: { model.setLampAuto($0) }))
                        .toggleStyle(.checkbox)
                        .help("On while camera 1 (\(model.name(1))) is watching - nobody home and not paused - off otherwise. A click on the lamp holds until camera 1 changes.")
                    Spacer()
                }
                .controlSize(.small)
            }

            Divider()
            HStack {
                Text("Incidents").font(.subheadline.weight(.semibold))
                Toggle("Show all", isOn: $model.showAll)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help("Unticked: only incidents where a person or vehicle was recognised. Ticked: also motion with nothing recognised (light, leaves, birds, cats…), kept one day.")
                Spacer()
                if model.shown.count > 7 {
                    Text("scroll for older").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if model.shown.isEmpty {
                Text(model.showAll ? "None" : "Nothing recognised yet")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(model.shown) { row in
                HStack(spacing: 6) {
                Button { model.open(row) } label: {
                    HStack {
                        Text(when(row.start)).monospacedDigit()
                        Text(camName(row.cameras))
                        Text(row.recognised + (row.falseAlarm ? " · false alarm" : "")).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Text("\(row.seconds / 60):\(String(format: "%02d", row.seconds % 60))").monospacedDigit()
                            .foregroundStyle(.secondary)
                        if row.alert { Image(systemName: "bell.fill").foregroundStyle(.secondary) }
                    }
                    .font(.caption)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open the incident video")
                Button { model.delete(row) } label: {
                    Image(systemName: "trash").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Delete this incident (its folder goes to the Trash)")
                }
                }
              }
              .padding(.trailing, 6)
            }
            .frame(height: 132)  // about 7 rows; older incidents by scrolling

            Divider()
            HStack {
                Button("Events folder") { model.openEvents() }
                Button("Live window") { openWindow(id: "live"); NSApp.activate() }
                Spacer()
                Button("Quit") { model.quit() }
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 384)
    }


    private var statusText: String {
        if model.snapshot.noDazzle { return "Dazzle unplugged" }
        if model.snapshot.noPicture { return "CS74Q off" }
        if model.snapshot.problem != nil { return "not watching" }
        let watching = 4 - Set(model.paused.keys).union(model.snapshot.homeHold).count
        let home = model.snapshot.homeHold.isEmpty ? "" : " (someone home)"
        return watching == 4 ? "watching all 4" : watching == 0 ? "all paused" + home : "watching \(watching) of 4" + home
    }

    /// "13:30" for today, "26/11 15:20" for an earlier day.
    private func when(_ start: String) -> String {
        let time = String(start.dropFirst(11).prefix(5))
        guard start.count >= 10 else { return time }
        let day = String(start.prefix(10))
        if day == DateFormatter.day.string(from: Date()) { return time }
        return "\(day.dropFirst(8).prefix(2))/\(day.dropFirst(5).prefix(2)) \(time)"
    }

    private func camName(_ field: String) -> String {
        field.hasPrefix("cam") ? model.name(Int(field.dropFirst(3)) ?? 0) : field
    }
}
