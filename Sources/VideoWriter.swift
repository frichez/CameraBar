import AVFoundation
import CoreVideo
import Foundation

/// One incident video: a camera tile, line noise removed, enlarged 2x (Lanczos), temporal noise reduction and light
/// sharpening (like ffmpeg hqdn3d + unsharp in the Python version), encoded live as H.265 by Apple's encoder.
/// No colour or contrast changes. Frames are processed on the writer's own queue, so detection never waits.
final class VideoWriter {
    let url: URL
    private let queue: DispatchQueue
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let w: Int, h: Int
    private let filter = LineNoiseFilter()
    private var prev: [Float]?
    private var frameIndex: Int64 = 0
    private(set) var dropped = 0

    init?(url: URL, tileWidth tw: Int, tileHeight th: Int, label: String) {
        self.url = url
        w = (tw * 2) & ~1; h = (th * 2) & ~1
        queue = DispatchQueue(label: "video \(label)", qos: .utility)
        try? FileManager.default.removeItem(at: url)
        guard let wr = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        writer = wr
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.55, AVVideoExpectedSourceFrameRateKey: 25,
                                              AVVideoMaxKeyFrameIntervalKey: 100] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        writer.shouldOptimizeForNetworkUse = true  // "faststart": playable while copying, quick to open
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
    }

    /// Queue raw YUYV frames (the 5 s before the incident), cropped to `region` on the writer's queue.
    func appendYUYV(_ frames: [Data], region: Rect) {
        queue.async { [self] in
            for d in frames {
                let img = d.withUnsafeBytes {
                    RGBAImage(yuyv: $0.bindMemory(to: UInt8.self), width: DazzleCapture.width, height: DazzleCapture.height)
                }
                encode(img.crop(region))
            }
        }
    }

    /// Queue a raw camera tile (native size). Returns immediately.
    func append(_ tile: RGBAImage) {
        queue.async { [self] in encode(tile) }
    }

    private func encode(_ tile: RGBAImage) {
        do {
            guard writer.status == .writing else { return }
            let big = filter.apply(tile).resized(w, h)
            var f = big.data.withUnsafeBufferPointer { b in (0..<(w * h * 3)).map { Float(b[($0 / 3) * 4 + $0 % 3]) } }
            temporalDenoise(&f)
            let out = unsharp(f)
            guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { dropped += 1; return }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { dropped += 1; return }
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let rb = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<h {
                for x in 0..<w {
                    let s = (y * w + x) * 3, d = y * rb + x * 4
                    base[d] = out[s + 2]; base[d + 1] = out[s + 1]; base[d + 2] = out[s]; base[d + 3] = 255  // BGRA
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            if adaptor.append(pb, withPresentationTime: CMTime(value: frameIndex, timescale: 25)) { frameIndex += 1 }
            else { dropped += 1 }
        }
    }

    /// Motion-adaptive recursive filter: small frame-to-frame changes (analog noise) are averaged away,
    /// large ones (real movement) pass straight through. Luma-like strength 6 as in hqdn3d=3:2:6:5.
    private func temporalDenoise(_ f: inout [Float]) {
        guard var p = prev, p.count == f.count else { prev = f; return }
        let t2: Float = 6 * 6
        for i in 0..<f.count {
            let d = f[i] - p[i]
            let k = d * d / (d * d + t2)
            p[i] += d * k
        }
        f = p
        prev = p
    }

    /// Light unsharp mask (5x5 box-ish blur, amount 0.6), returns bytes RGB.
    private func unsharp(_ f: [Float]) -> [UInt8] {
        var tmp = [Float](repeating: 0, count: f.count), blur = tmp
        let r = 2, n = Float(2 * r + 1)
        for y in 0..<h {
            for x in 0..<w {
                for c in 0..<3 {
                    var a: Float = 0
                    for d in -r...r { a += f[(y * w + min(w - 1, max(0, x + d))) * 3 + c] }
                    tmp[(y * w + x) * 3 + c] = a / n
                }
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                for c in 0..<3 {
                    var a: Float = 0
                    for d in -r...r { a += tmp[(min(h - 1, max(0, y + d)) * w + x) * 3 + c] }
                    blur[(y * w + x) * 3 + c] = a / n
                }
            }
        }
        return (0..<f.count).map { UInt8(clamping: Int((f[$0] + 0.6 * (f[$0] - blur[$0])).rounded())) }
    }

    /// Finish the file (waits for the queued frames).
    func finish() {
        queue.sync {}
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
    }
}
