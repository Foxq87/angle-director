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

    @Published var status = ""
    @Published var cards: [Card] = []
    @Published var busy = false
    @Published var selectedID: UUID?
    @Published var ghostOpacity: Double = 0.4
    @Published var lastPhoto: UIImage?
    @Published var showGeneratePrompt = false
    @Published var flash = false

    /// Rendered the moment you tap Generate, without waiting for the planner: a low angle flatters almost
    /// any subject, and it saves the planner's ~5 s on the first card.
    static let heroTip = Tip(title: "Low hero angle", horizontalAngle: 0, verticalAngle: -25, zoom: 5)

    private var runID = UUID()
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
            status = await Self.save(photo) ? "Saved to Photos ✓" : "Photo taken (Photos access is off)"
        } catch {
            status = "Error: \(error.localizedDescription)"
        }
    }

    /// A real photo from the library (demo backup: a known-good scene).
    func usePicked(_ photo: UIImage) {
        offerGenerate(for: photo)
        status = "Photo loaded"
    }

    private func offerGenerate(for photo: UIImage) {
        lastPhoto = photo
        showGeneratePrompt = true
        promptTask?.cancel()
        promptTask = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { showGeneratePrompt = false }
        }
    }

    private static func save(_ photo: UIImage) async -> Bool {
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
    func generate() async {
        guard let photo = lastPhoto else { return }
        promptTask?.cancel()
        showGeneratePrompt = false
        let run = UUID()
        runID = run
        busy = true
        selectedID = nil
        cards = []
        defer { if runID == run { busy = false } }

        // 640 px (~0.31 MP): render time and cost grow with pixel count; plenty for cards and the ghost.
        guard let uri = photo.jpegDataURI(maxSide: 640) else {
            status = "Error: could not encode photo"
            return
        }
        let start = Date()
        let hero = Card(id: UUID(), tip: Self.heroTip)
        cards = [hero]
        status = "Rendering a low angle, planning 2 more…"
        async let heroDone: Void = render(hero, image: uri, run: run)

        do {
            let plan: DirectResponse = try await API.post(
                "api/direct", body: DirectRequest(image: uri, count: 2, taken: [Self.heroTip]))
            if runID == run {
                Spend.shared.add(plan.cost)
                let rest = plan.tips.prefix(2).map { Card(id: $0.id, tip: $0) }
                cards += rest
                status = "Rendering \(cards.count) angles…"
                let source = plan.imageUrl ?? uri // the server uploaded the photo once; reuse its URL
                await withTaskGroup(of: Void.self) { group in
                    for card in rest {
                        group.addTask { await self.render(card, image: source, run: run) }
                    }
                }
            }
        } catch {
            if runID == run { status = "Planner error: \(error.localizedDescription)" }
        }
        await heroDone
        if runID == run, !status.hasPrefix("Planner error") {
            status = String(format: "Ready in %.1fs · tap one to match it", Date().timeIntervalSince(start))
        }
    }

    private func render(_ card: Card, image: String, run: UUID) async {
        do {
            let preview: PreviewResponse = try await API.post("api/preview", body: PreviewRequest(image: image, tip: card.tip))
            Spend.shared.add(preview.cost)
            guard let urlString = preview.url else { throw APIError.message("No image returned") }
            let image = try await API.loadImage(urlString)
            update(card.id, run) { $0.image = image; $0.ms = preview.ms }
        } catch {
            update(card.id, run) { $0.failed = error.localizedDescription }
        }
    }

    private func update(_ id: UUID, _ run: UUID, _ change: (inout Card) -> Void) {
        guard runID == run, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        change(&cards[index])
    }

    // MARK: - Ghost

    func toggle(_ card: Card) {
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
        selectedID = nil
        cards = []
        status = ""
    }
}
