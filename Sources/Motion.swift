import Foundation

/// Quad tiles (x, y, w, h) in the 720x576 picture, as in enhance.TILES.
let tiles: [Int: Rect] = [1: Rect(x: 10, y: 9, w: 346, h: 278), 2: Rect(x: 364, y: 9, w: 346, h: 278),
                          3: Rect(x: 10, y: 293, w: 346, h: 278), 4: Rect(x: 364, y: 293, w: 346, h: 278)]

@inline(__always) private func u8(_ v: Float) -> Float { min(255, max(0, v.rounded())) }

/// Gray as OpenCV does it on uint8 pictures (values rounded to whole levels).
private func grayU8(_ img: RGBAImage) -> [Float] { img.gray().map(u8) }

/// Running-average background model for one camera tile, tuned for noisy analog video (TileDetector in Python).
final class TileDetector {
    let threshold: Float, minArea: Float, framesNeeded: Int
    private let keep: [UInt8]?  // 1 = watched, 0 = ignore zone, at the detector's half resolution
    private var bg: [Float]?
    private var streak = 0
    /// After a light change (the camera switching to or from night mode, a lamp): frames left before giving up
    /// waiting, and calm frames in a row so far. The switch takes several frames, which looked like motion.
    private var settling = 0, calm = 0
    static let settleMax = 10 * 25, calmNeeded = 25  // at most 10 s; steady for 1 s
    private(set) var status = "starting"

    init(threshold: Float, minArea: Float, framesNeeded: Int, zones: [[CGPoint]], tile: Rect) {
        self.threshold = threshold; self.minArea = minArea; self.framesNeeded = framesNeeded
        keep = zones.isEmpty ? nil : Zones.keepMask(zones, width: tile.w / 2, height: tile.h / 2, scale: 0.5)
    }

    /// (hit, motion box in tile pixels)
    func update(_ tile: RGBAImage) -> (Bool, Rect?) {
        let (h0, w2, h2) = Planar.half(tile.gray().map(u8), tile.width, tile.height)
        let g = Planar.gaussian5(h0.map(u8), w2, h2).map(u8)
        let n = Float(g.count)
        let mean = g.reduce(0, +) / n
        let std = (g.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n).squareRoot()
        if mean > 238 || std < 3 { status = "no picture"; bg = nil; streak = 0; return (false, nil) }
        guard var b = bg else { bg = g; status = "learning"; return (false, nil) }
        // exposure follow: the camera switching to night mode brightens the whole picture over ~3 s (2 levels a
        // frame), faster than the background learns. Scaling the background to the picture's brightness cancels a
        // whole-picture fade; a person or car still differs locally.
        let bMean = b.reduce(0, +) / n
        let gain = bMean > 1 ? min(4, max(0.25, mean / bMean)) : 1
        var mask = [UInt8](repeating: 0, count: g.count)
        for i in 0..<g.count where abs(g[i] - u8(b[i] * gain)) > threshold { mask[i] = 1 }
        mask = Planar.morph(Planar.morph(mask, w2, h2, size: 3, max: false), w2, h2, size: 3, max: true)  // open
        mask = Planar.morph(mask, w2, h2, size: 5, max: true)  // dilate
        if let keep { for i in 0..<mask.count { mask[i] &= keep[i] } }
        let frac = Float(mask.reduce(0) { $0 + Int($1) }) / n
        if frac > 0.5 {  // light change / view switch: relearn, then wait until the picture is steady
            bg = g; streak = 0; settling = Self.settleMax; calm = 0; status = "light change"; return (false, nil)
        }
        if settling > 0 {  // follow the picture frame by frame until it has not changed for calmNeeded frames
            settling -= 1
            calm = frac > minArea ? 0 : calm + 1
            if calm >= Self.calmNeeded { settling = 0 }
            bg = g; streak = 0; status = "light change"; return (false, nil)
        }
        let moving = frac > minArea
        let a: Float = moving ? 0.01 : 0.05
        for i in 0..<g.count { b[i] = (1 - a) * b[i] + a * g[i] }
        bg = b
        streak = moving ? streak + 1 : 0
        status = moving ? "motion" : "watching"
        guard streak >= framesNeeded, let box = Planar.bbox(mask, w2, h2) else { return (false, nil) }
        return (true, Rect(x: box.x * 2, y: box.y * 2, w: box.w * 2, h: box.h * 2))
    }
}

enum Zones {
    /// zones.json: {"4": [[[x, y], ...], ...]} polygons in tile pixels; keys starting with "_" are comments.
    static func load(_ url: URL) -> [Int: [[CGPoint]]] {
        guard let d = try? Data(contentsOf: url), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return [:] }
        var out: [Int: [[CGPoint]]] = [:]
        for (k, v) in j where !k.hasPrefix("_") {
            guard let cam = Int(k), let polys = v as? [[[Double]]] else { continue }
            out[cam] = polys.map { $0.map { CGPoint(x: $0[0], y: $0[1]) } }
        }
        return out
    }

    /// True when `p` (tile pixels) is inside one of the polygons (even-odd rule, as keepMask).
    static func contains(_ polys: [[CGPoint]], _ p: CGPoint) -> Bool {
        polys.contains { poly in
            var inside = false, j = poly.count - 1
            for i in 0..<poly.count {
                if (poly[i].y > p.y) != (poly[j].y > p.y),
                   p.x <= (poly[j].x - poly[i].x) * (p.y - poly[i].y) / (poly[j].y - poly[i].y) + poly[i].x { inside.toggle() }
                j = i
            }
            return inside
        }
    }

    /// 1 outside every polygon, 0 inside (even-odd rule), polygons scaled by `scale`.
    static func keepMask(_ polys: [[CGPoint]], width w: Int, height h: Int, scale: CGFloat) -> [UInt8] {
        var m = [UInt8](repeating: 1, count: w * h)
        for poly in polys {
            let p = poly.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
            for y in 0..<h {
                for x in 0..<w {
                    let px = CGFloat(x), py = CGFloat(y)
                    var inside = false, j = p.count - 1
                    for i in 0..<p.count {
                        if (p[i].y > py) != (p[j].y > py),
                           px <= (p[j].x - p[i].x) * (py - p[i].y) / (p[j].y - p[i].y) + p[i].x { inside.toggle() }
                        j = i
                    }
                    if inside { m[y * w + x] = 0 }
                }
            }
        }
        return m
    }
}

enum ViewCheck {
    /// True when most of the picture changed at once: the CS74Q switched view (or tore mid-switch).
    static func cut(_ prev: [Float]?, _ cur: [Float]) -> Bool {
        guard let prev else { return false }
        var changed = 0
        for i in 0..<cur.count where abs(cur[i] - prev[i]) > 30 { changed += 1 }
        return Float(changed) / Float(cur.count) > 0.30
    }

    /// 90x72 block average of the gray picture (8x8 blocks), for cut().
    static func thumb(_ g: [Float], _ w: Int, _ h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: 90 * 72)
        for by in 0..<72 {
            for bx in 0..<90 {
                var s: Float = 0
                for y in (by * 8)..<(by * 8 + 8) { for x in (bx * 8)..<(bx * 8 + 8) { s += g[y * w + x] } }
                out[by * 90 + bx] = u8(s / 64)
            }
        }
        return out
    }

    /// The quad view has bright divider lines around the centre.
    static func isQuad(_ g: [Float], _ w: Int, _ h: Int) -> Bool {
        func colMean(_ x: Int) -> Float { var s: Float = 0; for y in 20..<(h - 20) { s += g[y * w + x] }; return s / Float(h - 40) }
        func rowMean(_ y: Int) -> Float { var s: Float = 0; for x in 20..<(w - 20) { s += g[y * w + x] }; return s / Float(w - 40) }
        let col = (356..<364).map(colMean).max()! - (330..<350).map(colMean).reduce(0, +) / 20
        let row = (285..<295).map(rowMean).max()! - (260..<280).map(rowMean).reduce(0, +) / 20
        return col > 25 || row > 25
    }
}

/// Composite of an event: static background from the temporal median + the moving subject from its single
/// sharpest frame (compose() / subject_mask() in Python).
enum Composite {
    static func gaussian(_ g: [Float], _ w: Int, _ h: Int, sigma: Float) -> [Float] {
        let r = Int((sigma * 3).rounded(.up))
        var k = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let t = k.reduce(0, +); k = k.map { $0 / t }
        var tmp = [Float](repeating: 0, count: g.count), out = tmp
        for y in 0..<h { for x in 0..<w { var a: Float = 0
            for d in -r...r { a += k[d + r] * g[y * w + min(w - 1, max(0, x + d))] }; tmp[y * w + x] = a } }
        for y in 0..<h { for x in 0..<w { var a: Float = 0
            for d in -r...r { a += k[d + r] * tmp[min(h - 1, max(0, y + d)) * w + x] }; out[y * w + x] = a } }
        return out
    }

    /// (soft alpha 0...1, box) of what differs from the background.
    static func subjectMask(_ tile: RGBAImage, _ background: RGBAImage) -> ([Float], Rect?) {
        let w = tile.width, h = tile.height
        let a = Planar.gaussian5(grayU8(tile), w, h).map(u8), b = Planar.gaussian5(grayU8(background), w, h).map(u8)
        var m = [UInt8](repeating: 0, count: w * h)
        for i in 0..<m.count where abs(a[i] - b[i]) > 22 { m[i] = 1 }
        m = Planar.morph(Planar.morph(m, w, h, size: 3, max: false), w, h, size: 3, max: true)     // open
        m = Planar.morph(Planar.morph(m, w, h, size: 15, max: true), w, h, size: 15, max: false)   // close
        // drop specks of analog noise: keep components of at least 0.2 % of the picture
        var keep = [UInt8](repeating: 0, count: w * h), seen = [Bool](repeating: false, count: w * h)
        let minPx = Int(Float(w * h) * 0.002)
        var stack = [Int]()
        for start in 0..<m.count where m[start] == 1 && !seen[start] {
            var comp = [Int]()
            stack.append(start); seen[start] = true
            while let i = stack.popLast() {
                comp.append(i)
                let x = i % w, y = i / w
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)] {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                    let j = ny * w + nx
                    if m[j] == 1 && !seen[j] { seen[j] = true; stack.append(j) }
                }
            }
            if comp.count >= minPx { for i in comp { keep[i] = 1 } }
        }
        guard let box = Planar.bbox(keep, w, h) else { return ([Float](repeating: 0, count: w * h), nil) }
        let soft = gaussian(Planar.morph(keep, w, h, size: 9, max: true).map(Float.init), w, h, sigma: 4)
        return (soft.map { min(1, $0 * 1.5) }, box)
    }

    static func median(_ frames: [RGBAImage]) -> RGBAImage {
        let w = frames[0].width, h = frames[0].height, n = frames.count
        var out = RGBAImage(width: w, height: h, fill: 255)
        var v = [UInt8](repeating: 0, count: n)
        for i in 0..<(w * h * 4) where i % 4 != 3 {
            for f in 0..<n { v[f] = frames[f].data[i] }
            v.sort()
            out.data[i] = n % 2 == 1 ? v[n / 2] : UInt8((Int(v[n / 2 - 1]) + Int(v[n / 2]) + 1) / 2)
        }
        return out
    }

    static func sharpness(_ img: RGBAImage, _ r: Rect? = nil) -> Float {
        let part = r.map { img.crop($0) } ?? img
        return Planar.laplacianVariance(part.gray(), part.width, part.height)
    }

    /// (composite, index of the frame the subject comes from, subject box)
    static func compose(_ tiles: [RGBAImage], trigger: Int) -> (RGBAImage, Int, Rect?) {
        let background = median(tiles)
        var cand = Array(max(0, trigger - 3)..<tiles.count)
        if cand.isEmpty { cand = Array(0..<tiles.count) }
        var masks: [Int: ([Float], Rect?)] = [:], areas: [Int: Float] = [:]
        for i in cand {
            let m = subjectMask(tiles[i], background)
            masks[i] = m
            areas[i] = m.0.reduce(0, +) / Float(m.0.count)
        }
        let biggest = areas.values.max() ?? 0
        if biggest < 0.003 {  // nothing against the background: the sharpest frame
            let best = cand.max { sharpness(tiles[$0]) < sharpness(tiles[$1]) }!
            return (tiles[best], best, nil)
        }
        let visible = cand.filter { areas[$0]! >= 0.6 * biggest }
        let best = visible.max { a, b in
            (masks[a]!.1.map { sharpness(tiles[a], $0) } ?? 0) < (masks[b]!.1.map { sharpness(tiles[b], $0) } ?? 0)
        }!
        let (alpha, box) = masks[best]!
        var comp = background
        let subj = tiles[best]
        for p in 0..<alpha.count {
            let a = alpha[p]
            for c in 0..<3 {
                let i = p * 4 + c
                comp.data[i] = UInt8(clamping: Int((Float(background.data[i]) * (1 - a) + Float(subj.data[i]) * a)))
            }
        }
        return (comp, best, box)
    }
}

/// Something that crosses the motion box in a flash and leaves it as it was: a water drop or an insect falling past
/// the lens (29/11 08:09 on camera 3: top to bottom of the picture in 3 frames, 0.12 s). A person stays in the box:
/// it keeps looking different from before the motion for the whole second after the trigger.
enum Flash {
    /// Share of the box's pixels more than 25 grey levels away from the event's first frame, per frame from the trigger.
    static func changed(_ frames: [RGBAImage], box b: Rect, trigger: Int) -> [Float] {
        guard let first = frames.first, trigger < frames.count else { return [] }
        let x = max(0, b.x), y = max(0, b.y), w = min(first.width, b.x + b.w) - x, h = min(first.height, b.y + b.h) - y
        guard w > 2, h > 2 else { return [] }
        let r = Rect(x: x, y: y, w: w, h: h), ref = first.crop(r).gray()
        return frames[trigger...].map { f in
            let c = f.crop(r).gray()
            return Float(zip(c, ref).filter { abs($0.0 - $0.1) > 25 }.count) / Float(c.count)
        }
    }

    /// At least 5 % of the box changed at its peak, back under a fifth of that within 5 frames (0.2 s) and staying
    /// there for at least 10 frames. A person walking out of a box takes 7 frames or more (27-28/11).
    static func passing(_ frames: [RGBAImage], box b: Rect, trigger: Int) -> Bool {
        let d = changed(frames, box: b, trigger: trigger)
        guard let peak = d.max(), peak >= 0.05, let p = d.firstIndex(of: peak),
              let q = d[p...].firstIndex(where: { $0 <= 0.2 * peak }) else { return false }
        return q - p <= 5 && d.count - q >= 10 && d[q...].allSatisfy { $0 <= 0.2 * peak }
    }
}
