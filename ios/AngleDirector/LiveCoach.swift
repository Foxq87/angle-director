import SwiftUI
import UIKit
import Vision

/// One short, glanceable instruction.
struct Cue: Equatable {
    enum Kind: String { case level, tilt, height, zoom, position, distance, pose, ok }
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
        case .pose: return "figure.stand"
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
    /// What we're shooting: the user's choice, else the cloud model's read of the frame, else "person" when
    /// Vision sees people. Drives which rules apply here and which playbook the cloud model uses.
    @Published private(set) var shootType: ShootType?
    @Published private(set) var typeOverride: ShootType?
    private var cloudType: ShootType?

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
    /// The user's on/off switch for live suggestions. Off: no cues shown, no cloud calls (and no cost).
    var cuesEnabled = true {
        didSet {
            guard cuesEnabled != oldValue else { return }
            cloudCue = nil
            cloudStatus = cuesEnabled ? "cloud: on" : "cues off"
            if cuesEnabled { forceCloud = true }
        }
    }

    /// True while previews render: the fal account only runs 2 requests at once, so cloud cues step aside.
    var cloudPaused = false {
        didSet {
            guard cloudPaused != oldValue else { return }
            if cloudPaused {
                cloudStatus = "cloud: paused"
            } else {
                cloudStatus = "cloud: on"
                forceCloud = true // ask again right away instead of waiting for the scene to change
            }
        }
    }
    private var matcher: GhostMatcher?
    private var matchCue: Cue?
    private var matchBigMiss = false
    private var matchInFlight = false
    private var lastMatch = Date.distantPast

    /// nil = automatic.
    func setTypeOverride(_ type: ShootType?) {
        typeOverride = type
        cloudCue = nil
        forceCloud = true
        updateShootType()
    }

    private var deviceType: ShootType? {
        geometry.subjectKind == .person || geometry.subjectKind == .face ? .person : nil
    }

    private func updateShootType() {
        let next = typeOverride ?? cloudType ?? deviceType
        if next != shootType { shootType = next }
    }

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
        matcher = nil
        matchCue = nil
        guard let tip, let ghost else { return }
        Task.detached(priority: .userInitiated) {
            let built = GhostMatcher(tip: tip, ghost: ghost)
            await MainActor.run { if self.target == tip { self.matcher = built } }
        }
    }

    // MARK: - Loop

    private func tick() {
        let now = Date()
        if abs(motion.roll - roll) > 0.3 { roll = motion.roll } // level indicator: skip sub-pixel updates
        if motionAvailable != motion.available { motionAvailable = motion.available }
        updateShootType()
        updateDisplayed(with: candidate(now: now), now: now)
        maybeAskCloud(now: now)
        maybeMatchGhost(now: now)
    }

    /// Debounce: show each cue at least `minShow`; switch only when a new cue has persisted.
    private func updateDisplayed(with next: Cue, now: Date) {
        if next == cue {
            pending = nil
            // Refresh source/zoom without restarting the timer, but don't publish (and re-render) for nothing.
            if next.source != cue.source || next.zoom != cue.zoom || next.kind != cue.kind { cue = next }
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

        // 2) Matching the ghost: celebrate a match, and big misses (way too far, subject off to one side) first.
        if target != nil, let score = matchScore {
            if score >= matchThreshold { return Cue(text: "Matched! Take the shot", kind: .ok) }
            if matchBigMiss, let c = matchCue { return c }
        }

        // 2b) Target-aware camera pitch (low angle = look up a bit, high angle = look down).
        if motion.available, let target {
            let diff = GhostMatcher.wantedElevation(for: target) - motion.elevation
            if diff > 15 { return Cue(text: "Tilt up slightly", kind: .tilt) }
            if diff < -15 { return Cue(text: "Tilt down slightly", kind: .tilt) }
        }

        // 3) Creative cue from the cloud, while fresh.
        // A cloud cue stays valid for a few seconds, or longer while the scene has not changed.
        // While matching a ghost, the on-device matcher measures distance/position/tilt against the real target,
        // so it outranks the cloud for those; the cloud still wins for height, which the matcher can't see.
        let matcherSpeaks = target != nil && matchCue != nil
        if let cloud = cloudCue, cloud.kind != .ok, !matcherSpeaks || cloud.kind == .height {
            let age = now.timeIntervalSince(cloudAt)
            let unchanged = lastCloudSignature.map {
                SceneGeometry.difference($0, geometry.signature) <= sceneChangeThreshold
            } ?? false
            if age < cloudFreshFor || (unchanged && age < 15) { return cloud }
        }

        // 3b) Smaller ghost-matching fixes.
        if target != nil, let c = matchCue { return c }

        // 4) Mild tilt (or Vision's horizon when there is no motion data, e.g. Simulator).
        // Scenery needs a dead-level horizon; people and products forgive a little.
        if motion.available, upright, abs(motion.roll) > (shootType == .view ? 2 : 3.5) {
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
        let type = shootType ?? (isPerson ? .person : nil)

        // Scenery has no single subject to frame: leave composition to the horizon rule and the cloud model.
        if type == .view { return nil }

        if center.x < 0.12 { return Cue(text: "Pan left slightly", kind: .position) }
        if center.x > 0.88 { return Cue(text: "Pan right slightly", kind: .position) }

        if type == .product {
            if subject.area < 0.12 {
                let zoom = camera?.displayZoom ?? 1
                if zoom < 2, camera?.zoomPresets.contains(2) == true {
                    return Cue(text: "Switch to 2x", kind: .zoom, zoom: 2) // also compresses the background
                }
                return Cue(text: "Fill the frame", kind: .distance)
            }
            if subject.area > 0.85 { return Cue(text: "Step back a bit", kind: .distance) }
            return nil
        }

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
        guard cuesEnabled,
              !cloudPaused,
              !cloudInFlight,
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
        let context = LiveContext(
            typeHint: (typeOverride ?? deviceType ?? cloudType)?.rawValue,
            forced: typeOverride != nil,
            zoom: Double(camera?.displayZoom ?? 1),
            zooms: (camera?.zoomPresets ?? [1, 2]).map { Double($0) },
            lastCue: cloudCue?.text ?? (cue.kind == .ok ? nil : cue.text))

        Task.detached(priority: .utility) {
            guard let uri = FrameEncoder.jpegDataURI(buffer) else {
                await MainActor.run { self.cloudInFlight = false }
                return
            }
            let started = Date()
            do {
                let response: LiveResponse = try await API.post("api/live", body: LiveRequest(image: uri, target: target, context: context), timeout: 6)
                let seconds = Date().timeIntervalSince(started)
                await MainActor.run { self.receiveCloud(response, seconds: seconds) }
            } catch {
                await MainActor.run {
                    self.cloudInFlight = false
                    self.cloudBackoffUntil = Date().addingTimeInterval(5)
                    self.lastCloudSignature = nil // retry after the back-off even if the scene is unchanged
                    self.cloudStatus = "cloud: offline"
                }
            }
        }
    }

    private func receiveCloud(_ response: LiveResponse, seconds: TimeInterval) {
        cloudInFlight = false
        guard response.skipped != true, let text = response.cue else {
            cloudStatus = "cloud: busy"
            lastCloudSignature = nil // ask again next interval
            return
        }
        Spend.shared.add(response.cost)
        cloudStatus = String(format: "cloud: %.1fs", seconds)
        if let type = response.type.flatMap(ShootType.init(rawValue:)) {
            cloudType = type
            updateShootType()
        }
        let kind = Cue.Kind(rawValue: response.kind ?? "ok") ?? .ok
        cloudCue = Cue(text: text, kind: kind, zoom: response.zoom.map { CGFloat($0) }, source: .cloud)
        cloudAt = Date()
        print("[coach] cloud cue: \(text) [\(kind.rawValue)] in \(String(format: "%.2f", seconds))s")
    }

    // MARK: - Ghost match (on-device, ~4 Hz; see GhostMatcher)

    private let matchThreshold = 0.75
    private var loggedMatch: Double?

    private func maybeMatchGhost(now: Date) {
        guard let matcher, !matchInFlight, now.timeIntervalSince(lastMatch) > 0.25,
              let buffer = camera?.latestPixelBuffer() else { return }
        matchInFlight = true
        lastMatch = now
        let subject = geometry.subjectKind == .none ? nil : geometry.subject
        let elevation: Double? = motion.available ? motion.elevation : nil
        Task.detached(priority: .utility) {
            let result = matcher.evaluate(buffer: buffer, liveSubject: subject, elevation: elevation)
            await MainActor.run {
                self.matchInFlight = false
                guard self.matcher === matcher else { return } // target changed meanwhile
                // Smooth so the % and the "Matched!" cue don't flicker with hand shake.
                let previous = self.matchScore ?? result.score
                let smoothed = previous * 0.6 + result.score * 0.4
                if abs(smoothed - (self.loggedMatch ?? -1)) >= 0.05 {
                    self.loggedMatch = smoothed
                    print(String(format: "[match] %.0f%% (raw %.0f%%) cue: %@", smoothed * 100, result.score * 100, result.cue?.text ?? "-"))
                }
                self.matchScore = smoothed
                self.matchCue = result.cue
                self.matchBigMiss = result.bigMiss
            }
        }
    }
}
