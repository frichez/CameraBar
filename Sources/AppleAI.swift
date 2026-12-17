import CoreImage
import CoreVideo
import Foundation
import Vision
import VideoToolbox

/// Apple's built-in machine-learning super-resolution (VideoToolbox VTSuperResolutionScaler, macOS 26), 4x.
/// In-process version of ../applesr/main.swift. Not thread-safe: use it from one queue.
final class AppleAI {
    private let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    private(set) var available = VTSuperResolutionScalerConfiguration.isSupported
    var name: String { available ? "Apple AI" : "none" }

    private func makeBuffer(_ w: Int, _ h: Int, _ attributes: [String: Any]) -> CVPixelBuffer? {
        var format: OSType = kCVPixelFormatType_32BGRA
        if let n = attributes[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber { format = n.uint32Value }
        else if let a = attributes[kCVPixelBufferPixelFormatTypeKey as String] as? [NSNumber], let n = a.first {
            format = n.uint32Value
        }
        var attrs = attributes
        attrs[kCVPixelBufferWidthKey as String] = w
        attrs[kCVPixelBufferHeightKey as String] = h
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, format, attrs as CFDictionary, &pb)
        return pb
    }

    /// 4x AI upscale, then resized to `size`. nil if the AI is not available or fails.
    func upscale(_ img: RGBAImage, to size: (Int, Int)) -> RGBAImage? {
        guard available, let cg = img.cgImage else { return nil }
        let w = img.width & ~1, h = img.height & ~1
        guard w >= 16, h >= 16,
              let config = VTSuperResolutionScalerConfiguration(
                frameWidth: w, frameHeight: h, scaleFactor: 4, inputType: .image, usePrecomputedFlow: false,
                qualityPrioritization: .normal, revision: VTSuperResolutionScalerConfiguration.defaultRevision)
        else { return nil }
        if config.configurationModelStatus != .ready {
            let done = DispatchSemaphore(value: 0)
            var failed = false
            config.downloadConfigurationModel { e in failed = e != nil; done.signal() }
            done.wait()
            if failed { return nil }
        }
        guard let src = makeBuffer(w, h, config.sourcePixelBufferAttributes),
              let dst = makeBuffer(w * 4, h * 4, config.destinationPixelBufferAttributes) else { return nil }
        ctx.render(CIImage(cgImage: cg).cropped(to: CGRect(x: 0, y: 0, width: w, height: h)), to: src)
        guard let sf = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: .zero),
              let df = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: .zero),
              let params = VTSuperResolutionScalerParameters(sourceFrame: sf, previousFrame: nil,
                                                             previousOutputFrame: nil, opticalFlow: nil,
                                                             submissionMode: .random, destinationFrame: df)
        else { return nil }
        let processor = VTFrameProcessor()
        do { try processor.startSession(configuration: config) } catch { return nil }
        let done = DispatchSemaphore(value: 0)
        var err: Error?
        processor.process(parameters: params) { _, e in err = e; done.signal() }
        done.wait()
        processor.endSession()
        guard err == nil, let out = ctx.createCGImage(CIImage(cvPixelBuffer: dst),
                                                      from: CGRect(x: 0, y: 0, width: w * 4, height: h * 4)),
              let big = RGBAImage(cgImage: out) else { return nil }
        return big.resized(size.0, size.1)
    }
}

/// What Apple Vision sees in event pictures: person and/or vehicle.
/// Thresholds tuned on the CS74Q quad tiles: Apple's person *rectangles* never fire at this resolution, but the
/// scene classifier says "people" (0.33-0.59 indoors, 0.21 for a bird) and "car"/"vehicle" (0.14-0.56).
/// A dim person at night or far away scores low but steadily: 0.12-0.29 on 6-9 of 9 frames, where leaves, shadows
/// and light reach 0.12 on at most 4 of 9 - so "people" >= 0.12 on 2/3 of the pictures also counts.
/// Vehicle: the driveway always has the parked car in view, which the classifier finds in every whole picture
/// (0.33-0.52), so a vehicle counts only where the motion is: in the motion close-up, or, when the motion is too
/// big for one, only if no vehicle was in the picture just before the motion started.
/// No pets: both "cat" results seen (Apple's animal recogniser, 0.61) were people at night.
enum Recognition {
    static let peopleLabels = ["people", "adult", "child"], peopleMin: Float = 0.30
    static let peopleWeak: Float = 0.12, peopleWeakShare = 2.0 / 3.0
    /// On the motion close-up: 41 close-ups of leaves, shadows and light score 0 for people; a person 0.25-0.68.
    static let closeupPeopleMin: Float = 0.20
    static let vehicleLabels = ["car", "automobile", "vehicle", "truck", "bus", "van", "motorcycle", "bicycle"]
    static let vehicleMin: Float = 0.20

    private struct Scores { var people: Float = 0, vehicle: Float = 0, human = false }

    private static func scores(_ img: RGBAImage) -> Scores? {
        guard let cg = img.cgImage else { return nil }
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let classify = VNClassifyImageRequest()
        do { try VNImageRequestHandler(cgImage: cg).perform([humans, classify]) } catch { return nil }
        var labels: [String: Float] = [:]
        for c in classify.results ?? [] where c.confidence >= 0.05 { labels[c.identifier] = c.confidence }
        var s = Scores()
        s.people = peopleLabels.map { labels[$0] ?? 0 }.max()!
        s.vehicle = vehicleLabels.map { labels[$0] ?? 0 }.max()!
        s.human = (humans.results ?? []).contains { $0.confidence >= 0.5 }
        return s
    }

    /// `images`: the whole tile (AI picture, frames); `closeup`: the motion close-up, when the motion is small
    /// enough for one; `before`: a frame from just before the motion. nil when the check could not run at all
    /// (then the alert is sent anyway).
    /// `scenePeople`: false when YOLO (Yolo.swift) looks for people: then the whole picture's "people" label
    /// (a guess about the scene: an empty living room scores 0.20-0.23) and the dim-person rule don't count.
    static func recognise(_ images: [RGBAImage], closeup: RGBAImage? = nil, before: RGBAImage? = nil,
                          scenePeople: Bool = true) -> Set<String>? {
        var found = Set<String>(), vehicleInPicture = false, weak = 0, ran = 0
        for img in images {
            guard let s = scores(img) else { continue }
            ran += 1
            if (scenePeople && s.people >= peopleMin) || s.human { found.insert("person") }
            if s.people >= peopleWeak { weak += 1 }
            if s.vehicle >= vehicleMin { vehicleInPicture = true }
        }
        if scenePeople, ran > 0, Double(weak) >= peopleWeakShare * Double(ran) { found.insert("person") }
        if let c = closeup, let s = scores(c) {
            ran += 1
            if s.people >= closeupPeopleMin || s.human { found.insert("person") }
            if s.vehicle >= vehicleMin { found.insert("vehicle") }
        } else if vehicleInPicture {
            let already = before.flatMap(scores).map { $0.vehicle >= vehicleMin } ?? false
            if !already { found.insert("vehicle") }
        }
        return ran > 0 ? found : nil
    }
}

/// Night vehicle rule: in the dark Vision sees no car, only its lights. Two bright, round lights side by side
/// (headlights or tail lights) inside the motion count as a vehicle. Lamps switching on, porch lights and light
/// patches give one light or a long strip, never a pair (30 night incidents on the driveway: only the two cars).
enum Headlights {
    static let darkMean: Float = 60, bright: Float = 220

    struct Blob { var minX: Int, minY: Int, maxX: Int, maxY: Int, n: Int
        var w: Int { maxX - minX + 1 }
        var h: Int { maxY - minY + 1 }
        var cx: Double { Double(minX + maxX) / 2 }
        var cy: Double { Double(minY + maxY) / 2 }
    }

    /// The bright areas of a dark picture (empty when the picture isn't dark), with their pixels.
    static func blobs(_ img: RGBAImage) -> [(blob: Blob, pixels: [Int])] {
        let w = img.width, h = img.height, g = img.gray()
        guard !g.isEmpty, g.reduce(0, +) / Float(g.count) < darkMean else { return [] }
        var seen = [Bool](repeating: false, count: g.count)
        var out: [(Blob, [Int])] = []
        for start in 0..<g.count where g[start] >= bright && !seen[start] {
            var b = Blob(minX: w, minY: h, maxX: 0, maxY: 0, n: 0)
            var pixels: [Int] = []
            seen[start] = true
            var stack = [start]
            while let p = stack.popLast() {
                let x = p % w, y = p / w
                b.minX = min(b.minX, x); b.maxX = max(b.maxX, x); b.minY = min(b.minY, y); b.maxY = max(b.maxY, y)
                b.n += 1
                pixels.append(p)
                for (q, ok) in [(p - 1, x > 0), (p + 1, x < w - 1), (p - w, y > 0), (p + w, y < h - 1)]
                    where ok && !seen[q] && g[q] >= bright { seen[q] = true; stack.append(q) }
            }
            out.append((b, pixels))
        }
        return out
    }

    /// The bright, compact spots of a dark picture (empty when the picture isn't dark).
    static func lights(_ img: RGBAImage) -> [Blob] {
        blobs(img).map(\.blob).filter { b in
            let round = Double(b.w) / Double(b.h) < 2.5 && Double(b.h) / Double(b.w) < 2.5
            return b.n >= 4 && b.n <= 600 && round && Double(b.n) >= 0.35 * Double(b.w * b.h)
        }
    }

    /// A car close to the camera: its two headlights glare into one wide blob shaped like a dumbbell, two round
    /// lobes of similar height with a narrower waist between them (a lamp is round, a light strip has no waist).
    /// Inside `box` if given.
    static func merged(_ img: RGBAImage, inside box: Rect? = nil) -> Bool {
        for (b, pixels) in blobs(img) {
            let aspect = Double(b.w) / Double(b.h)
            guard b.n >= 60, b.n <= 6000, aspect >= 1.5, aspect <= 6, Double(b.w) <= 0.45 * Double(img.width)
            else { continue }
            if let r = box {
                guard b.cx >= Double(r.x - 10), b.cx <= Double(r.x + r.w + 10),
                      b.cy >= Double(r.y - 10), b.cy <= Double(r.y + r.h + 10) else { continue }
            }
            var col = [Int](repeating: 0, count: b.w)  // bright height of each column
            for p in pixels { col[p % img.width - b.minX] += 1 }
            let third = max(1, b.w / 3)
            guard let left = col[..<third].max(), let right = col[(b.w - third)...].max() else { continue }
            let li = col[..<third].firstIndex(of: left)!, ri = col[(b.w - third)...].lastIndex(of: right)!
            guard ri - li >= 3, let waist = col[(li + 1)..<ri].min() else { continue }
            let lobe = Double(min(left, right))
            if Double(waist) <= 0.8 * lobe && lobe >= 0.5 * Double(max(left, right)) && lobe >= 5 { return true }
        }
        return false
    }

    /// Two lights side by side (a car seen at an angle tilts them), of similar size, inside `box` if given.
    /// Lights smaller than this (pixels of the 346x278 tile) are a car far away, on the street past the driveway
    /// (3x3 px on 28/11 23:28); a car coming in has lights of 28 px and more.
    static let minPairLight = 20
    /// The lights' distance, at least this many times a light's size. A car turning in at an angle shows them closer
    /// (30/11 18:00: 1.7x; it was 2x until then, and that arrival was missed).
    static let pairGap = 1.7

    /// A car driving in: one headlight inside the motion (`box`, 10 px margin) moving across the frames: seen in at
    /// least 10 of them, at most 2x its smallest size, no jump over 15 px between two frames, at least 40 px from its
    /// first place to its last. Lamps don't move; a light at the lens is not round or jumps. Catches the car whose
    /// second headlight is hidden once it turns (30/11 18:00: 60 px). Each light is followed on its own (the nearest
    /// light within 15 px in the next frames, up to 2 frames missed): on 1/12 18:06 the car's two headlights
    /// entered the box one after the other, and following "the biggest light" jumped from one to the other.
    static func travelling(_ frames: [RGBAImage], inside b: Rect) -> Bool {
        var tracks: [(pts: [Blob], missed: Int)] = []
        for f in frames {
            let l = lights(f).filter { $0.n >= 60 && $0.cx >= Double(b.x - 10) && $0.cx <= Double(b.x + b.w + 10)
                && $0.cy >= Double(b.y - 10) && $0.cy <= Double(b.y + b.h + 10) }
            var used = Set<Int>()
            for i in tracks.indices {
                let p = tracks[i].pts.last!, lo = tracks[i].pts.map(\.n).min()!, hi = tracks[i].pts.map(\.n).max()!
                let near = l.indices.filter { !used.contains($0) && hypot(l[$0].cx - p.cx, l[$0].cy - p.cy) <= 15
                    && Double(max(hi, l[$0].n)) <= 2 * Double(min(lo, l[$0].n)) }
                if let j = near.min(by: { hypot(l[$0].cx - p.cx, l[$0].cy - p.cy) < hypot(l[$1].cx - p.cx, l[$1].cy - p.cy) }) {
                    used.insert(j); tracks[i].pts.append(l[j]); tracks[i].missed = 0
                } else {
                    tracks[i].missed += 1
                }
            }
            tracks.removeAll { $0.missed > 2 }
            for j in l.indices where !used.contains(j) { tracks.append(([l[j]], 0)) }
            for t in tracks where t.pts.count >= 10 {
                if hypot(t.pts.last!.cx - t.pts[0].cx, t.pts.last!.cy - t.pts[0].cy) >= 40 { return true }
            }
        }
        return false
    }

    /// A car driving slowly, live (Watcher.lightCheck): `travelling` only sees the 1.6 s of each trigger, and a car
    /// pulling out moves its headlight 16-20 px a second, so it missed every slow one (9/12 07:32, 07:49, 8/12 20:04:
    /// about 30 px at the triggers, the car's big moves between them). This follows every light of an incident's
    /// frames, all of them, for as long as it lasts, with the same steps as `travelling` (round, 60 px and more, the
    /// nearest light within 15 px, at most 2x its smallest size, up to 2 frames missed). Lights inside the camera's
    /// ignore zones are left out: there, cars on the road pass by (8/12 17:27, 21:34, 9/12 06:55: 36-62 px). A light
    /// seen in 10 frames and more that went 40 px from where it started, in a nearly straight line (at least 0.9 of
    /// its path: a lamp or a glare that shakes moves back and forth) is a car. On the 94 driveway incidents of
    /// 27/11-9/12: all the night cars recognised before, plus the 3 missed, and none of the 5 marked false alarms.
    /// Not thread-safe: one per incident, used on one queue.
    final class Follower {
        static let minMove = 40.0, minStraight = 0.9, minFrames = 10
        private let zones: [[CGPoint]]
        private var tracks: [(pts: [Blob], path: Double, missed: Int)] = []
        init(zones: [[CGPoint]]) { self.zones = zones }

        /// The next frame of the camera; the light's place (a box around it) once one has driven far enough.
        func add(_ img: RGBAImage) -> Rect? {
            let l = lights(img).filter { $0.n >= 60 && !Zones.contains(zones, CGPoint(x: $0.cx, y: $0.cy)) }
            var used = Set<Int>()
            for i in tracks.indices {
                let p = tracks[i].pts.last!, lo = tracks[i].pts.map(\.n).min()!, hi = tracks[i].pts.map(\.n).max()!
                let near = l.indices.filter { !used.contains($0) && hypot(l[$0].cx - p.cx, l[$0].cy - p.cy) <= 15
                    && Double(max(hi, l[$0].n)) <= 2 * Double(min(lo, l[$0].n)) }
                if let j = near.min(by: { hypot(l[$0].cx - p.cx, l[$0].cy - p.cy) < hypot(l[$1].cx - p.cx, l[$1].cy - p.cy) }) {
                    used.insert(j)
                    tracks[i].path += hypot(l[j].cx - p.cx, l[j].cy - p.cy)
                    tracks[i].pts.append(l[j]); tracks[i].missed = 0
                } else {
                    tracks[i].missed += 1
                }
            }
            tracks.removeAll { $0.missed > 2 }
            for j in l.indices where !used.contains(j) { tracks.append(([l[j]], 0, 0)) }
            for t in tracks where t.pts.count >= Self.minFrames {
                let a = t.pts[0], b = t.pts.last!, net = hypot(b.cx - a.cx, b.cy - a.cy)
                if net >= Self.minMove && t.path > 0 && net / t.path >= Self.minStraight {
                    let m = 20
                    let x0 = max(0, b.minX - m), y0 = max(0, b.minY - m)
                    let x1 = min(img.width, b.maxX + 1 + m), y1 = min(img.height, b.maxY + 1 + m)
                    return Rect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
                }
            }
            return nil
        }
    }

    static func pair(_ img: RGBAImage, inside box: Rect? = nil) -> Bool {
        var l = lights(img).filter { $0.n >= minPairLight }
        if let b = box {
            l = l.filter { $0.cx >= Double(b.x - 10) && $0.cx <= Double(b.x + b.w + 10)
                && $0.cy >= Double(b.y - 10) && $0.cy <= Double(b.y + b.h + 10) }
        }
        guard l.count >= 2, l.count <= 6 else { return false }
        for i in 0..<l.count {
            for j in (i + 1)..<l.count {
                let a = l[i], c = l[j]
                let size = Double(max(a.w, a.h, c.w, c.h))
                let dx = abs(a.cx - c.cx), dy = abs(a.cy - c.cy)
                if dx >= pairGap * size && dx <= 0.4 * Double(img.width) && dy <= max(4, 0.5 * dx)
                    && max(a.n, c.n) <= 4 * min(a.n, c.n) { return true }
            }
        }
        return false
    }
}
