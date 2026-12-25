import AppKit
import CoreGraphics
import Foundation

/// Live state for the menu bar UI.
struct WatchSnapshot {
    var frame: RGBAImage?
    var boxes: [Rect] = []            // in quad-picture pixels
    var status: [Int: String] = [:]   // camera -> watching / motion / learning / relearning / no picture
    var quad = true
    var running = false
    var problem: String?
    var activeIncidents: Set<Int> = []
    var home: [String]?               // who is home (PresenceBar, through CommandBridge); nil = unknown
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
    static let liveEvery = 12  // frames between two live YOLO checks of a camera (0.5 s)
    /// CS74Q off: the Dazzle keeps sending frames, but pure black (brightness 0-1). A working CS74Q always shows its
    /// on-screen text and grid, even at night with the outdoor cameras black, so 1 s of frames darker than this = off.
    static let blackMax: Float = 12, offFrames = 25
    static let noPictureText = "No picture - is the CS74Q on?"
    let watch: Set<Int> = [1, 2, 3, 4]
    static let vehicleCameras: Set<Int> = [4]  // the driveway: the only camera a car can reach

    var onSnapshot: ((WatchSnapshot) -> Void)?
    var onIncidentFinished: (() -> Void)?
    /// Cameras paused by hand that watch again because the house emptied (applyPresence).
    var onAutoResume: ((Set<Int>) -> Void)?

    private let pipeline = DispatchQueue(label: "pipeline", qos: .userInitiated)
    private let worker = DispatchQueue(label: "events", qos: .utility)
    /// Everything about the Dazzle (connect, retry, frozen, stop) happens on this queue, one step at a time. Until
    /// 25/12 a sleep of the Mac could start several series of reconnections side by side ("stream ended" and "frozen"
    /// at the same second), with several threads opening the Dazzle and changing the snapshot: the app crashed.
    private let usb = DispatchQueue(label: "usb", qos: .userInitiated)
    private var capture: DazzleCapture?  // usb queue; nil = a connection is being tried
    private let busyLock = NSLock()
    private var pipelineBusy = false
    private var stopping: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return isStopping }
        set { stateLock.lock(); isStopping = newValue; stateLock.unlock() }
    }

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
    private var someoneHome: Bool?  // the last known answer (nil: not known yet)
    private var presenceTimer: DispatchSourceTimer?  // no news from CommandBridge (pipeline)
    /// Frozen picture: on 3/12 the Dazzle kept giving the same frame (or none) from about 13:50 to 19:26 without any
    /// USB error, so nothing was watched and an arrival was missed. A live analogue picture always has some noise, so
    /// two identical frames in a row mean it's stuck. `lastFresh` is when the last new frame came (a black frame,
    /// CS74Q off, counts as new: that has its own check); the watchdog reconnects after `frozenAfter` seconds.
    static let frozenAfter: TimeInterval = 15
    private let freshLock = NSLock()
    private var lastFresh = Date(), prevSample: [UInt8] = []
    private var stallTimer: DispatchSourceTimer?
    /// The "picture" AppLink event (CommandBridge may say it): the cameras had no live picture for `lostAfter`
    /// seconds (frozen or lost stream, Dazzle error, or the CS74Q off), and again when it is back. `lastLive` is when
    /// a frame last changed from the one before (not reset by a reconnect, so a Dazzle that freezes again after each
    /// reconnect still counts as lost). An unplugged Dazzle is not lost: that is the laptop taken away.
    static let lostAfter: TimeInterval = 120
    private var lastLive = Date(), lastTick = Date(), noPictureSince: Date?, pictureLost = false
    private var bridgeObserver: NSKeyValueObservation?  // CommandBridge quitting
    @MainActor private var bridgeRunning = false
    private var lastPresence: (reading: Presence.Reading?, reason: String?) = (nil, nil)  // pipeline
    /// Read and changed from several queues, so only through `snapshot` (a copy) and `update`.
    private let stateLock = NSLock()
    private var state = WatchSnapshot(), isStopping = false
    private var snapshot: WatchSnapshot { stateLock.lock(); defer { stateLock.unlock() }; return state }
    /// testing: `open CameraBar.app --args -testEventCamera 4` forces one event on camera 4 after 5 s
    private let testCam = UserDefaults.standard.integer(forKey: "testEventCamera")
    private var forced = false, startedAt = Date()
    /// Live YOLO check (see liveCheck): the detector once loaded, whether a check is running, and the cameras where
    /// it saw a person (with the motion box), to start an event at once.
    private var liveYolo: Yolo?, liveBusy = Set<Int>(), liveForce: [Int: (box: Rect, found: String)] = [:]
    // live headlight check (lightCheck): its own queue and line-noise filter, frames waiting on it
    private let lightsQueue = DispatchQueue(label: "lights", qos: .userInitiated)
    private let lightsFilter = LineNoiseFilter()
    private var lightsPending = 0
    private let liveQueue = DispatchQueue(label: "yolo-live", qos: .userInitiated)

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
        Store.log("iPhone notifications: \(cfg == nil ? "not set up" : (Store.alertsOn ? "on" : "switched off") + ", one per incident, sent by CommandBridge (Telegram)")")
        if !paused.isEmpty {
            Store.log("still paused from before: " + paused.keys.sorted().map {
                "cam\($0) (since \(DateFormatter.make("dd/MM HH:mm").string(from: paused[$0]!)))" }.joined(separator: ", "))
        }
        if !zones.isEmpty { Store.log("ignore zones: " + zones.keys.sorted().map { "cam\($0): \(zones[$0]!.count)" }.joined(separator: ", ")) }
        // No keep-awake: the Mac sleeps when idle, as macOS is set, and the
        // cameras are watched only while it is awake (your choice, 2026-12-07).
        Store.log("pause while someone is home: " + (Store.pauseWhenHome
            ? "on (cameras \(Store.homePauseCameras.sorted()), from CommandBridge)" : "off"))
        startedAt = Date()
        usb.async { self.connect(attempt: 0) }
        let st = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "watchdog", qos: .utility))
        st.schedule(deadline: .now() + 5, repeating: 5)
        st.setEventHandler { [weak self] in
            self?.checkPictureLost()
            self?.usb.async { self?.checkFrozen() }
        }
        st.resume()
        stallTimer = st
        // Who is home: CameraBar asks nobody, CommandBridge sends it (the AppLink event "home", Presence.swift) at
        // the start, at each change and at least every 25 minutes. The timer is for when it doesn't.
        let t = DispatchSource.makeTimerSource(queue: pipeline)
        t.schedule(deadline: .now() + 60, repeating: .never)
        t.setEventHandler { [weak self] in self?.presenceMissing() }
        t.resume()
        presenceTimer = t
        DispatchQueue.main.async { [weak self] in
            AppLink.onEvent(from: "CommandBridge") { [weak self] _, type, body in
                guard type == "home" else { return }
                let (reading, reason) = Presence.parse(body)
                self?.pipeline.async { self?.heardPresence(reading, reason) }
            }
            if !AppLink.isRunning("CommandBridge") { self?.pipeline.async { self?.presenceMissing() } }
            // NSWorkspace's quit notification is never sent for menu bar apps (LSUIElement): the list is observed instead
            self?.bridgeRunning = AppLink.isRunning("CommandBridge")
            self?.bridgeObserver = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
                DispatchQueue.main.async { self?.bridgeMayHaveQuit() }
            }
        }
        worker.async { [self] in  // motion-only incidents are kept a day (also after each incident)
            if Store.purgeNothingIncidents() > 0 { DispatchQueue.main.async { self.onIncidentFinished?() } }
            let y = yolo  // load (and compile, the first time) the person detector now, not at the first event
            pipeline.async { self.liveYolo = y }
        }
    }

    // MARK: presence (PresenceBar, through CommandBridge)

    /// On the pipeline, at each "home" event.
    private func heardPresence(_ reading: Presence.Reading?, _ reason: String?) {
        guard !stopping else { return }
        presenceTimer?.schedule(deadline: .now() + Presence.maxSilence, repeating: .never)
        lastPresence = (reading, reason)
        applyPresence(reading, reason)
    }

    @MainActor private func bridgeMayHaveQuit() {
        let now = AppLink.isRunning("CommandBridge")
        defer { bridgeRunning = now }
        guard bridgeRunning, !now else { return }
        // maybe only restarting: it sends who is home a few seconds after its start
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, !AppLink.isRunning("CommandBridge") else { return }
            self.pipeline.async { self.presenceMissing() }
        }
    }

    /// On the pipeline: nothing from CommandBridge for too long, or it isn't running.
    private func presenceMissing() {
        guard !stopping else { return }
        DispatchQueue.main.async { [self] in
            let reason = AppLink.isRunning("CommandBridge") ? "nothing from CommandBridge" : "CommandBridge not running"
            pipeline.async { [self] in
                lastPresence = (nil, reason)
                applyPresence(nil, reason)
            }
        }
    }

    /// The "Pause while someone is home" switch was changed: apply what is known.
    func reapplyPresence() {
        pipeline.async { [self] in applyPresence(lastPresence.reading, lastPresence.reason) }
    }

    private func applyPresence(_ reading: Presence.Reading?, _ reason: String?) {
        if (reading != nil) != presenceKnown {
            if let reason { Store.log("who is home: unknown (\(reason)) - watching as if nobody were home") }
            else if presenceKnown == false { Store.log("who is home: known again") }
            presenceKnown = reading != nil
        }
        // the house just emptied: a camera that pauses while someone is home must watch now, even if it was paused by
        // hand (29/11: "pause all" at 23:08, the others resumed but the living room stayed paused the next day while
        // nobody was home)
        if let r = reading {
            if Store.pauseWhenHome, someoneHome == true, !r.someoneHome {
                let manual = Store.homePauseCameras.intersection(paused.keys)
                for c in manual.sorted() {
                    let secs = Int(Date().timeIntervalSince(paused.removeValue(forKey: c)!))
                    detectors[c] = nil
                    camSettle[c] = Self.settleFrames
                    Store.log("nobody home: cam\(c) paused by hand \(secs / 3600) h \(secs % 3600 / 60) min ago, watching again")
                }
                if !manual.isEmpty {
                    Store.paused = paused
                    DispatchQueue.main.async { self.onAutoResume?(manual) }  // the panel's switches
                }
            }
            someoneHome = r.someoneHome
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
        update {
            $0.home = reading?.home
            $0.presenceProblem = reason
            $0.homeHold = homeHold
        }
    }

    func stop() {
        guard !stopping else { return }  // Quit and the app's shutdown both call this
        stopping = true
        stallTimer?.cancel()
        stallTimer = nil
        presenceTimer?.cancel()
        presenceTimer = nil
        bridgeObserver?.invalidate()
        bridgeObserver = nil
        let closed = DispatchSemaphore(value: 0)
        usb.async { [self] in capture?.stop(); capture = nil; closed.signal() }
        _ = closed.wait(timeout: .now() + 5)  // a USB call may hang: quit anyway
        pipeline.sync {
            for ev in active { let e = ev; worker.async { self.processEvent(e) } }
            active.removeAll()
            closeAllIncidents()
        }
        worker.sync {}
        update { $0.running = false }
        Store.log("stopped (\(cuts) view switches seen)")
    }

    /// On the usb queue.
    private func connect(attempt: Int) {
        guard !stopping else { return }
        let c = DazzleCapture()
        c.onFrame = { [weak self] buf in self?.received(buf) }
        c.onStop = { [weak self, weak c] reason in
            self?.usb.async {
                // not the current one: already being replaced (checkFrozen), don't start a second series
                guard let self, let c, self.capture === c, !self.stopping else { return }
                self.capture = nil
                Store.log("video stream ended (\(reason): Mac asleep, Dazzle unplugged or used by another program?) - reconnecting")
                self.pipeline.async { self.closeAllIncidents(); self.prerollRing.removeAll() }
                self.update { $0.running = false; $0.problem = "Video stream lost - reconnecting" }
                self.retry(attempt: 1)
            }
        }
        do {
            freshLock.lock(); lastFresh = Date(); prevSample = []; freshLock.unlock()
            try c.start()
            capture = c
            if attempt > 0 { Store.log("video stream back after \(attempt) attempt(s)") }
            pipeline.async { [self] in
                detectors.removeAll(); ring.removeAll(); votes.removeAll(); prevThumb = nil; mode = nil
            }
            update { $0.noDazzle = false; $0.running = true; $0.problem = c.signalLocked ? nil : Self.noPictureText }
        } catch {
            update {
                $0.running = false
                $0.problem = "\(error)"
                if case DazzleCapture.CaptureError.notFound = error { $0.noDazzle = true }
            }
            if attempt == 0 { Store.log("cannot open the Dazzle: \(error) - retrying") }
            retry(attempt: attempt + 1)
        }
    }

    private func retry(attempt: Int) {
        usb.asyncAfter(deadline: .now() + (attempt < 12 ? 5 : 30)) { [weak self] in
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

    /// Every 5 s, on the usb queue: no new frame for `frozenAfter` seconds = the picture is stuck: reconnect the Dazzle.
    private func checkFrozen() {
        freshLock.lock(); let since = Date().timeIntervalSince(lastFresh); freshLock.unlock()
        guard since >= Self.frozenAfter, !stopping, let c = capture else { return }
        Store.log("picture frozen for \(Int(since)) s (no new frame from the Dazzle, no error) - reconnecting")
        capture = nil
        c.stop()
        pipeline.async { self.closeAllIncidents(); self.prerollRing.removeAll() }
        update { $0.running = false; $0.problem = "Picture frozen - reconnecting" }
        connect(attempt: 1)
    }

    /// Every 5 s, from the watchdog timer: sends the "picture" event when the picture has been gone for `lostAfter`
    /// seconds, and when it is back after that.
    private func checkPictureLost() {
        let now = Date(), snapshot = self.snapshot, stopping = self.stopping
        freshLock.lock()
        // The Mac slept (the timer missed its ticks) or the Dazzle is unplugged: start counting afresh.
        if now.timeIntervalSince(lastTick) > 30 || snapshot.noDazzle || stopping { lastLive = now }
        let stale = now.timeIntervalSince(lastLive)
        freshLock.unlock()
        lastTick = now
        noPictureSince = snapshot.noPicture && !snapshot.noDazzle ? noPictureSince ?? now : nil
        let off = noPictureSince.map { now.timeIntervalSince($0) } ?? 0
        let lost = stale >= Self.lostAfter || off >= Self.lostAfter
        guard lost != pictureLost else { return }
        if !lost && (stale > 15 || snapshot.noPicture || snapshot.noDazzle) { return }  // back only once it really is
        pictureLost = lost
        let why = off >= Self.lostAfter ? "no_picture" : "frozen"
        Store.log(lost ? "picture lost for \(Int(max(stale, off))) s (\(why == "no_picture" ? "CS74Q off" : "frozen or no video")) - telling the other apps"
                       : "picture back - telling the other apps")
        let body: [String: Any] = lost ? ["ok": false, "why": why, "seconds": Int(max(stale, off))] : ["ok": true]
        DispatchQueue.main.async { AppLink.send(event: "picture", body) }
    }

    private func received(_ buf: UnsafeBufferPointer<UInt8>) {
        // frozen-picture check: every 61st byte (about 13,600 of them) against the previous frame
        var sample = [UInt8](), maxY: UInt8 = 0
        sample.reserveCapacity(buf.count / 61 + 1)
        for i in stride(from: 0, to: buf.count, by: 61) { sample.append(buf[i]); if i % 2 == 0 { maxY = max(maxY, buf[i]) } }
        freshLock.lock()
        if sample != prevSample || maxY < 30 { lastFresh = Date() }
        if (!prevSample.isEmpty && sample != prevSample) || maxY < 30 { lastLive = Date() }
        prevSample = sample
        freshLock.unlock()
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
                if let inc = incidents[cam], let box { liveCheck(cam, inc, frame.crop(r), box: box) }
                if let inc = incidents[cam] { lightCheck(cam, inc, frame.crop(r)) }
                let live = liveForce.removeValue(forKey: cam), liveBox = live?.box
                if (hit && Date().timeIntervalSince(lastEvent[cam] ?? .distantPast) > cooldown) || liveBox != nil {
                    lastEvent[cam] = Date()
                    let inc = incidents[cam] ?? startIncident(cam, r)
                    let ev = Event(cam: cam, region: r, box: liveBox ?? box, pre: ring.map { $0.crop(r) }, cutCount: cuts,
                                   incident: inc)
                    ev.liveFound = live?.found
                    active.append(ev)
                    Store.log("[\(DateFormatter.hms.string(from: ev.time))] \(live.map { inc.liveByLights ? "headlight driving" : "\($0.found) seen live" } ?? "motion") on cam\(cam)")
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
            update {
                $0.frame = frame
                $0.boxes = boxes
                $0.status = status
                $0.quad = mode ?? true
                $0.activeIncidents = Set(incidents.keys)
            }
        }
    }

    /// Live YOLO check, between the triggers: a trigger comes at most every 10 s and looks at 1 s of video, so a
    /// person who is hidden or half out of the picture at those moments is missed (29/11 13:48: someone walking to the
    /// house and back to the car on camera 4 for 15 s, at 0.9-0.99 between the triggers, under 0.35 at them).
    /// While an incident runs and the camera sees motion, every half second YOLO looks at the whole live picture and
    /// at enlarged pieces of it (Yolo.scorePieces); a person inside the motion at `Yolo.liveMin` twice in the
    /// incident starts an event at once (counted as a person). On the driveway it also looks for a car arriving:
    /// inside the motion now (`Yolo.liveVehicleMin`) and not in the picture from just before the incident (30/11
    /// 08:43: a car parking and two people getting out, in bright light, recognised by nothing else). About 15 ms a
    /// look, up to 6 pieces; not with light at the lens (insects at night).
    private func liveCheck(_ cam: Int, _ inc: Incident, _ img: RGBAImage, box: Rect) {
        guard let detector = liveYolo, !liveBusy.contains(cam), inc.liveFound == nil, !inc.alerted,
              frameCount % Self.liveEvery == 0 else { return }
        liveBusy.insert(cam)
        let carCam = Self.vehicleCameras.contains(cam), before = inc.before
        liveQueue.async { [self] in
            var person: Float = 0, car = false
            if !Self.glare([img, img], box: box) {
                let whole = detector.scoreWhole(img, box: box, tile: (img.width, img.height))
                // the whole picture, and enlarged pieces of it (a small or washed-out person: Yolo.scorePieces)
                person = max(whole?.person ?? 0, detector.scorePieces(img, box: box)?.person ?? 0)
                if carCam, let v = whole?.vehicle, v >= Yolo.liveVehicleMin, let before {
                    car = (detector.scoreWhole(before, box: box, tile: (img.width, img.height))?.vehicle ?? 1)
                        < Yolo.liveVehicleBefore
                }
            }
            pipeline.async { [self] in
                liveBusy.remove(cam)
                guard incidents[cam] === inc, inc.liveFound == nil else { return }
                if person >= Yolo.liveMin { inc.liveHits += 1 }
                if car { inc.liveVehicleHits += 1 }
                let found = inc.liveHits >= 2 ? "person" : inc.liveVehicleHits >= 2 ? "vehicle" : nil
                if let found { inc.liveFound = found; liveForce[cam] = (box, found) }
            }
        }
    }

    /// Live headlight check, every frame of an incident on the driveway, in the dark: a car pulling out or coming in
    /// slowly, whose headlight moves too little in the 1.6 s of each trigger (Headlights.Follower). It starts an
    /// event at once, counted as a vehicle. Frames are skipped while 5 wait (the follower allows 2 missed).
    private func lightCheck(_ cam: Int, _ inc: Incident, _ img: RGBAImage) {
        guard let follower = inc.follower, inc.liveFound == nil, !inc.alerted, lightsPending < 5 else { return }
        lightsPending += 1
        lightsQueue.async { [self] in
            let g = img.gray()
            let dark = !g.isEmpty && g.reduce(0, +) / Float(g.count) < Headlights.darkMean
            let hit = dark ? follower.add(lightsFilter.apply(img)) : nil
            pipeline.async { [self] in
                lightsPending -= 1
                guard let hit, incidents[cam] === inc, inc.liveFound == nil else { return }
                inc.liveFound = "vehicle"; inc.liveByLights = true
                liveForce[cam] = (hit, "vehicle")
            }
        }
    }

    private func startIncident(_ cam: Int, _ r: Rect) -> Incident {
        let inc = Incident(cam: cam, region: r)
        if Self.vehicleCameras.contains(cam) { inc.follower = Headlights.Follower(zones: zones[cam] ?? []) }
        inc.before = ring.first?.crop(r)  // 0.6 s before the motion (the live vehicle check)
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
            update {
                $0.noPicture = true
                $0.problem = Self.noPictureText
                $0.frame = nil; $0.boxes = []; $0.activeIncidents = []
            }
            return true
        }
        if blackFrames > 0 && pictureOff == true { return true }  // still off: the first frame with a picture brings it back
        if pictureOff != false {
            if pictureOff == true { Store.log("picture back (CS74Q on) - watching again") }
            pictureOff = false
            settle = Self.settleFrames
            update {
                $0.noPicture = false
                if $0.problem == Self.noPictureText { $0.problem = nil }
            }
        }
        return false
    }

    private func closeAllIncidents() {
        for (_, inc) in incidents { worker.async { self.finishIncident(inc) } }
        incidents.removeAll()
    }

    /// Changes the snapshot and shows it. From any queue.
    private func update(_ change: (inout WatchSnapshot) -> Void) {
        stateLock.lock()
        change(&state)
        let s = state
        DispatchQueue.main.async { self.onSnapshot?(s) }  // inside the lock: shown in the order of the changes
        stateLock.unlock()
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
        // live YOLO check (liveCheck): this event was started because YOLO saw a person on the live picture
        var byLive = false, byLiveCar = false
        if ev.liveFound == "person", !(found?.contains("person") ?? false) { found = (found ?? []).union(["person"]); byLive = true }
        if ev.liveFound == "vehicle", !(found?.contains("vehicle") ?? false) {
            found = (found ?? []).union(["vehicle"]); byLiveCar = true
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
        // frames, or one headlight driving across the motion (Headlights in AppleAI.swift). Only where a car can
        // come: indoors a window or a lamp can look alike.
        var byLights = false
        if var f = found, !f.contains("vehicle"), let b = evBox, Self.vehicleCameras.contains(ev.cam),
           clean.lazy.filter({ Headlights.pair($0, inside: b) || Headlights.merged($0, inside: b) }).prefix(2).count == 2
            || Headlights.travelling(clean, inside: b) {
            f.insert("vehicle"); found = f; byLights = true
        }
        let seen = found == nil ? "check failed" : (found!.isEmpty ? "nothing recognised"
            : found!.sorted().map { $0 == "person" && byShape ? "person (shape)"
                : $0 == "person" && byLive ? "person (YOLO live)"
                : $0 == "vehicle" && byLiveCar ? (ev.incident.liveByLights ? "vehicle (headlights live)" : "vehicle (YOLO live)")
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
            let partial = try Notifier.send(cfg, cam: ev.cam, time: ev.time, jpeg: jpeg, found: found,
                                          incident: Store.incidentID(inc.dir))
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
    var liveFound: String?  // started by the live YOLO check (Watcher.liveCheck): "person" or "vehicle"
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
    var liveHits = 0, liveVehicleHits = 0  // live YOLO checks with a person / an arriving car (pipeline queue)
    var liveFound: String?  // what the live check found ("person", "vehicle")
    var liveByLights = false  // that vehicle came from the live headlight check (Watcher.lightCheck)
    var follower: Headlights.Follower?  // the driveway's live headlight check (lights queue only)
    var before: RGBAImage?  // the camera's picture just before the incident (live vehicle check)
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
