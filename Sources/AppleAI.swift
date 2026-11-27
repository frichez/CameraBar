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
enum Recognition {
    static let peopleLabels = ["people", "adult", "child"], peopleMin: Float = 0.30
    static let vehicleLabels = ["car", "automobile", "vehicle", "truck", "bus", "van", "motorcycle", "bicycle"]
    static let vehicleMin: Float = 0.20
    static let petMin: Float = 0.30, petRecogniserMin: Float = 0.50

    /// nil when the check could not run at all (then the alert is sent anyway).
    static func recognise(_ images: [RGBAImage]) -> Set<String>? {
        var found = Set<String>(), ran = false
        for img in images {
            guard let cg = img.cgImage else { continue }
            let humans = VNDetectHumanRectanglesRequest()
            humans.upperBodyOnly = false
            let animals = VNRecognizeAnimalsRequest()
            let classify = VNClassifyImageRequest()
            do { try VNImageRequestHandler(cgImage: cg).perform([humans, animals, classify]) } catch { continue }
            ran = true
            var labels: [String: Float] = [:]
            for c in classify.results ?? [] where c.confidence >= 0.1 { labels[c.identifier] = c.confidence }
            if peopleLabels.map({ labels[$0] ?? 0 }).max()! >= peopleMin
                || (humans.results ?? []).contains(where: { $0.confidence >= 0.5 }) { found.insert("person") }
            if vehicleLabels.map({ labels[$0] ?? 0 }).max()! >= vehicleMin { found.insert("vehicle") }
            for pet in ["cat", "dog"] {
                let byRecogniser = (animals.results ?? []).flatMap(\.labels)
                    .contains { $0.identifier.lowercased() == pet && $0.confidence >= petRecogniserMin }
                if (labels[pet] ?? 0) >= petMin || byRecogniser { found.insert(pet) }
            }
        }
        return ran ? found : nil
    }
}
