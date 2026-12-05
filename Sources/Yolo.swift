import Foundation
import CoreML
import CoreImage

/// Person detector: Apple's Core ML YOLOv3 (FP16, 124 MB, developer.apple.com/machine-learning/models), kept in
/// `Models/YOLOv3FP16.mlmodel` next to `build/` (not in git). Unlike Vision's scene classifier, which only guesses
/// whether a picture is one with people in it (an empty living room scores "people" 0.20-0.23), YOLO finds where a
/// person is, so only a person *inside the motion* counts.
///
/// It looks at a square crop around the motion box (1.6x its bigger side, at least 120 px of the 346x278 tile),
/// enlarged to the model's 416x416 by Apple's AI upscaler, so a person far away becomes big enough. Tested on
/// 3,369 video frames (3 per trigger) of the 208 incidents of 27-29/11: 7 of the 8 people reach 0.6 in a frame or
/// 0.3 in two; the spider on camera 1 and the water drop on camera 3 stay under 0.25, a lamp switching off 0.28;
/// insects on camera 4 at night reach 0.4, which Watcher.glare leaves out (white-hot at the lens).
/// Watcher counts a person from one frame at `personStrong` or two at `personMin`, per incident.
final class Yolo: @unchecked Sendable {
    static let modelName = "YOLOv3FP16"
    static let personMin: Float = 0.3, personStrong: Float = 0.6
    /// A person inside the motion on the whole AI picture (scoreWhole) at this score counts by itself.
    static let wholeMin: Float = 0.45
    /// Live check between the triggers (Watcher.liveCheck): a person inside the motion at this score, twice.
    static let liveMin: Float = 0.6
    /// Live check, driveway: a car inside the motion at this score, twice, where the picture from just before the
    /// incident has none (under liveVehicleBefore), so the parked car doesn't count when someone walks past it.
    /// On the 117 camera 4 videos of 27-30/11 only the car arriving on 30/11 08:43 passes (0.88-0.99, at 1.7 s);
    /// people passing the parked car reach 0.6-0.85 but the car was there before.
    static let liveVehicleMin: Float = 0.8, liveVehicleBefore: Float = 0.3
    /// COCO classes of the model: 0 person; vehicles 1 bicycle, 2 car, 3 motorbike, 5 bus, 7 truck.
    static let vehicleClasses: Set<Int> = [1, 2, 3, 5, 7]

    private let model: MLModel
    private let side: Int
    private let ctx = CIContext()
    private let lock = NSLock()  // used from two queues (events and the live check)

    /// Models/ in the project folder (CameraBar.app is in build/). Compiled once to Caches (a few seconds).
    static var modelURL: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Models/\(modelName).mlmodel")
    }

    init(model url: URL = Yolo.modelURL) throws {
        let fm = FileManager.default
        let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CameraBar")
        let compiled = cache.appendingPathComponent("\(Self.modelName).mlmodelc")
        let srcDate = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
        let cacheDate = (try? fm.attributesOfItem(atPath: compiled.path)[.modificationDate] as? Date) ?? nil
        guard fm.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        if cacheDate == nil || (srcDate ?? .distantPast) > cacheDate! {
            let tmp = try MLModel.compileModel(at: url)
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try? fm.removeItem(at: compiled)
            try fm.moveItem(at: tmp, to: compiled)
        }
        model = try MLModel(contentsOf: compiled)
        side = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint?.pixelsWide ?? 416
    }

    struct Score { var person: Float = 0, vehicle: Float = 0 }

    /// The best person / vehicle score among the detections lying at least 30 % inside the motion box, on a square
    /// crop around it. `enlarge`: how the crop is brought to 416x416 (Apple's AI upscaler; plain resizing without
    /// it or if it fails).
    func score(_ frame: RGBAImage, box b: Rect, enlarge: ((RGBAImage, (Int, Int)) -> RGBAImage?)? = nil) -> Score? {
        let tw = Double(frame.width), th = Double(frame.height)
        let s = min(max(Double(max(b.w, b.h)) * 1.6, 120), min(tw, th))
        let cx = min(max(0, Double(b.x) + Double(b.w) / 2 - s / 2), tw - s)
        let cy = min(max(0, Double(b.y) + Double(b.h) / 2 - s / 2), th - s)
        let small = frame.crop(Rect(x: Int(cx), y: Int(cy), w: Int(s), h: Int(s)))
        let crop = enlarge?(small, (side, side)) ?? small.resized(side, side)
        return detect(crop, motion: ((Double(b.x) - cx) / s, (Double(b.y) - cy) / s,
                                     (Double(b.x + b.w) - cx) / s, (Double(b.y + b.h) - cy) / s))
    }

    /// The same on the whole picture (the AI picture, any size): `box` is in pixels of a `tile`-sized picture.
    /// Catches what the enlarged crop loses: a dim person at dusk on camera 3 (28/11 17:11) is 0.00 on the crop,
    /// 0.50 here. On the 200 incident pictures of 27-29/11 only real people reach 0.25 inside the motion.
    func scoreWhole(_ picture: RGBAImage, box b: Rect, tile: (w: Int, h: Int)) -> Score? {
        let tw = Double(tile.w), th = Double(tile.h)
        return detect(picture.resized(side, side), motion: (Double(b.x) / tw, Double(b.y) / th,
                                                           Double(b.x + b.w) / tw, Double(b.y + b.h) / th))
    }

    /// The same on pieces of the picture, enlarged about 2x: 200x200 squares on a 3x2 grid of the 346x278 tile, those
    /// that overlap the motion; a person counts inside the motion only. A person small or washed out in bright light
    /// is found here when the whole picture misses them (30/11 08:43, two people getting out of a car on camera 4:
    /// 0.04-0.65 on the whole picture, 0.63-0.87 on the pieces). About 15 ms a piece.
    func scorePieces(_ frame: RGBAImage, box b: Rect) -> Score? {
        let piece = min(200, frame.width, frame.height)
        let xs = Set([0, (frame.width - piece) / 2, frame.width - piece]), ys = Set([0, frame.height - piece])
        var best: Score?
        for y in ys.sorted() { for x in xs.sorted() {
            let p = Rect(x: x, y: y, w: piece, h: piece)
            let x0 = max(b.x, p.x), y0 = max(b.y, p.y), x1 = min(b.x + b.w, p.x + p.w), y1 = min(b.y + b.h, p.y + p.h)
            guard x1 > x0, y1 > y0 else { continue }
            let s = Double(piece)
            guard let r = detect(frame.crop(p).resized(side, side),
                                 motion: (Double(x0 - x) / s, Double(y0 - y) / s, Double(x1 - x) / s, Double(y1 - y) / s))
            else { continue }
            best = Score(person: max(best?.person ?? 0, r.person), vehicle: max(best?.vehicle ?? 0, r.vehicle))
        } }
        return best
    }

    /// `img`: side x side; `motion`: the motion box as fractions of it (x0, y0, x1, y1).
    private func detect(_ img: RGBAImage, motion m: (Double, Double, Double, Double)) -> Score? {
        lock.lock(); defer { lock.unlock() }
        guard let cg = img.cgImage else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, nil, &pb)
        guard let pb else { return nil }
        ctx.render(CIImage(cgImage: cg), to: pb)
        guard let input = try? MLDictionaryFeatureProvider(dictionary: [
                  "image": MLFeatureValue(pixelBuffer: pb), "iouThreshold": 0.45, "confidenceThreshold": 0.05]),
              let out = try? model.prediction(from: input),
              let conf = out.featureValue(for: "confidence")?.multiArrayValue,
              let coord = out.featureValue(for: "coordinates")?.multiArrayValue else { return nil }
        var r = Score()
        for i in 0..<conf.shape[0].intValue {
            let v = (0..<4).map { coord[[i, $0] as [NSNumber]].doubleValue }  // centre x, centre y, w, h
            let x0 = v[0] - v[2] / 2, y0 = v[1] - v[3] / 2, x1 = v[0] + v[2] / 2, y1 = v[1] + v[3] / 2
            let ix = max(0, min(x1, m.2) - max(x0, m.0)), iy = max(0, min(y1, m.3) - max(y0, m.1))
            guard ix * iy / max(1e-6, v[2] * v[3]) >= 0.3 else { continue }
            r.person = max(r.person, conf[[i, 0] as [NSNumber]].floatValue)
            for c in Self.vehicleClasses { r.vehicle = max(r.vehicle, conf[[i, c] as [NSNumber]].floatValue) }
        }
        return r
    }
}
