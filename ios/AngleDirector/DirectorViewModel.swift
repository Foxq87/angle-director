import SwiftUI
import UIKit

/// Shutter -> saved photo -> "Generate better angles" -> VLM plans 3 angles -> 3 previews in parallel -> ghost.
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
            UIImageWriteToSavedPhotosAlbum(photo, nil, nil, nil)
            lastPhoto = photo
            status = "Saved to Photos ✓"
            showGeneratePrompt = true
            promptTask?.cancel()
            promptTask = Task {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { showGeneratePrompt = false }
            }
        } catch {
            status = "Error: \(error.localizedDescription)"
        }
    }

    // MARK: - Generate better angles

    /// Sends THE captured photo to the director, then renders the 3 previews in parallel.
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

        do {
            guard let uri = photo.jpegDataURI(maxSide: 1024) else { throw APIError.message("Could not encode photo") }
            status = "Finding better angles…"
            let start = Date()
            let plan: DirectResponse = try await API.post("api/direct", body: DirectRequest(image: uri))
            guard runID == run else { return }
            Spend.shared.add(plan.cost)

            cards = plan.tips.map { Card(id: $0.id, tip: $0) }
            status = "Rendering \(cards.count) angles…"
            let source = plan.imageUrl ?? uri // server uploads once and hands back a URL

            let pending = cards
            await withTaskGroup(of: Void.self) { group in
                for card in pending {
                    group.addTask { await self.render(card, image: source, run: run) }
                }
            }
            if runID == run {
                status = String(format: "Ready in %.1fs · tap one to match it", Date().timeIntervalSince(start))
            }
        } catch {
            if runID == run { status = "Error: \(error.localizedDescription)" }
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
