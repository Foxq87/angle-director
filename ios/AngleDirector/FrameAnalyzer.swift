import CoreMotion
import Vision

/// What the on-device models see in one frame. All rects are normalized, top-left origin, portrait.
struct SceneGeometry {
    enum SubjectKind { case none, face, person, salient }

    var subject: CGRect?
    var subjectKind: SubjectKind = .none
    var face: CGRect?
    var horizonDegrees: Double?
    var signature: [Float] = [] // 8x8 luma grid, for "did the scene change?"

    static let empty = SceneGeometry()

    /// Mean absolute difference between two luma signatures (0...1).
    static func difference(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        return zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } / Float(a.count)
    }
}

/// Runs Apple's Vision models on camera frames. Cheap enough for ~10 Hz on a recent iPhone.
final class FrameAnalyzer {
    private var busy = false

    /// Returns nil when the previous frame is still being analyzed (drop instead of queueing).
    func analyze(_ buffer: CVPixelBuffer) -> SceneGeometry? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }

        var result = SceneGeometry()
        result.signature = Self.signature(buffer)

        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        let faces = VNDetectFaceRectanglesRequest()
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let horizon = VNDetectHorizonRequest()
        try? handler.perform([faces, humans, horizon])

        if let angle = horizon.results?.first?.angle {
            result.horizonDegrees = Double(angle) * 180 / .pi
        }
        let face = faces.results?.max(by: { $0.boundingBox.area < $1.boundingBox.area })
        let human = humans.results?.max(by: { $0.boundingBox.area < $1.boundingBox.area })
        result.face = face.map { Self.flip($0.boundingBox) }

        if let human {
            result.subject = Self.flip(human.boundingBox)
            result.subjectKind = .person
        } else if let face {
            result.subject = Self.flip(face.boundingBox)
            result.subjectKind = .face
        } else {
            // No people: fall back to "where would a person look first?"
            let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
            try? handler.perform([saliency])
            if let objects = saliency.results?.first?.salientObjects, !objects.isEmpty {
                let union = objects.dropFirst().reduce(objects[0].boundingBox) { $0.union($1.boundingBox) }
                result.subject = Self.flip(union)
                result.subjectKind = .salient
            }
        }
        return result
    }

    /// The main subject of a still image (the ghost): largest person, else largest face, else the salient region.
    static func subject(in handler: VNImageRequestHandler) -> CGRect? {
        let faces = VNDetectFaceRectanglesRequest()
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        try? handler.perform([faces, humans])
        if let human = humans.results?.max(by: { $0.boundingBox.area < $1.boundingBox.area }) { return flip(human.boundingBox) }
        if let face = faces.results?.max(by: { $0.boundingBox.area < $1.boundingBox.area }) { return flip(face.boundingBox) }
        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        try? handler.perform([saliency])
        guard let objects = saliency.results?.first?.salientObjects, !objects.isEmpty else { return nil }
        return flip(objects.dropFirst().reduce(objects[0].boundingBox) { $0.union($1.boundingBox) })
    }

    /// Vision uses a bottom-left origin; SwiftUI uses top-left.
    private static func flip(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// 8x8 average luma. Works for the camera's YUV frames and the Simulator's BGRA frames.
    static func signature(_ buffer: CVPixelBuffer, grid: Int = 8) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer) else {
            return []
        }
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let pixelBytes = planar ? 1 : 4
        let channel = planar ? 0 : 1 // Y plane, or green in BGRA
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        var out = [Float]()
        out.reserveCapacity(grid * grid)
        let samples = 4
        for gy in 0..<grid {
            for gx in 0..<grid {
                var sum = 0
                for sy in 0..<samples {
                    for sx in 0..<samples {
                        let x = (gx * samples + sx) * width / (grid * samples)
                        let y = (gy * samples + sy) * height / (grid * samples)
                        sum += Int(ptr[y * rowBytes + x * pixelBytes + channel])
                    }
                }
                out.append(Float(sum) / Float(samples * samples * 255))
            }
        }
        return out
    }
}

extension CGRect {
    var area: CGFloat { width * height }
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Phone attitude from CoreMotion gravity. Roll: 0 = level, + = turned clockwise.
/// Elevation: where the back camera points. 0 = horizon, + = up, - = down.
final class MotionMonitor {
    private let manager = CMMotionManager()
    private(set) var available = false
    private(set) var roll: Double = 0
    private(set) var elevation: Double = 0

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let g = motion?.gravity else { return }
            self.available = true
            self.roll = atan2(g.x, -g.y) * 180 / .pi
            self.elevation = asin(max(-1, min(1, g.z))) * 180 / .pi
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }
}
