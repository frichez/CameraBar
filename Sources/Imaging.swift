import Accelerate
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 8-bit RGBA picture (alpha unused, always 255), rows top to bottom. Everything in CameraBar works on this.
struct RGBAImage {
    let width: Int, height: Int
    var data: [UInt8]

    init(width: Int, height: Int, data: [UInt8]) { self.width = width; self.height = height; self.data = data }
    init(width: Int, height: Int, fill: UInt8 = 0) {
        self.width = width; self.height = height
        data = [UInt8](repeating: fill, count: width * height * 4)
        if fill != 255 { for i in stride(from: 3, to: data.count, by: 4) { data[i] = 255 } }
    }

    /// YUYV 4:2:2 (Y0 U Y1 V) to RGB with the BT.601 video-range constants OpenCV uses (COLOR_YUV2BGR_YUYV),
    /// so the thresholds tuned in the Python watcher keep their meaning.
    init(yuyv: UnsafeBufferPointer<UInt8>, width: Int, height: Int) {
        self.width = width; self.height = height
        var out = [UInt8](repeating: 255, count: width * height * 4)
        out.withUnsafeMutableBufferPointer { o in
            for i in 0..<(width * height / 2) {
                let y0 = Int(yuyv[i * 4]) - 16, u = Int(yuyv[i * 4 + 1]) - 128
                let y1 = Int(yuyv[i * 4 + 2]) - 16, v = Int(yuyv[i * 4 + 3]) - 128
                let ruv = 1673527 * v + (1 << 19), guv = -852492 * v - 409993 * u + (1 << 19)
                let buv = 2116026 * u + (1 << 19)
                let ya = max(0, y0) * 1220542, yb = max(0, y1) * 1220542
                let p = i * 8
                o[p] = UInt8(clamping: (ya + ruv) >> 20)
                o[p + 1] = UInt8(clamping: (ya + guv) >> 20)
                o[p + 2] = UInt8(clamping: (ya + buv) >> 20)
                o[p + 4] = UInt8(clamping: (yb + ruv) >> 20)
                o[p + 5] = UInt8(clamping: (yb + guv) >> 20)
                o[p + 6] = UInt8(clamping: (yb + buv) >> 20)
            }
        }
        data = out
    }

    func crop(_ r: Rect) -> RGBAImage {
        var out = [UInt8](repeating: 0, count: r.w * r.h * 4)
        data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for row in 0..<r.h {
                    let s = ((r.y + row) * width + r.x) * 4
                    (dst.baseAddress! + row * r.w * 4).update(from: src.baseAddress! + s, count: r.w * 4)
                }
            }
        }
        return RGBAImage(width: r.w, height: r.h, data: out)
    }

    /// Luma 0.299 R + 0.587 G + 0.114 B (OpenCV's BGR2GRAY), as Float.
    func gray() -> [Float] {
        var g = [Float](repeating: 0, count: width * height)
        data.withUnsafeBufferPointer { s in
            for i in 0..<(width * height) {
                g[i] = 0.299 * Float(s[i * 4]) + 0.587 * Float(s[i * 4 + 1]) + 0.114 * Float(s[i * 4 + 2])
            }
        }
        return g
    }

    /// High-quality resize (vImage Lanczos).
    func resized(_ w: Int, _ h: Int) -> RGBAImage {
        var out = [UInt8](repeating: 0, count: w * h * 4)
        var src = data
        src.withUnsafeMutableBytes { s in
            out.withUnsafeMutableBytes { d in
                var sb = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 4)
                var db = vImage_Buffer(data: d.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                       rowBytes: w * 4)
                vImageScale_ARGB8888(&sb, &db, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return RGBAImage(width: w, height: h, data: out)
    }

    /// Nearest-neighbour enlargement (to show the raw picture as it is).
    func enlargedNearest(_ w: Int, _ h: Int) -> RGBAImage {
        var out = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let sy = y * height / h
            for x in 0..<w {
                let sx = x * width / w, s = (sy * width + sx) * 4, d = (y * w + x) * 4
                out[d] = data[s]; out[d + 1] = data[s + 1]; out[d + 2] = data[s + 2]
            }
        }
        return RGBAImage(width: w, height: h, data: out)
    }

    var cgImage: CGImage? {
        let provider = CGDataProvider(data: Data(data) as CFData)
        return provider.flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    init?(cgImage img: CGImage) {
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 255, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { b -> Bool in
            guard let ctx = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.init(width: w, height: h, data: buf)
    }

    /// JPEG (quality 0...1) to a file; false on failure.
    @discardableResult func writeJPEG(_ url: URL, quality: Double = 0.95) -> Bool {
        guard let cg = cgImage,
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    func jpegData(quality: Double = 0.85) -> Data? {
        guard let cg = cgImage else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: drawing (CoreGraphics on our own buffer; y is from the top)

    mutating func draw(_ body: (CGContext) -> Void) {
        let w = width, h = height
        data.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)  // top-left origin like OpenCV
            body(ctx)
        }
    }

    mutating func strokeRect(_ r: Rect, color: CGColor, width lw: CGFloat) {
        draw { ctx in
            ctx.setStrokeColor(color)
            ctx.setLineWidth(lw)
            ctx.stroke(CGRect(x: r.x, y: r.y, width: r.w, height: r.h))
        }
    }

    /// White text on a black box at the top-left, like the Python watcher's label().
    mutating func label(_ text: String, size: CGFloat = 26) {
        draw { ctx in
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: size),
                                                        .foregroundColor: NSColor.white]
            let s = NSAttributedString(string: text, attributes: attrs)
            let sz = s.size()
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: sz.width + 20, height: sz.height + 12))
            NSGraphicsContext.saveGraphicsState()
            let g = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.current = g
            s.draw(at: NSPoint(x: 10, y: 6))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// Side by side with white separators (all the same height).
    static func hstack(_ parts: [RGBAImage], gap: Int = 8) -> RGBAImage {
        let h = parts.map(\.height).max() ?? 0
        let w = parts.map(\.width).reduce(0, +) + gap * max(0, parts.count - 1)
        var out = RGBAImage(width: w, height: h, fill: 255)
        var x0 = 0
        for p in parts {
            for row in 0..<p.height {
                let s = row * p.width * 4, d = (row * w + x0) * 4
                out.data.replaceSubrange(d..<(d + p.width * 4), with: p.data[s..<(s + p.width * 4)])
            }
            x0 += p.width + gap
        }
        return out
    }

    static func vstack(_ parts: [RGBAImage], gap: Int = 10) -> RGBAImage {
        let w = parts.map(\.width).max() ?? 0
        let h = parts.map(\.height).reduce(0, +) + gap * max(0, parts.count - 1)
        var out = RGBAImage(width: w, height: h, fill: 255)
        var y0 = 0
        for p in parts {
            for row in 0..<p.height {
                let s = row * p.width * 4, d = ((y0 + row) * w) * 4
                out.data.replaceSubrange(d..<(d + p.width * 4), with: p.data[s..<(s + p.width * 4)])
            }
            y0 += p.height + gap
        }
        return out
    }
}

struct Rect: Equatable, Codable {
    var x: Int, y: Int, w: Int, h: Int
    func offset(_ dx: Int, _ dy: Int) -> Rect { Rect(x: x + dx, y: y + dy, w: w, h: h) }
}

/// Simple single-channel helpers (Float gray images).
enum Planar {
    /// Separable Gaussian blur (OpenCV GaussianBlur ksize 5 -> sigma 1.1), edges replicated.
    static func gaussian5(_ g: [Float], _ w: Int, _ h: Int) -> [Float] {
        let k: [Float] = { let s: Float = 1.1; let v = (-2...2).map { exp(-Float($0 * $0) / (2 * s * s)) }
                           let t = v.reduce(0, +); return v.map { $0 / t } }()
        var tmp = [Float](repeating: 0, count: g.count), out = tmp
        for y in 0..<h {
            for x in 0..<w {
                var a: Float = 0
                for d in -2...2 { a += k[d + 2] * g[y * w + min(w - 1, max(0, x + d))] }
                tmp[y * w + x] = a
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var a: Float = 0
                for d in -2...2 { a += k[d + 2] * tmp[min(h - 1, max(0, y + d)) * w + x] }
                out[y * w + x] = a
            }
        }
        return out
    }

    /// 2x2 area average (half size, like cv2.resize INTER_AREA to w/2, h/2).
    static func half(_ g: [Float], _ w: Int, _ h: Int) -> ([Float], Int, Int) {
        let w2 = w / 2, h2 = h / 2
        var out = [Float](repeating: 0, count: w2 * h2)
        for y in 0..<h2 {
            for x in 0..<w2 {
                let a = g[(2 * y) * w + 2 * x], b = g[(2 * y) * w + 2 * x + 1]
                let c = g[(2 * y + 1) * w + 2 * x], d = g[(2 * y + 1) * w + 2 * x + 1]
                out[y * w2 + x] = (a + b + c + d) / 4
            }
        }
        return (out, w2, h2)
    }

    /// Binary max/min filter (square kernel) on 0/1 masks: dilate when `max`, erode otherwise.
    static func morph(_ m: [UInt8], _ w: Int, _ h: Int, size: Int, max isMax: Bool) -> [UInt8] {
        var src = m.map { $0 == 0 ? UInt8(0) : 255 }
        var out = [UInt8](repeating: 0, count: m.count)
        src.withUnsafeMutableBytes { s in
            out.withUnsafeMutableBytes { d in
                var sb = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                       rowBytes: w)
                var db = vImage_Buffer(data: d.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                       rowBytes: w)
                let k = vImagePixelCount(size)
                if isMax {
                    vImageMax_Planar8(&sb, &db, nil, 0, 0, k, k, vImage_Flags(kvImageEdgeExtend))
                } else {
                    vImageMin_Planar8(&sb, &db, nil, 0, 0, k, k, vImage_Flags(kvImageEdgeExtend))
                }
            }
        }
        return out.map { $0 == 0 ? 0 : 1 }
    }

    /// Bounding box of all set pixels, or nil.
    static func bbox(_ m: [UInt8], _ w: Int, _ h: Int) -> Rect? {
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for y in 0..<h {
            for x in 0..<w where m[y * w + x] != 0 {
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
        }
        return x1 < 0 ? nil : Rect(x: x0, y: y0, w: x1 - x0 + 1, h: y1 - y0 + 1)
    }

    /// Variance of the Laplacian (sharpness), on a gray image.
    static func laplacianVariance(_ g: [Float], _ w: Int, _ h: Int) -> Float {
        guard w > 2, h > 2 else { return 0 }
        var sum: Float = 0, sum2: Float = 0, n: Float = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let l = g[i - 1] + g[i + 1] + g[i - w] + g[i + w] - 4 * g[i]
                sum += l; sum2 += l * l; n += 1
            }
        }
        let mean = sum / n
        return sum2 / n - mean * mean
    }
}
