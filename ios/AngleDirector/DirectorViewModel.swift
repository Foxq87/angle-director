import Photos
import SwiftUI
import UIKit

/// Shutter -> saved photo -> "Generate better angles" -> a low hero angle starts rendering at once while the
/// VLM plans 2 more -> those 2 render -> tap one -> ghost.
@MainActor
final class DirectorViewModel: ObservableObject {
    struct Card: Identifiable {
        let id: UUID
        let tip: Tip
        var image: UIImage?
        var ms: Double?
        var failed: String?
    }

    /// The same person in a suggested pose: a demo to show the subject.
    struct PoseCard: Identifiable {
        let id: UUID
        let pose: Pose
        var image: UIImage?
        var ms: Double?
        var failed: String?
        var started = false
    }

    enum Tab: String, CaseIterable { case angles = "Angles", poses = "Poses" }

    @Published var status = ""
    @Published var cards: [Card] = []
    @Published var poses: [PoseCard] = []
    @Published var tab: Tab = .angles
    @Published var cardsCollapsed = false // previews can be tucked away while they render
    @Published var posesBusy = false
    @Published var poseDemo: PoseCard?   // full-screen pose to show the subject
    @Published var planType: ShootType?
    @Published var viewerOpen = false     // full-screen view of the last photo (thumbnail tap)
    @Published var stories: [StoryClip] = []
    @Published var storyBusy = false
    @Published var storyStatus = ""
    @Published var storyPlayer: StoryClip?
    @Published var showStoryPrompt = false // "Make a 5 s story" after a shot in Video mode
    @Published var storiesCollapsed = false // the stories tray on the camera screen can be tucked away
    @Published var storyPoster: UIImage?    // 9:16 frame of the story being rendered (its placeholder card)
    @Published private(set) var photoID = UUID()          // changes with every new photo
    @Published private(set) var generatedFor: UUID?       // the photo the current previews belong to
    private var recentTitles: [String] = []               // sent as "avoid" so repeated generates differ
    private var heroRotation = 0

    /// Previews exist for the photo on screen (or are being made for it).
    var hasPreviewsForPhoto: Bool { generatedFor == photoID && !cards.isEmpty }
    @Published var busy = false
    @Published var selectedID: UUID?
    @Published var ghostOpacity: Double = 0.4
    @Published var lastPhoto: UIImage?
    @Published var showGeneratePrompt = false
    @Published var flash = false

    /// Rendered the moment you tap Generate, without waiting for the planner (saves its ~5 s on the first
    /// card). Picked per shoot type: low flatters people, a raised 3/4 view shows products, a wider and slightly
    /// lower view gives scenery foreground depth.
    /// Strong moves only (weak ones render as copies of the photo); alternates between two per type.
    static func heroTip(for type: ShootType?, rotation: Int = 0) -> Tip {
        let options: [Tip]
        switch type {
        case .product:
            options = [Tip(title: "Raised 3/4 view", horizontalAngle: 45, verticalAngle: 30, zoom: 6.5),
                       Tip(title: "Top-down flat lay", horizontalAngle: 0, verticalAngle: 80, zoom: 6)]
        case .view:
            options = [Tip(title: "Wide, low horizon", horizontalAngle: 0, verticalAngle: -10, zoom: 2.5),
                       Tip(title: "High overview", horizontalAngle: 0, verticalAngle: 40, zoom: 3)]
        default:
            options = [Tip(title: "Low hero angle", horizontalAngle: 0, verticalAngle: -25, zoom: 5),
                       Tip(title: "Side profile close-up", horizontalAngle: 90, verticalAngle: 0, zoom: 7.5)]
        }
        return options[rotation % options.count]
    }

    private var runID = UUID()
    private var sourceImage: String? // the photo as the server knows it (uploaded URL), reused for poses
    private var promptTask: Task<Void, Never>?

    var selectedCard: Card? { cards.first { $0.id == selectedID } }
    var ghostImage: UIImage? { selectedCard?.image }

    // MARK: - Shutter

    /// Takes the real photo, saves it, and offers to generate better angles from it.
    func shoot(camera: CameraManager) async {
        flash = true
        Task { try? await Task.sleep(for: .milliseconds(120)); flash = false }
        do {
            let photo = try await camera.capture()
            offerGenerate(for: photo)
            status = await Self.save(photo) ? "Saved · tap the photo to see it" : "Photo taken (Photos access is off)"
        } catch {
            status = "Error: \(error.localizedDescription)"
        }
    }

    /// A real photo from the library (demo backup: a known-good scene).
    func usePicked(_ photo: UIImage) {
        offerGenerate(for: photo)
        status = "Photo loaded"
        viewerOpen = true
    }

    private func offerGenerate(for photo: UIImage) {
        lastPhoto = photo
        photoID = UUID()
        storyStatus = ""
    }

    /// Saves to the photo gallery (only for your own shots, or when you tap Save on a preview).
    static func save(_ photo: UIImage) async -> Bool {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: photo)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Generate better angles

    /// Starts the hero preview at once; meanwhile the director plans 2 more angles for THE captured photo,
    /// which render as soon as they arrive. The server keeps all of them inside the account's fal slots.
    /// `type` picks the instant first card; it's sent to the planner only when the user set it (`forced`).
    /// In auto mode the planner decides from the full photo, including whether to offer poses.
    func generate(type: ShootType?, forced: Bool, collapsed: Bool = false) async {
        guard let photo = lastPhoto, generatedFor != photoID || cards.isEmpty else { return }
        generatedFor = photoID
        let item = photoID // library entry for this photo; results land there even after a newer photo
        LibraryStore.shared.begin(id: item, photo: photo, type: type)
        promptTask?.cancel()
        showGeneratePrompt = false
        let run = UUID()
        runID = run
        busy = true
        selectedID = nil
        cards = []
        poses = []
        tab = .angles
        cardsCollapsed = collapsed
        planType = type
        sourceImage = nil
        defer { if runID == run { busy = false } }

        // 640 px (~0.31 MP): render time and cost grow with pixel count; plenty for cards and the ghost.
        guard let uri = photo.jpegDataURI(maxSide: 640) else {
            status = "Error: could not encode photo"
            return
        }
        let start = Date()
        let heroTip = Self.heroTip(for: type, rotation: heroRotation)
        heroRotation += 1
        let hero = Card(id: UUID(), tip: heroTip)
        cards = [hero]
        sourceImage = uri
        status = "Rendering “\(heroTip.title)”, planning 2 more…"
        async let heroDone: Void = render(hero, image: uri, run: run, item: item)

        do {
            let plan: DirectResponse = try await API.post(
                "api/direct", body: DirectRequest(image: uri, count: 2, taken: [heroTip], type: forced ? type?.rawValue : nil,
                                            avoid: recentTitles), timeout: Self.callTimeout)
            if runID == run {
                Spend.shared.add(plan.cost)
                planType = plan.type.flatMap(ShootType.init(rawValue:)) ?? type
                LibraryStore.shared.setType(planType, for: item)
                sourceImage = plan.imageUrl ?? uri
                // Pose ideas (people only) appear as a tab; their images render when the tab is opened.
                poses = (plan.poses ?? []).map { PoseCard(id: $0.id, pose: $0) }
                let rest = plan.tips.prefix(2).map { Card(id: $0.id, tip: $0) }
                recentTitles = Array(([heroTip.title] + rest.map(\.tip.title) + recentTitles).prefix(8))
                cards += rest
                status = "Rendering \(cards.count) angles…"
                let source = plan.imageUrl ?? uri // the server uploaded the photo once; reuse its URL
                await withTaskGroup(of: Void.self) { group in
                    for card in rest {
                        group.addTask { await self.render(card, image: source, run: run, item: item) }
                    }
                }
            }
        } catch {
            if runID == run { status = "Planner error: \(error.localizedDescription)" }
        }
        await heroDone
        if runID == run, !status.hasPrefix("Planner error") {
            let posesHint = poses.isEmpty ? "" : " · see Poses"
            status = String(format: "Ready in %.1fs · tap one to match it", Date().timeIntervalSince(start)) + posesHint
        }
    }

    /// The server gives up after 60 s; the app waits a little longer so it gets the server's answer.
    static let callTimeout: TimeInterval = 65

    private func render(_ card: Card, image: String, run: UUID, item: UUID) async {
        do {
            let preview: PreviewResponse = try await API.post("api/preview", body: PreviewRequest(image: image, tip: card.tip),
                                                              timeout: Self.callTimeout)
            Spend.shared.add(preview.cost)
            guard let urlString = preview.url else { throw APIError.message("No image returned") }
            let image = try await API.loadImage(urlString)
            LibraryStore.shared.add(to: item, previewID: card.id, title: card.tip.title, image: image, tip: card.tip, ms: preview.ms)
            update(card.id, run) { $0.image = image; $0.ms = preview.ms; $0.failed = nil }
        } catch {
            update(card.id, run) { $0.failed = Self.describe(error) }
        }
    }

    private static func describe(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("timed out") { return "Timed out" }
        return text
    }

    /// Renders a failed or timed-out angle again (tap the card).
    func retry(_ card: Card) {
        guard card.failed != nil, let source = sourceImage, let item = generatedFor else { return }
        let run = runID
        update(card.id, run) { $0.failed = nil; $0.image = nil; $0.ms = nil }
        Task { await render(card, image: source, run: run, item: item) }
    }

    private func update(_ id: UUID, _ run: UUID, _ change: (inout Card) -> Void) {
        guard runID == run, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        change(&cards[index])
    }

    // MARK: - Poses

    /// Opens the Poses tab and renders any pose demos not started yet (only when asked: they cost a render each).
    func showPoses() async {
        tab = .poses
        cardsCollapsed = false
        guard let source = sourceImage, let item = generatedFor else { return }
        let todo = poses.filter { !$0.started }
        guard !todo.isEmpty else { return }
        let run = runID
        for card in todo { updatePose(card.id, run) { $0.started = true } }
        posesBusy = true
        defer { if runID == run { posesBusy = false } }
        await withTaskGroup(of: Void.self) { group in
            for card in todo {
                group.addTask { await self.renderPose(card, image: source, run: run, item: item) }
            }
        }
    }

    private func renderPose(_ card: PoseCard, image: String, run: UUID, item: UUID) async {
        do {
            let result: PreviewResponse = try await API.post("api/pose", body: PoseRequest(image: image, pose: card.pose),
                                                             timeout: Self.callTimeout)
            Spend.shared.add(result.cost)
            guard let urlString = result.url else { throw APIError.message("No image returned") }
            let image = try await API.loadImage(urlString)
            LibraryStore.shared.add(to: item, previewID: card.id, title: card.pose.title, image: image,
                                    posePrompt: card.pose.prompt, ms: result.ms)
            updatePose(card.id, run) { $0.image = image; $0.ms = result.ms; $0.failed = nil }
        } catch {
            updatePose(card.id, run) { $0.failed = Self.describe(error) }
        }
    }

    private func updatePose(_ id: UUID, _ run: UUID, _ change: (inout PoseCard) -> Void) {
        guard runID == run, let index = poses.firstIndex(where: { $0.id == id }) else { return }
        change(&poses[index])
    }

    func openPose(_ card: PoseCard) {
        if card.failed != nil { retryPose(card); return }
        guard card.image != nil else { return }
        poseDemo = card
    }

    private func retryPose(_ card: PoseCard) {
        guard let source = sourceImage, let item = generatedFor else { return }
        let run = runID
        updatePose(card.id, run) { $0.failed = nil; $0.image = nil; $0.ms = nil }
        Task { await renderPose(card, image: source, run: run, item: item) }
    }

    // MARK: - Stories (Video mode)

    var storiesForPhoto: [StoryClip] { stories.filter { $0.photoID == photoID } }

    /// 9:16 crop of the photo → the server picks the camera move → H3 Max renders 5 s → saved to the library
    /// and opened in the player, ready to share.
    func makeStory(type: ShootType?, forced: Bool) async {
        guard let photo = lastPhoto, !storyBusy else { return }
        showStoryPrompt = false
        storyBusy = true
        storiesCollapsed = false
        defer { storyBusy = false; storyPoster = nil }
        let item = photoID
        LibraryStore.shared.begin(id: item, photo: photo, type: type)
        storyStatus = "Framing for 9:16…"
        let frame = await Task.detached(priority: .userInitiated) { StoryFrame.make(from: photo) }.value
        storyPoster = frame
        guard let uri = frame.jpegDataURI(maxSide: 1280, quality: 0.85) else {
            storyStatus = "Could not prepare the photo"
            return
        }
        do {
            storyStatus = "Choosing the camera move…"
            let plan: StoryPlan = try await API.post(
                "api/story/plan", body: StoryPlanRequest(image: uri, type: forced ? type?.rawValue : nil), timeout: Self.callTimeout)
            Spend.shared.add(plan.cost)
            storyStatus = "Rendering “\(plan.title)” · 5 s…"
            let result: StoryRenderResponse = try await API.post(
                "api/story/render", body: StoryRenderRequest(image: plan.imageUrl ?? uri, prompt: plan.prompt), timeout: 160)
            Spend.shared.add(result.cost)
            var temp: URL?
            if let s = result.url, let url = URL(string: s) {
                storyStatus = "Downloading…"
                temp = try await URLSession.shared.download(from: url).0
            }
            let id = UUID()
            let video = LibraryStore.shared.addStory(to: item, storyID: id, title: plan.title, move: plan.move,
                                                     poster: frame, videoAt: temp)
            let clip = StoryClip(id: id, photoID: item, title: plan.title, move: plan.move, poster: frame, videoURL: video)
            stories.append(clip)
            storyStatus = ""
            // It waits in the tray on the camera screen (no full-screen pop-up while you're shooting).
            storiesCollapsed = false
            status = "Story ready · tap it to play and share"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            storyStatus = "Story failed: \(Self.describe(error)) · tap to try again"
            showStoryPrompt = photoID == item
        }
    }

    // MARK: - Library

    /// Reopens a past generation as the current photo: compare, match its angles, show its poses.
    func restore(_ entry: LibraryEntry) {
        let store = LibraryStore.shared
        guard let photo = store.image(entry.photoFile) else { return }
        runID = UUID()
        busy = false
        posesBusy = false
        selectedID = nil
        lastPhoto = photo
        photoID = entry.id
        generatedFor = entry.id
        sourceImage = photo.jpegDataURI(maxSide: 640) // lets you retry or add poses later
        planType = entry.type.flatMap(ShootType.init(rawValue:))
        cards = entry.previews.filter { !$0.isPose && !$0.story }.map {
            Card(id: $0.id, tip: $0.tip ?? Tip(title: $0.title, horizontalAngle: 0, verticalAngle: 0, zoom: 5),
                 image: store.image($0.file), ms: $0.ms)
        }
        stories = entry.previews.filter(\.story).map {
            StoryClip(id: $0.id, photoID: entry.id, title: $0.title, move: $0.move ?? "", poster: store.image($0.file) ?? photo,
                      videoURL: $0.videoFile.map { store.url($0) })
        }
        poses = entry.previews.filter(\.isPose).map {
            PoseCard(id: $0.id, pose: Pose(title: $0.title, prompt: $0.posePrompt ?? ""), image: store.image($0.file),
                     ms: $0.ms, started: true)
        }
        tab = .angles
        cardsCollapsed = true
        status = "Opened from your library"
    }

    var readyCount: Int { cards.filter { $0.image != nil }.count + poses.filter { $0.image != nil }.count }
    var totalCount: Int { cards.count + poses.filter(\.started).count }

    // MARK: - Ghost

    func toggle(_ card: Card) {
        if card.failed != nil { retry(card); return }
        guard card.image != nil else { return }
        if selectedID == card.id {
            selectedID = nil
            status = ""
        } else {
            selectedID = card.id
            status = "Match the ghost, then shoot"
        }
    }

    func clear() {
        runID = UUID()
        busy = false
        posesBusy = false
        selectedID = nil
        cards = []
        poses = []
        tab = .angles
        cardsCollapsed = false
        generatedFor = nil
        status = ""
    }
}
