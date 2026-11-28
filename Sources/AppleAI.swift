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

/// What Apple Vision sees in event pictures (recognise() in Python): a subset of person / vehicle / cat / dog.
/// Thresholds tuned on the CS74Q quad tiles: Apple's person *rectangles* never fire at this resolution, but the
/// scene classifier says "people" (0.33-0.59 indoors, 0.21 for a bird) and "car"/"vehicle" (0.14-0.56).
/// Vehicle: the driveway always has the parked car in view, which the classifier finds in every whole picture
/// (0.33-0.52), so a vehicle counts only where the motion is: in the motion close-up, or, when the motion is too
/// big for one, only if no vehicle was in the picture just before the motion started.
enum Recognition {
    static let peopleLabels = ["people", "adult", "child"], peopleMin: Float = 0.30
    /// On the motion close-up: 41 close-ups of leaves, shadows and light score 0 for people; a person 0.25-0.68.
    static let closeupPeopleMin: Float = 0.20
    static let vehicleLabels = ["car", "automobile", "vehicle", "truck", "bus", "van", "motorcycle", "bicycle"]
    static let vehicleMin: Float = 0.20
    static let petMin: Float = 0.30, petRecogniserMin: Float = 0.50

    private struct Scores { var people: Float = 0, vehicle: Float = 0, human = false, pets = Set<String>() }

    private static func scores(_ img: RGBAImage) -> Scores? {
        guard let cg = img.cgImage else { return nil }
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let animals = VNRecognizeAnimalsRequest()
        let classify = VNClassifyImageRequest()
        do { try VNImageRequestHandler(cgImage: cg).perform([humans, animals, classify]) } catch { return nil }
        var labels: [String: Float] = [:]
        for c in classify.results ?? [] where c.confidence >= 0.1 { labels[c.identifier] = c.confidence }
        var s = Scores()
        s.people = peopleLabels.map { labels[$0] ?? 0 }.max()!
        s.vehicle = vehicleLabels.map { labels[$0] ?? 0 }.max()!
        s.human = (humans.results ?? []).contains { $0.confidence >= 0.5 }
        for pet in ["cat", "dog"] {
            let byRecogniser = (animals.results ?? []).flatMap(\.labels)
                .contains { $0.identifier.lowercased() == pet && $0.confidence >= petRecogniserMin }
            if (labels[pet] ?? 0) >= petMin || byRecogniser { s.pets.insert(pet) }
        }
        return s
    }

    /// `images`: the whole tile (AI picture, frames); `closeup`: the motion close-up, when the motion is small
    /// enough for one; `before`: a frame from just before the motion. nil when the check could not run at all
    /// (then the alert is sent anyway).
    static func recognise(_ images: [RGBAImage], closeup: RGBAImage? = nil, before: RGBAImage? = nil) -> Set<String>? {
        var found = Set<String>(), ran = false, vehicleInPicture = false
        for img in images {
            guard let s = scores(img) else { continue }
            ran = true
            if s.people >= peopleMin || s.human { found.insert("person") }
            if s.vehicle >= vehicleMin { vehicleInPicture = true }
            found.formUnion(s.pets)
        }
        if let c = closeup, let s = scores(c) {
            ran = true
            if s.people >= closeupPeopleMin || s.human { found.insert("person") }
            if s.vehicle >= vehicleMin { found.insert("vehicle") }
            found.formUnion(s.pets)
        } else if vehicleInPicture {
            let already = before.flatMap(scores).map { $0.vehicle >= vehicleMin } ?? false
            if !already { found.insert("vehicle") }
        }
        return ran ? found : nil
    }
}
