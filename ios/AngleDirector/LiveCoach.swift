import SwiftUI
import UIKit
import Vision

/// One short, glanceable instruction.
struct Cue: Equatable {
    enum Kind: String { case level, tilt, height, zoom, position, distance, ok }
    enum Source { case device, cloud }

    var text: String
    var kind: Kind
    var zoom: CGFloat? = nil
    var source: Source = .device
    var urgent = false

    static let good = Cue(text: "Looks good", kind: .ok)

    static func == (a: Cue, b: Cue) -> Bool { a.text == b.text }

    var icon: String {
        let lower = text.lowercased()
        switch kind {
        case .level: return "level"
        case .zoom: return "plus.magnifyingglass"
        case .distance: return "figure.walk"
        case .ok: return "checkmark.circle.fill"
        case .position:
            if lower.contains("left") { return "arrow.left" }
            if lower.contains("right") { return "arrow.right" }
            return "arrow.left.and.right"
        case .tilt, .height:
            let down = ["down", "lower", "knee", "crouch", "squat", "ground", "kneel"].contains { lower.contains($0) }
            return down ? "arrow.down" : "arrow.up"
        }
    }
}

/// Always-on coach. Mixes instant on-device signals (CoreMotion + Vision, ~10 Hz) with a throttled
/// creative cue from a fast cloud VLM (~every 3.5 s), then debounces so the pill never flickers.
@MainActor
final class LiveCoach: ObservableObject {
    @Published private(set) var cue = Cue.good
    @Published private(set) var geometry = SceneGeometry.empty
    @Published private(set) var roll: Double = 0
    @Published private(set) var motionAvailable = false
    @Published private(set) var cloudStatus = "cloud: waiting"
    @Published private(set) var matchScore: Double?

    // Tunables
    private let cloudInterval: TimeInterval = 3.5
    private let cloudFreshFor: TimeInterval = 5
    private let minShow: TimeInterval = 1.5
    private let persistFor: TimeInterval = 0.6
    private let sceneChangeThreshold: Float = 0.04

    private let motion = MotionMonitor()
    private let analyzer = FrameAnalyzer()
    private weak var camera: CameraManager?
    private var timer: Timer?

    private var shownAt = Date.distantPast
    private var pending: Cue?
    private var pendingSince = Date.distantPast

    private var cloudCue: Cue?
    private var cloudAt = Date.distantPast
    private var cloudInFlight = false
    private var lastCloudSent = Date.distantPast
    private var lastCloudSignature: [Float]?
    private var cloudBackoffUntil = Date.distantPast
    private var forceCloud = false

    private(set) var target: Tip?
    private var ghostPrint: VNFeaturePrintObservation?
    private var matchInFlight = false
    private var lastMatch = Date.distantPast

    // MARK: - Lifecycle

    func start(camera: CameraManager) {
        self.camera = camera
        motion.start()
        let analyzer = self.analyzer
        camera.onFrame = { [weak self] buffer in
            // Runs on the camera's video queue.
            guard let geometry = analyzer.analyze(buffer) else { return }
            Task { @MainActor in self?.geometry = geometry }
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        motion.stop()
        camera?.onFrame = nil
    }

    /// Steer cues toward a chosen preview (nil = general coaching).
    func setTarget(_ tip: Tip?, ghost: UIImage?) {
        target = tip
        forceCloud = true
        cloudCue = nil
        matchScore = nil
        ghostPrint = nil
        guard tip != nil, let cg = ghost?.cgImage else { return }
        Task.detached(priority: .userInitiated) {
            let print = Self.featurePrint(VNImageRequestHandler(cgImage: cg, orientation: .up))
            await MainActor.run { self.ghostPrint = print }
        }
    }

    // MARK: - Loop

    private func tick() {
        let now = Date()
        roll = motion.roll
        motionAvailable = motion.available
        updateDisplayed(with: candidate(now: now), now: now)
        maybeAskCloud(now: now)
        maybeMatchGhost(now: now)
    }

    /// Debounce: show each cue at least `minShow`; switch only when a new cue has persisted.
    private func updateDisplayed(with next: Cue, now: Date) {
        if next == cue {
            pending = nil
            cue = next // refresh source/zoom without restarting the timer
            return
        }
        if pending != next {
            pending = next
            pendingSince = now
        }
        let persist = next.urgent ? 0.25 : persistFor
        let show = next.urgent ? 0.5 : minShow
        guard now.timeIntervalSince(pendingSince) >= persist, now.timeIntervalSince(shownAt) >= show else { return }
        let wasGood = cue.kind == .ok
        print("[coach] cue -> \(next.text) (\(next.source))")
        cue = next
        shownAt = now
        pending = nil
        if next.kind == .ok && !wasGood {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else if next.kind != .ok {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    /// Priority: strong tilt > pitch toward target > fresh cloud cue > mild tilt > composition > looks good.
    private func candidate(now: Date) -> Cue {
        let upright = !motion.available || abs(motion.elevation) < 60

        // 1) Strong tilt: on-device, beats everything.
        if motion.available, upright, abs(motion.roll) > 10 {
            return Cue(text: "Level the horizon", kind: .level, urgent: true)
        }

        // 2) Target-aware camera pitch (low angle = look up a bit, high angle = look down).
        if motion.available, let target {
            let v = target.verticalAngle
            let want = v < 0 ? -v * 0.5 : -v * 0.85
            let diff = want - motion.elevation
            if diff > 15 { return Cue(text: "Tilt up slightly", kind: .tilt) }
            if diff < -15 { return Cue(text: "Tilt down slightly", kind: .tilt) }
        }

        // 3) Creative cue from the cloud, while fresh.
        // A cloud cue stays valid for a few seconds, or longer while the scene has not changed.
        if let cloud = cloudCue, cloud.kind != .ok {
            let age = now.timeIntervalSince(cloudAt)
            let unchanged = lastCloudSignature.map {
                SceneGeometry.difference($0, geometry.signature) <= sceneChangeThreshold
            } ?? false
            if age < cloudFreshFor || (unchanged && age < 15) { return cloud }
        }

        // 4) Mild tilt (or Vision's horizon when there is no motion data, e.g. Simulator).
        if motion.available, upright, abs(motion.roll) > 3.5 {
            return Cue(text: "Level the horizon", kind: .level)
        }
        if !motion.available, let h = geometry.horizonDegrees, abs(h) > 3 {
            return Cue(text: "Level the horizon", kind: .level)
        }

        // 5) Pointing at the floor or the sky by accident.
        if motion.available, target == nil {
            if motion.elevation < -35 { return Cue(text: "Tilt up slightly", kind: .tilt) }
            if motion.elevation > 35 { return Cue(text: "Tilt down slightly", kind: .tilt) }
        }

        // 6) Composition from Vision.
        if let c = compositionCue() { return c }

        return Cue.good
    }

    private func compositionCue() -> Cue? {
        guard let subject = geometry.subject, geometry.subjectKind != .none else { return nil }
        let isPerson = geometry.subjectKind == .person || geometry.subjectKind == .face
        let center = subject.center

        if center.x < 0.12 { return Cue(text: "Pan left slightly", kind: .position) }
        if center.x > 0.88 { return Cue(text: "Pan right slightly", kind: .position) }

        if isPerson {
            if let face = geometry.face, face.minY < 0.04 {
                return Cue(text: "Leave space above head", kind: .tilt)
            }
            if subject.area < 0.04 {
                let zoom = camera?.displayZoom ?? 1
                if zoom < 2, camera?.zoomPresets.contains(2) == true {
                    return Cue(text: "Switch to 2x", kind: .zoom, zoom: 2)
                }
                return Cue(text: "Step closer", kind: .distance)
            }
            if subject.area > 0.75 { return Cue(text: "Step back a bit", kind: .distance) }
            if target == nil, abs(center.x - 0.5) < 0.06, subject.width < 0.4 {
                return Cue(text: "Subject to left third", kind: .position)
            }
        }
        return nil
    }

    // MARK: - Cloud cue

    private func maybeAskCloud(now: Date) {
        guard !cloudInFlight,
              now >= cloudBackoffUntil,
              now.timeIntervalSince(lastCloudSent) >= cloudInterval,
              let buffer = camera?.latestPixelBuffer()
        else { return }

        let signature = geometry.signature
        let changed = lastCloudSignature.map { SceneGeometry.difference($0, signature) > sceneChangeThreshold } ?? true
        guard changed || forceCloud else { return }

        cloudInFlight = true
        forceCloud = false
        lastCloudSent = now
        lastCloudSignature = signature
        let target = self.target

        Task.detached(priority: .utility) {
            guard let uri = FrameEncoder.jpegDataURI(buffer) else {
                await MainActor.run { self.cloudInFlight = false }
                return
            }
            let started = Date()
            do {
                let response: LiveResponse = try await API.post("api/live", body: LiveRequest(image: uri, target: target), timeout: 6)
                let seconds = Date().timeIntervalSince(started)
                await MainActor.run { self.receiveCloud(response, seconds: seconds) }
            } catch {
                await MainActor.run {
                    self.cloudInFlight = false
                    self.cloudBackoffUntil = Date().addingTimeInterval(8)
                    self.cloudStatus = "cloud: offline"
                }
            }
        }
    }

    private func receiveCloud(_ response: LiveResponse, seconds: TimeInterval) {
        cloudInFlight = false
        Spend.shared.add(response.cost)
        cloudStatus = String(format: "cloud: %.1fs", seconds)
        let kind = Cue.Kind(rawValue: response.kind) ?? .ok
        cloudCue = Cue(text: response.cue, kind: kind, zoom: response.zoom.map { CGFloat($0) }, source: .cloud)
        cloudAt = Date()
        print("[coach] cloud cue: \(response.cue) [\(response.kind)] in \(String(format: "%.2f", seconds))s")
    }

    // MARK: - Ghost match (on-device, experimental)

    private func maybeMatchGhost(now: Date) {
        guard let ghostPrint, !matchInFlight, now.timeIntervalSince(lastMatch) > 0.5,
              let buffer = camera?.latestPixelBuffer() else { return }
        matchInFlight = true
        lastMatch = now
        Task.detached(priority: .utility) {
            var score: Double?
            if let live = Self.featurePrint(VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)) {
                var distance: Float = 0
                if (try? ghostPrint.computeDistance(&distance, to: live)) != nil {
                    // Rough mapping; calibrate on device (identical frames ~0, unrelated scenes ~1.2+).
                    score = Double(max(0, min(1, 1 - distance / 1.2)))
                }
            }
            let result = score
            await MainActor.run {
                self.matchInFlight = false
                if self.ghostPrint != nil { self.matchScore = result }
            }
        }
    }

    nonisolated private static func featurePrint(_ handler: VNImageRequestHandler) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        try? handler.perform([request])
        return request.results?.first
    }
}
