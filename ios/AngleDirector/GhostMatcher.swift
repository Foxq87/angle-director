import CoreGraphics
import CoreVideo
import UIKit
import Vision

/// How close the live camera is to the chosen AI preview (the ghost), and what to do to get closer.
///
/// Three signals, all on-device:
/// 1. **Layout**: a coarse 18×24 grid of brightness and of edges, compared by normalized cross-correlation
///    (best over ±2 cells of shift, so hand shake doesn't matter). Edges carry most of the weight: they move
///    when the viewpoint moves, while brightness alone is dominated by sky/ground and barely changes.
///    Measured on real fal renders: same view 0.96–1.0, camera lower 0.61, much closer 0.48, other angles ~0.55.
/// 2. **Subject**: size and position of the person (or most salient object) in the ghost vs the live frame.
///    Size says "closer/farther", position says "pan left/right/up/down".
/// 3. **Tilt**: the phone's camera elevation vs the elevation the target angle implies.
///
/// (Apple's image feature print, used before, describes WHAT is in the picture, not where you stand, so it
/// scored high from almost anywhere.)
struct MatchResult {
    var score: Double          // 0...1, how close you are
    var cue: Cue?              // the biggest fix, if any
    var bigMiss = false        // a fix that should beat creative cloud cues
}

final class GhostMatcher {
    let tip: Tip
    private let ghostLayout: LayoutGrid
    private let ghostSubject: CGRect?
    /// The ghost as it would look from a bit closer (>1) or farther (<1): tells which way to walk
    /// even when no person/object is detected.
    private static let scales: [Float] = [0.7, 0.85, 1.2, 1.45]
    private let ghostScaled: [(scale: Float, grid: LayoutGrid)]

    /// Heavy (Vision + resampling): build it off the main thread.
    init?(tip: Tip, ghost: UIImage) {
        guard let cg = ghost.cgImage, let layout = LayoutGrid(cgImage: cg) else { return nil }
        self.tip = tip
        ghostLayout = layout
        ghostScaled = Self.scales.map { ($0, layout.zoomed(by: $0)) }
        ghostSubject = FrameAnalyzer.subject(in: VNImageRequestHandler(cgImage: cg, orientation: .up))
    }

    /// Camera elevation (degrees, + = looking up) that the target's vertical_angle implies.
    static func wantedElevation(for tip: Tip) -> Double {
        tip.verticalAngle < 0 ? -tip.verticalAngle * 0.5 : -tip.verticalAngle * 0.85
    }

    func evaluate(buffer: CVPixelBuffer, liveSubject: CGRect?, elevation: Double?) -> MatchResult {
        // 1) Layout
        var layout01 = 0.0
        var layoutCue: Cue?
        var layoutBigMiss = false
        if let live = LayoutGrid(buffer: buffer) {
            func similarity(_ g: LayoutGrid) -> Double {
                0.3 * Double(live.lumaSimilarity(to: g)) + 0.7 * Double(live.edgeSimilarity(to: g))
            }
            let atSameDistance = similarity(ghostLayout)
            layout01 = Self.unit(atSameDistance, from: 0.5, to: 0.85) // a real camera never matches an AI render perfectly
            // Does the live view fit a zoomed-in or zoomed-out ghost clearly better? Then walk that way.
            if let best = ghostScaled.map({ ($0.scale, similarity($0.grid)) }).max(by: { $0.1 < $1.1 }),
               best.1 > atSameDistance + 0.05 {
                layoutCue = best.0 > 1 ? Cue(text: "Step back a bit", kind: .distance) : Cue(text: "Step closer", kind: .distance)
                layoutBigMiss = best.0 >= 1.45 || best.0 <= 0.7
            }
        }

        // 2) Subject size + position
        var subject01: Double?
        var cue: Cue?
        var bigMiss = false
        if let g = ghostSubject, let l = liveSubject {
            let sizeRatio = sqrt(max(l.area, 1e-4) / max(g.area, 1e-4)) // <1: live subject smaller than target
            let dx = l.midX - g.midX, dy = l.midY - g.midY
            let sizeScore = exp(-pow(log(sizeRatio) / 0.3, 2))
            let posScore = exp(-(dx * dx + dy * dy) / (0.15 * 0.15))
            subject01 = sizeScore * posScore

            // The biggest single fix, in the order a photographer would do them.
            if sizeRatio < 0.8 {
                cue = Cue(text: "Step closer", kind: .distance); bigMiss = sizeRatio < 0.65
            } else if sizeRatio > 1.25 {
                cue = Cue(text: "Step back a bit", kind: .distance); bigMiss = sizeRatio > 1.5
            } else if abs(dx) > 0.1 {
                // Subject too far right in the frame -> turn the camera right, and vice versa.
                cue = Cue(text: dx > 0 ? "Pan right slightly" : "Pan left slightly", kind: .position); bigMiss = abs(dx) > 0.2
            } else if abs(dy) > 0.1 {
                cue = Cue(text: dy > 0 ? "Tilt down slightly" : "Tilt up slightly", kind: .tilt); bigMiss = abs(dy) > 0.2
            }
        }

        if cue == nil, let layoutCue { cue = layoutCue; bigMiss = layoutBigMiss }

        // 3) Tilt
        var tilt01: Double?
        if let elevation {
            let diff = Self.wantedElevation(for: tip) - elevation
            tilt01 = exp(-pow(diff / 20, 2))
            if cue == nil, abs(diff) > 12 {
                cue = Cue(text: diff > 0 ? "Tilt up slightly" : "Tilt down slightly", kind: .tilt)
            }
        }

        // Weighted mean of what we have.
        var parts: [(Double, Double)] = [(layout01, subject01 == nil ? 0.75 : 0.4)]
        if let subject01 { parts.append((subject01, 0.4)) }
        if let tilt01 { parts.append((tilt01, subject01 == nil ? 0.25 : 0.2)) }
        let weight = parts.reduce(0) { $0 + $1.1 }
        let score = parts.reduce(0) { $0 + $1.0 * $1.1 } / weight
        return MatchResult(score: score, cue: cue, bigMiss: bigMiss)
    }

    private static func unit(_ v: Double, from lo: Double, to hi: Double) -> Double {
        max(0, min(1, (v - lo) / (hi - lo)))
    }
}

/// Coarse picture layout: an 18×24 (portrait 3:4) grid of brightness, and of brightness gradients (edges).
struct LayoutGrid {
    static let cols = 18, rows = 24
    let luma: [Float]
    let edges: [Float]

    init(raw: [Float]) {
        let c = Self.cols, r = Self.rows
        luma = raw
        var e = [Float](repeating: 0, count: c * r)
        for y in 0..<r {
            for x in 0..<c {
                let gx = raw[y * c + min(c - 1, x + 1)] - raw[y * c + max(0, x - 1)]
                let gy = raw[min(r - 1, y + 1) * c + x] - raw[max(0, y - 1) * c + x]
                e[y * c + x] = (gx * gx + gy * gy).squareRoot()
            }
        }
        edges = e
    }

    /// From a camera frame: average 4×4 samples per cell straight from the luma plane (or green in BGRA).
    init?(buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer) else {
            return nil
        }
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let step = planar ? 1 : 4
        let channel = planar ? 0 : 1
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let c = Self.cols, r = Self.rows, s = 4
        var raw = [Float](repeating: 0, count: c * r)
        for gy in 0..<r {
            for gx in 0..<c {
                var sum = 0
                for sy in 0..<s {
                    for sx in 0..<s {
                        let x = (gx * s + sx) * width / (c * s)
                        let y = (gy * s + sy) * height / (r * s)
                        sum += Int(ptr[y * rowBytes + x * step + channel])
                    }
                }
                raw[gy * c + gx] = Float(sum) / Float(s * s * 255)
            }
        }
        self.init(raw: raw)
    }

    /// From the ghost image: draw it into a small gray bitmap, then average 4×4 blocks.
    init?(cgImage: CGImage) {
        let c = Self.cols, r = Self.rows, s = 4
        let w = c * s, h = r * s
        var pixels = [UInt8](repeating: 0, count: w * h)
        let ok: Bool = pixels.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h)) // ghost and camera are both 3:4 portrait
            return true
        }
        guard ok else { return nil }
        var raw = [Float](repeating: 0, count: c * r)
        for gy in 0..<r {
            for gx in 0..<c {
                var sum = 0
                for sy in 0..<s { for sx in 0..<s { sum += Int(pixels[(gy * s + sy) * w + gx * s + sx]) } }
                raw[gy * c + gx] = Float(sum) / Float(s * s * 255)
            }
        }
        self.init(raw: raw)
    }

    /// The same picture seen from closer (factor > 1) or farther (< 1): resample around the center.
    func zoomed(by factor: Float) -> LayoutGrid {
        let c = Self.cols, r = Self.rows
        let cx = Float(c - 1) / 2, cy = Float(r - 1) / 2
        var out = [Float](repeating: 0, count: c * r)
        for y in 0..<r {
            for x in 0..<c {
                let sx = min(max(cx + (Float(x) - cx) / factor, 0), Float(c - 1))
                let sy = min(max(cy + (Float(y) - cy) / factor, 0), Float(r - 1))
                let x0 = Int(sx), y0 = Int(sy), x1 = min(x0 + 1, c - 1), y1 = min(y0 + 1, r - 1)
                let fx = sx - Float(x0), fy = sy - Float(y0)
                let top = luma[y0 * c + x0] * (1 - fx) + luma[y0 * c + x1] * fx
                let bottom = luma[y1 * c + x0] * (1 - fx) + luma[y1 * c + x1] * fx
                out[y * c + x] = top * (1 - fy) + bottom * fy
            }
        }
        return LayoutGrid(raw: out)
    }

    func lumaSimilarity(to other: LayoutGrid) -> Float { Self.bestNCC(luma, other.luma) }
    func edgeSimilarity(to other: LayoutGrid) -> Float { Self.bestNCC(edges, other.edges) }

    /// Best Pearson correlation over shifts of up to ±2 cells (tolerates hand shake and small framing drift).
    static func bestNCC(_ a: [Float], _ b: [Float], maxShift: Int = 2) -> Float {
        let c = cols, r = rows
        var best: Float = -1
        for dy in -maxShift...maxShift {
            for dx in -maxShift...maxShift {
                var n: Float = 0, sa: Float = 0, sb: Float = 0, saa: Float = 0, sbb: Float = 0, sab: Float = 0
                for y in max(0, dy)..<min(r, r + dy) {
                    for x in max(0, dx)..<min(c, c + dx) {
                        let p = a[y * c + x], q = b[(y - dy) * c + (x - dx)]
                        n += 1; sa += p; sb += q; saa += p * p; sbb += q * q; sab += p * q
                    }
                }
                let cov = sab - sa * sb / n
                let va = saa - sa * sa / n, vb = sbb - sb * sb / n
                if va > 1e-9, vb > 1e-9 { best = max(best, cov / (va * vb).squareRoot()) }
            }
        }
        return best
    }
}
