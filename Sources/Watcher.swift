import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Live state for the menu bar UI.
struct WatchSnapshot {
    var frame: RGBAImage?
    var boxes: [Rect] = []            // in quad-picture pixels
    var status: [Int: String] = [:]   // camera -> watching / motion / learning / relearning / no picture
    var quad = true
    var running = false
    var problem: String?
    var activeIncidents: Set<Int> = []
    var home: [String]?               // who is home (PresenceBar); nil = unknown
    var presenceProblem: String?      // why it's unknown
    var homeHold: Set<Int> = []       // cameras paused because someone is home
    var noPicture = false             // the CS74Q is off (only black frames): nothing to watch
    var noDazzle = false              // the Dazzle is not plugged in (e.g. laptop away from the Studio Display)
}

/// The motion watcher (Swift port of the earlier Python watcher): capture -> detection per camera tile -> events (composite,
/// Apple AI, Vision, pictures, one iPhone alert per incident) and per-camera incidents with one H.265 video each.
final class Watcher: @unchecked Sendable {  // its state lives on its own queues
    // detection settings (tuned on the CS74Q)
    let threshold: Float = 25, minArea: Float = 0.01, framesNeeded = 3, cooldown: TimeInterval = 10
    static let fps = 25, preFrames = 15, postFrames = 25, settleFrames = 3 * 25
    static let preroll = 5 * 25, incidentGap: TimeInterval = 60, incidentMax: TimeInterval = 15 * 60
    static let visionFrames = 8, closeupMaxShare = 0.6
    /// CS74Q off: the Dazzle keeps sending frames, but pure black (brightness 0-1). A working CS74Q always shows its
    /// on-screen text and grid, even at night with the outdoor cameras black, so 1 s of frames darker than this = off.
    static let blackMax: Float = 12, offFrames = 25
    static let noPictureText = "No picture - is the CS74Q on?"
    let watch: Set<Int> = [1, 2, 3, 4]
    static let vehicleCameras: Set<Int> = [4]  // the driveway: the only camera a car can reach

    var onSnapshot: ((WatchSnapshot) -> Void)?
    var onIncidentFinished: (() -> Void)?

    private let pipeline = DispatchQueue(label: "pipeline", qos: .userInitiated)
    private let worker = DispatchQueue(label: "events", qos: .utility)
    private var capture: DazzleCapture?
    private let busyLock = NSLock()
    private var pipelineBusy = false
    private var stopping = false
    private var sleepAssertion: IOPMAssertionID = 0

    // pipeline-queue state
    private var detectors: [Int: TileDetector] = [:]
    private var ring: [RGBAImage] = []
    private var prerollRing: [Data] = []
    private var active: [Event] = []
    private var incidents: [Int: Incident] = [:]
    private var lastEvent: [Int: Date] = [:]
    private var camSettle: [Int: Int] = [:]
    private var settle = 0, cuts = 0, frameCount = 0
    private var mode: Bool?            // true = quad view
    private var votes: [Bool] = []
    private var prevThumb: [Float]?
    private var blackFrames = 0
    private var pictureOff: Bool?      // nil until the first frames are seen
    private var zones: [Int: [[CGPoint]]] = [:]
    private(set) var paused: [Int: Date] = Store.paused
    private var homeHold: Set<Int> = []          // paused while someone is home (on top of the manual pauses)
    private var homeSince = Date()
    private var presenceKnown: Bool?
    private var presenceTimer: DispatchSourceTimer?
    private var snapshot = WatchSnapshot()
    /// testing: `open CameraBar.app --args -testEventCamera 4` forces one event on camera 4 after 5 s
    private let testCam = UserDefaults.standard.integer(forKey: "testEventCamera")
    private var forced = false, startedAt = Date()

    // worker-queue state
    private let ai = AppleAI()
    /// Person detector (Yolo.swift); nil when Models/YOLOv3FP16.mlmodel is missing: then Vision's scene labels,
    /// the dim-person and the shape rules decide, as before 29/11.
    private lazy var yolo: Yolo? = {
        do { let y = try Yolo(); Store.log("person detector: YOLOv3"); return y }
        catch { Store.log("person detector: no YOLOv3 (\(Yolo.modelURL.path)), using Vision's scene labels"); return nil }
    }()
    private let eventFilter = LineNoiseFilter()
    private var alertFailed = false

    // MARK: start / stop

    func start() {
        stopping = false
        zones = Zones.load(Store.zonesFile)
        Store.log("watching cameras \(watch.sorted()) - events go to \(Store.events.path)")
        Store.log("AI upscaling: \(ai.name)")
        let cfg = Store.notifyConfig()
        Store.log("iPhone notifications: \(cfg == nil ? "not set up" : (Store.alertsOn ? "on" : "switched off") + ", one per incident via Telegram")")
        if !paused.isEmpty {
            Store.log("still paused from before: " + paused.keys.sorted().map {
                "cam\($0) (since \(DateFormatter.make("dd/MM HH:mm").string(from: paused[$0]!)))" }.joined(separator: ", "))
        }
        if !zones.isEmpty { Store.log("ignore zones: " + zones.keys.sorted().map { "cam\($0): \(zones[$0]!.count)" }.joined(separator: ", ")) }
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "CameraBar is watching the cameras" as CFString, &sleepAssertion)
        Store.log("pause while someone is home: " + (Store.pauseWhenHome
            ? "on (cameras \(Store.homePauseCameras.sorted()), from PresenceBar)" : "off"))
        startedAt = Date()
        connect(attempt: 0)
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now(), repeating: 60)  // PresenceBar itself checks every 5 minutes
        t.setEventHandler { [weak self] in self?.checkPresence() }
        t.resume()
        presenceTimer = t
        worker.async { [self] in  // motion-only incidents are kept a day (also after each incident)
            if Store.purgeNothingIncidents() > 0 { DispatchQueue.main.async { self.onIncidentFinished?() } }
            _ = yolo  // load (and compile, the first time) the person detector now, not at the first event
        }
    }

    // MARK: presence (PresenceBar)

    func checkPresence() {
        let (reading, reason) = Presence.read()
        pipeline.async { [self] in applyPresence(reading, reason) }
    }

    private func applyPresence(_ reading: Presence.Reading?, _ reason: String?) {
        if (reading != nil) != presenceKnown {
            if let reason { Store.log("who is home: unknown (\(reason)) - watching as if nobody were home") }
            else if presenceKnown == false { Store.log("who is home: PresenceBar answers again") }
            presenceKnown = reading != nil
        }
        let want: Set<Int> = Store.pauseWhenHome && reading?.someoneHome == true
            ? Store.homePauseCameras.intersection(watch) : []
        if want != homeHold {
            let resumed = homeHold.subtracting(want), held = want.subtracting(homeHold)
            for c in resumed {
                detectors[c] = nil
                camSettle[c] = Self.settleFrames  // relearn: what changed while paused must not trigger
            }
            let cams = { (s: Set<Int>) in s.sorted().map { "cam\($0)" }.joined(separator: ", ") }
            if !held.isEmpty {
                if homeHold.isEmpty { homeSince = Date() }
                Store.log("someone is home: motion detection paused on \(cams(held))")
            }
            if !resumed.isEmpty {
                let secs = Int(Date().timeIntervalSince(homeSince))
                Store.log((want.isEmpty ? (reading == nil ? "home pause ended (presence unknown)"
                                                         : Store.pauseWhenHome ? "nobody home" : "home pause switched off")
                           : "home pause changed") + ": motion detection back on \(cams(resumed))"
                          + " after \(secs / 3600) h \(secs % 3600 / 60) min")
            }
            homeHold = want
        }
        snapshot.home = reading?.home
        snapshot.presenceProblem = reason
        snapshot.homeHold = homeHold
        publish()
    }

    func stop() {
        guard !stopping else { return }  // Quit and the app's shutdown both call this
        stopping = true
        presenceTimer?.cancel()
        presenceTimer = nil
        capture?.stop()
        capture = nil
        pipeline.sync {
            for ev in active { let e = ev; worker.async { self.processEvent(e) } }
            active.removeAll()
            closeAllIncidents()
        }
        worker.sync {}
        if sleepAssertion != 0 { IOPMAssertionRelease(sleepAssertion); sleepAssertion = 0 }
        snapshot.running = false
        publish()
        Store.log("stopped (\(cuts) view switches seen)")
    }

    private func connect(attempt: Int) {
        guard !stopping else { return }
        let c = DazzleCapture()
        c.onFrame = { [weak self] buf in self?.received(buf) }
        c.onStop = { [weak self] reason in
            guard let self, !self.stopping else { return }
            Store.log("video stream ended (\(reason): Mac asleep, Dazzle unplugged or used by another program?) - reconnecting")
            self.pipeline.async { self.closeAllIncidents(); self.prerollRing.removeAll() }
            self.snapshot.running = false
            self.snapshot.problem = "Video stream lost - reconnecting"
            self.publish()
            self.retry(attempt: 1)
        }
        do {
            try c.start()
            capture = c
            snapshot.noDazzle = false
            if attempt > 0 { Store.log("video stream back after \(attempt) attempt(s)") }
            snapshot.running = true
            snapshot.problem = c.signalLocked ? nil : Self.noPictureText
            pipeline.async { [self] in
                detectors.removeAll(); ring.removeAll(); votes.removeAll(); prevThumb = nil; mode = nil
            }
            publish()
        } catch {
            snapshot.running = false
            snapshot.problem = "\(error)"
            if case DazzleCapture.CaptureError.notFound = error { snapshot.noDazzle = true }
            publish()
            if attempt == 0 { Store.log("cannot open the Dazzle: \(error) - retrying") }
            retry(attempt: attempt + 1)
        }
    }

    private func retry(attempt: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + (attempt < 12 ? 5 : 30)) { [weak self] in
            self?.connect(attempt: attempt)
        }
    }

    // MARK: UI requests

    func setPaused(_ cams: Set<Int>, _ pause: Bool) {
        pipeline.async { [self] in
            let now = Date()
            let change = pause ? cams.subtracting(paused.keys) : cams.intersection(paused.keys)
            guard !change.isEmpty else { return }
            for c in change.sorted() {
                if pause { paused[c] = now } else {
                    let secs = Int(now.timeIntervalSince(paused.removeValue(forKey: c)!))
                    detectors[c] = nil
                    camSettle[c] = Self.settleFrames  // relearn: what changed while paused must not trigger
                    Store.log("cam\(c): motion detection resumed after \(secs / 60) min \(secs % 60) s")
                }
            }
            if pause {
                Store.log("motion detection paused on " + change.sorted().map { "cam\($0)" }.joined(separator: ", ")
                          + (watch.isSubset(of: paused.keys) ? " (all cameras paused)" : ""))
            }
            Store.paused = paused
        }
    }

    // MARK: pipeline

    private func received(_ buf: UnsafeBufferPointer<UInt8>) {
        busyLock.lock()
        if pipelineBusy { busyLock.unlock(); return }  // still working on the previous frame: drop this one
        pipelineBusy = true
        busyLock.unlock()
        let data = Data(buffer: buf)
        pipeline.async { [self] in
            process(data)
            busyLock.lock(); pipelineBusy = false; busyLock.unlock()
        }
    }

    private func process(_ yuyv: Data) {
        let frame = yuyv.withUnsafeBytes {
            RGBAImage(yuyv: $0.bindMemory(to: UInt8.self), width: DazzleCapture.width, height: DazzleCapture.height)
        }
        frameCount += 1
        let gray = frame.gray()
        if pictureCheck(gray) { return }
        let thumb = ViewCheck.thumb(gray, frame.width, frame.height)
        if ViewCheck.cut(prevThumb, thumb) {
            cuts += 1
            settle = Self.settleFrames
            detectors.removeAll(); votes.removeAll(); ring.removeAll()
        }
        prevThumb = thumb
        if blackFrames == 0 && (frameCount % 5 == 1 || votes.isEmpty) {  // a black frame says nothing about the view
            votes.append(ViewCheck.isQuad(gray, frame.width, frame.height))
            if votes.count > 5 { votes.removeFirst() }
            let vote = votes.filter { $0 }.count * 2 > votes.count
            if vote != mode {
                mode = vote
                settle = Self.settleFrames
                detectors.removeAll()
                Store.log("view: \(vote ? "quad" : "full")")
            }
        }

        // running events collect their camera's next frames
        for ev in active { ev.frames.append(frame.crop(ev.region)); ev.remaining -= 1 }
        for ev in active where ev.remaining <= 0 || ev.cutCount != cuts {
            if ev.cutCount == cuts { let e = ev; worker.async { self.processEvent(e) } }
        }
        active.removeAll { $0.remaining <= 0 || $0.cutCount != cuts }

        var boxes: [Rect] = []
        var status: [Int: String] = [:]
        if settle > 0 {
            settle -= 1
        } else if mode == true {  // full screen = the CS74Q menu or one camera shown big: no events
            for cam in watch.sorted() where paused[cam] == nil && !homeHold.contains(cam) {
                let r = tiles[cam]!
                let det = detectors[cam] ?? TileDetector(threshold: threshold, minArea: minArea,
                                                         framesNeeded: framesNeeded, zones: zones[cam] ?? [], tile: r)
                detectors[cam] = det
                var (hit, box) = det.update(frame.crop(r))
                if let s = camSettle[cam], s > 0 { camSettle[cam] = s - 1; hit = false; box = nil }
                if cam == testCam && !forced && Date().timeIntervalSince(startedAt) > 5 {
                    forced = true; hit = true; box = Rect(x: r.w / 4, y: r.h / 4, w: r.w / 2, h: r.h / 2)
                    Store.log("forcing a test event on cam\(cam)")
                }
                if let box { boxes.append(box.offset(r.x, r.y)) }
                if hit { incidents[cam]?.lastMotion = Date() }
                if hit, Date().timeIntervalSince(lastEvent[cam] ?? .distantPast) > cooldown {
                    lastEvent[cam] = Date()
                    let inc = incidents[cam] ?? startIncident(cam, r)
                    let ev = Event(cam: cam, region: r, box: box, pre: ring.map { $0.crop(r) }, cutCount: cuts,
                                   incident: inc)
                    active.append(ev)
                    Store.log("[\(DateFormatter.hms.string(from: ev.time))] motion on cam\(cam)")
                }
            }
        }
        for cam in watch {
            status[cam] = paused[cam] != nil ? "paused" : homeHold.contains(cam) ? "home"
                : (camSettle[cam] ?? 0) > 0 ? "relearning"
                : settle > 0 ? "starting" : detectors[cam]?.status ?? "starting"
        }
        ring.append(frame)
        if ring.count > Self.preFrames { ring.removeFirst() }

        for (cam, inc) in incidents {
            inc.writer?.append(frame.crop(inc.region))
            if inc.over && !active.contains(where: { $0.incident === inc }) {
                incidents[cam] = nil
                worker.async { self.finishIncident(inc) }  // after its events in the queue
            }
        }
        if incidents.count < watch.count {
            prerollRing.append(yuyv)
            if prerollRing.count > Self.preroll { prerollRing.removeFirst() }
        }

        if frameCount % 5 == 0 {  // the menu bar's live picture, 5 times a second
            snapshot.frame = frame
            snapshot.boxes = boxes
            snapshot.status = status
            snapshot.quad = mode ?? true
            snapshot.activeIncidents = Set(incidents.keys)
            publish()
        }
    }

    private func startIncident(_ cam: Int, _ r: Rect) -> Incident {
        let inc = Incident(cam: cam, region: r)
        inc.writer?.appendYUYV(prerollRing, region: r)
        incidents[cam] = inc
        Store.log("[\(DateFormatter.hms.string(from: inc.start))] incident started -> \(inc.dir.path)")
        return inc
    }

    /// Watches for the CS74Q being switched off (pure black frames) and back on. True = no picture: skip this frame.
    private func pictureCheck(_ gray: [Float]) -> Bool {
        blackFrames = (gray.max() ?? 0) < Self.blackMax ? blackFrames + 1 : 0
        if blackFrames >= Self.offFrames {
            guard pictureOff != true else { return true }
            pictureOff = true
            Store.log("no picture (CS74Q off?) - not watching until it's back")
            closeAllIncidents()
            active.removeAll(); ring.removeAll(); prerollRing.removeAll()
            detectors.removeAll(); votes.removeAll(); prevThumb = nil; mode = nil
            snapshot.noPicture = true
            snapshot.problem = Self.noPictureText
            snapshot.frame = nil; snapshot.boxes = []; snapshot.activeIncidents = []
            publish()
            return true
        }
        if blackFrames > 0 && pictureOff == true { return true }  // still off: the first frame with a picture brings it back
        if pictureOff != false {
            if pictureOff == true { Store.log("picture back (CS74Q on) - watching again") }
            pictureOff = false
            settle = Self.settleFrames
            snapshot.noPicture = false
            if snapshot.problem == Self.noPictureText { snapshot.problem = nil }
            publish()
        }
        return false
    }

    private func closeAllIncidents() {
        for (_, inc) in incidents { worker.async { self.finishIncident(inc) } }
        incidents.removeAll()
    }

    private func publish() {
        let s = snapshot
        DispatchQueue.main.async { self.onSnapshot?(s) }
    }

    // MARK: worker: events and incidents

    private func processEvent(_ ev: Event) {
        let raw = ev.frames
        guard !raw.isEmpty else { return }
        let clean = raw.map { eventFilter.apply($0) }  // line noise out first: the subject comes from one frame
        let (composite, best, box) = Composite.compose(clean, trigger: ev.triggerIndex)
        let evBox = box ?? ev.box
        let tile = eventFilter.apply(composite)
        let inc = ev.incident
        let camName = "cam\(ev.cam)"
        let stem = "\(camName)_\(DateFormatter.fileTime.string(from: ev.time))"
        let dir = inc.dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let size = (tile.width * 3, tile.height * 3), scale = 3

        var rawBig = raw[best].enlargedNearest(size.0, size.1)
        if let b = evBox {
            rawBig.strokeRect(Rect(x: b.x * scale, y: b.y * scale, w: b.w * scale, h: b.h * scale),
                              color: CGColor(red: 1, green: 0, blue: 0, alpha: 1), width: 3)
        }
        let aiPic = ai.upscale(tile, to: size)

        var person: RGBAImage?
        if let b = evBox {
            let tw = tile.width, th = tile.height, pad = max(8, b.w / 6)
            let x0 = max(0, b.x - pad), y0 = max(0, b.y - pad)
            let x1 = min(tw, b.x + b.w + pad), y1 = min(th, b.y + b.h + pad)
            if Double(x1 - x0) <= Self.closeupMaxShare * Double(tw) && Double(y1 - y0) <= Self.closeupMaxShare * Double(th) {
                let crop = clean[best].crop(Rect(x: x0, y: y0, w: x1 - x0, h: y1 - y0))
                let pw = crop.width * size.1 / crop.height
                person = ai.upscale(crop, to: (pw, size.1)) ?? crop.resized(pw, size.1)
            }
        }

        var panels = [rawBig]
        panels[0].label("\(camName) \(DateFormatter.logTime.string(from: ev.time)) - raw")
        if var a = aiPic {
            a.label(ai.name); panels.append(a)
            aiPic!.writeJPEG(dir.appendingPathComponent("\(stem)_ai.jpg"))
        } else {
            tile.resized(size.0, size.1).writeJPEG(dir.appendingPathComponent("\(stem)_clean.jpg"))
        }
        if let p = person {
            var pl = p; pl.label("person close-up"); panels.append(pl)
            p.writeJPEG(dir.appendingPathComponent("\(stem)_person.jpg"))
        }
        RGBAImage.hstack(panels).writeJPEG(dir.appendingPathComponent("\(stem)_compare.jpg"), quality: 0.92)

        // what is it? AI picture + close-up + 8 frames spread over the event, 4x enlarged
        let picks = Set((0..<Self.visionFrames).map { $0 * (clean.count - 1) / (Self.visionFrames - 1) }).sorted()
        var visionImages = [aiPic ?? tile.resized(size.0, size.1)]
        visionImages += picks.map { clean[$0].resized(clean[$0].width * 4, clean[$0].height * 4) }
        let before = clean[0].resized(clean[0].width * 4, clean[0].height * 4)  // pre-roll: before the motion
        let detector = yolo
        var found = Recognition.recognise(visionImages, closeup: person, before: before, scenePeople: detector == nil)
        // YOLO: a person inside the motion, on AI-enlarged crops of 3 frames (trigger, +0.5 s, +1 s). Counted per
        // incident: one frame at 0.6, or two at 0.3, or the whole AI picture at 0.45. Not with light at the lens
        // (insects at night: 0.4).
        var byYolo = false, yoloBest: Float = 0
        if let detector, let b = evBox, found != nil {
            let picks = [ev.triggerIndex, ev.triggerIndex + 12, ev.triggerIndex + 24].map { min($0, clean.count - 1) }
            let glare = Self.glare(raw, box: b)
            let scores = glare ? [] : picks.compactMap {
                detector.score(clean[$0], box: b, enlarge: { [ai] in ai.upscale($0, to: $1) })?.person }
            // and the whole AI picture: a dim person can be lost on the enlarged crop; at 0.45 it counts by itself
            let whole = glare ? 0 : detector.scoreWhole(aiPic ?? tile.resized(size.0, size.1), box: b,
                                                        tile: (tile.width, tile.height))?.person ?? 0
            yoloBest = max(scores.max() ?? 0, whole)
            inc.yoloStrong += scores.filter { $0 >= Yolo.personStrong }.count + (whole >= Yolo.wholeMin ? 1 : 0)
            inc.yoloHits += scores.filter { $0 >= Yolo.personMin }.count
            if (inc.yoloStrong >= 1 || inc.yoloHits >= 2), !found!.contains("person") {
                found!.insert("person"); byYolo = true
            }
        }
        // shape rule: a walking person far away is too small for Vision, but makes a tall, narrow motion box
        // (2.5-3.3 times taller than wide); birds, leaves and shadows make wide or square ones (0.2-1.1).
        // Not light at the lens (glare) nor something falling past it in a flash (Flash in Motion.swift).
        var byShape = false
        if detector == nil, var f = found, !f.contains("person"), let b = evBox, Self.uprightShape(b, tileHeight: tile.height),
           !Self.glare(raw, box: b), !Flash.passing(clean, box: b, trigger: ev.triggerIndex) {
            f.insert("person"); found = f; byShape = true
        }
        // lights rule: at night Vision sees no car, only its headlights: two bright round lights side by side, or,
        // close up, both glaring into one dumbbell-shaped blob, inside the motion, in at least 2 of the event's
        // frames (Headlights in AppleAI.swift). Only where a car can come: indoors a window or a lamp can look alike.
        var byLights = false
        if var f = found, !f.contains("vehicle"), let b = evBox, Self.vehicleCameras.contains(ev.cam),
           clean.lazy.filter({ Headlights.pair($0, inside: b) || Headlights.merged($0, inside: b) }).prefix(2).count == 2 {
            f.insert("vehicle"); found = f; byLights = true
        }
        let seen = found == nil ? "check failed" : (found!.isEmpty ? "nothing recognised"
            : found!.sorted().map { $0 == "person" && byShape ? "person (shape)"
                : $0 == "person" && byYolo ? "person (YOLO)"
                : $0 == "vehicle" && byLights ? "vehicle (lights)" : $0 }.joined(separator: " + "))

        let b = evBox
        Store.csvRow("events.csv", header: ["time", "camera", "box_x", "box_y", "box_w", "box_h", "files", "recognised"],
                     [DateFormatter.isoSeconds.string(from: ev.time), camName, b.map { "\($0.x)" } ?? "",
                      b.map { "\($0.y)" } ?? "", b.map { "\($0.w)" } ?? "", b.map { "\($0.h)" } ?? "",
                      dir.appendingPathComponent(stem).path, seen])
        Store.log("[\(DateFormatter.hms.string(from: ev.time))] saved \(camName) event (\(seen))\(detector != nil && evBox != nil ? String(format: ", YOLO person %.2f", yoloBest) : "") -> \(dir.appendingPathComponent(stem).path)_compare.jpg")

        inc.triggers += 1
        inc.found.formUnion(found ?? [])
        let cfg = Store.notifyConfig()
        let relevant = found == nil || !found!.isDisjoint(with: cfg?.alertOn ?? ["person", "vehicle"])
        if let f = found, relevant, !inc.announced {  // AppLink event, once per incident (CommandBridge may say it)
            inc.announced = true
            let body: [String: Any] = ["camera": ev.cam, "time": DateFormatter.isoSeconds.string(from: ev.time),
                                       "found": f.intersection(cfg?.alertOn ?? ["person", "vehicle"]).sorted(),
                                       "alerts_on": Store.alertsOn]
            DispatchQueue.main.async { AppLink.send(event: "incident", body) }
        }
        if inc.firstStem == nil { inc.firstStem = stem }
        if relevant && inc.relevantStem == nil { inc.relevantStem = stem }
        guard let cfg, Store.alertsOn, !inc.alerted else { return }  // check failed counts as relevant: better too many than a miss
        guard relevant, let jpeg = phoneImage(aiPic ?? tile.resized(size.0, size.1), box: evBox, tile: tile, person: person)
        else { return }
        do {
            let partial = try Notifier.send(cfg, cam: ev.cam, time: ev.time, jpeg: jpeg, found: found)
            if !partial.isEmpty { Store.log("alert sent, but one channel failed: \(partial)") }
            inc.alerted = true
            inc.sentStem = stem
            if alertFailed { Store.log("notifications working again") }
            alertFailed = false
        } catch {
            if !alertFailed { Store.log("notification failed: \(error.localizedDescription)") }
            alertFailed = true
        }
    }

    /// One set of pictures per incident (_compare, _ai, _person): the trigger whose picture went to the iPhone,
    /// else the first one with a person / vehicle, else the first trigger. The others are deleted.
    static func keepOnePictureSet(_ dir: URL, keep: String?) {
        guard let keep, let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for f in files where f.hasPrefix("cam") && f.hasSuffix(".jpg") && !f.hasPrefix(keep + "_") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// Motion box at least twice as tall as wide and at least 15 % of the picture's height: counted as a person.
    /// At night, a motion box that is partly white-hot is light on something at the lens (an insect or a web lit by
    /// the camera's own infrared), not a body: a person at night is grey. White-hot share of the box on 27-28/11:
    /// people at night 0-0.3 %, the insects on camera 4 that the shape rule took for a person 8-17 %. Two frames of
    /// the event are enough: its first frames come from before the trigger, when the insect may not be there yet.
    static func glare(_ frames: [RGBAImage], box b: Rect) -> Bool {
        let shares = frames.compactMap { f -> Float? in
            let g = f.gray()
            guard !g.isEmpty, g.reduce(0, +) / Float(g.count) < Headlights.darkMean else { return nil }
            let x = max(0, b.x), y = max(0, b.y), w = min(f.width, b.x + b.w) - x, h = min(f.height, b.y + b.h) - y
            guard w > 2, h > 2 else { return nil }
            let c = f.crop(Rect(x: x, y: y, w: w, h: h)).gray()
            return Float(c.filter { $0 >= Headlights.bright }.count) / Float(c.count)
        }
        return shares.filter { $0 >= 0.04 }.count >= 2
    }

    static func uprightShape(_ b: Rect, tileHeight: Int) -> Bool {
        b.w > 0 && Double(b.h) >= 2 * Double(b.w) && Double(b.h) >= 0.15 * Double(tileHeight)
    }

    /// AI picture with the motion box, 1000 px wide, and the close-up below (fitted in 1000x700).
    private func phoneImage(_ main: RGBAImage, box: Rect?, tile: RGBAImage, person: RGBAImage?) -> Data? {
        var img = main
        if let b = box {
            let s = Double(img.width) / Double(tile.width)
            img.strokeRect(Rect(x: Int(Double(b.x) * s), y: Int(Double(b.y) * s), w: Int(Double(b.w) * s), h: Int(Double(b.h) * s)),
                           color: CGColor(red: 1, green: 0, blue: 0, alpha: 1), width: 4)
        }
        img = img.resized(1000, img.height * 1000 / img.width)
        if let p = person {
            let f = min(1000 / Double(p.width), 700 / Double(p.height))
            let close = p.resized(max(1, Int(Double(p.width) * f)), max(1, Int(Double(p.height) * f)))
            var strip = RGBAImage(width: 1000, height: close.height, fill: 24)
            let x0 = (1000 - close.width) / 2
            for row in 0..<close.height {
                let s = row * close.width * 4, d = (row * 1000 + x0) * 4
                strip.data.replaceSubrange(d..<(d + close.width * 4), with: close.data[s..<(s + close.width * 4)])
            }
            strip.label("close-up", size: 22)
            img = RGBAImage.vstack([img, strip])
        }
        return img.jpegData(quality: 0.85)
    }

    private func finishIncident(_ inc: Incident) {
        inc.end = Date()
        inc.writer?.finish()
        Self.keepOnePictureSet(inc.dir, keep: inc.sentStem ?? inc.relevantStem ?? inc.firstStem)
        let secs = Int(inc.end!.timeIntervalSince(inc.start))
        let seen = inc.found.isEmpty ? "nothing recognised" : inc.found.sorted().joined(separator: " + ")
        Store.csvRow("incidents.csv", header: ["start", "end", "seconds", "cameras", "triggers", "recognised", "alert_sent", "folder"],
                     [DateFormatter.isoSeconds.string(from: inc.start), DateFormatter.isoSeconds.string(from: inc.end!),
                      "\(secs)", "cam\(inc.cam)", "\(inc.triggers)", seen, inc.alerted ? "yes" : "no", inc.dir.path])
        Store.log("incident \(DateFormatter.hms.string(from: inc.start))-\(DateFormatter.hms.string(from: inc.end!)) "
                  + "(\(secs / 60) min \(secs % 60) s, cam\(inc.cam), \(seen), \(inc.triggers) trigger(s), alert "
                  + "\(inc.alerted ? "sent" : "not sent")) -> \(inc.dir.path)/video.mp4")
        Store.purgeNothingIncidents()
        DispatchQueue.main.async { self.onIncidentFinished?() }
    }
}

final class Event {
    let cam: Int, region: Rect, box: Rect?, cutCount: Int, time = Date(), triggerIndex: Int
    let incident: Incident
    var frames: [RGBAImage]
    var remaining = Watcher.postFrames
    init(cam: Int, region: Rect, box: Rect?, pre: [RGBAImage], cutCount: Int, incident: Incident) {
        self.cam = cam; self.region = region; self.box = box; self.cutCount = cutCount; self.incident = incident
        frames = pre; triggerIndex = pre.count
    }
}

/// Everything one camera sees while its motion goes on, until 60 s of calm on that camera: one folder
/// events/<day>/incident_<HH-MM-SS>_camN/ with one video, the pictures of each trigger and at most one alert.
final class Incident {
    let cam: Int, region: Rect, start = Date(), dir: URL
    var lastMotion = Date(), end: Date?
    var found = Set<String>(), alerted = false, triggers = 0
    var yoloHits = 0, yoloStrong = 0  // frames of this incident where YOLO saw a person at 0.3 / 0.6 (Watcher)
    var announced = false  // "incident" AppLink event already sent
    var firstStem: String?, relevantStem: String?, sentStem: String?  // which trigger's pictures to keep
    let writer: VideoWriter?
    init(cam: Int, region: Rect) {
        self.cam = cam; self.region = region
        dir = Store.events.appendingPathComponent(DateFormatter.day.string(from: start))
            .appendingPathComponent("incident_\(DateFormatter.fileTime.string(from: start))_cam\(cam)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writer = VideoWriter(url: dir.appendingPathComponent("video.mp4"), tileWidth: region.w, tileHeight: region.h,
                             label: "cam\(cam)")
    }
    var over: Bool {
        Date().timeIntervalSince(lastMotion) > Watcher.incidentGap || Date().timeIntervalSince(start) > Watcher.incidentMax
    }
}
