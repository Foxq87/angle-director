import AVFoundation
import Photos
import SwiftUI
import UIKit
import Vision

// MARK: - Server contract

struct StoryPlanRequest: Encodable { let image: String; let type: String? }
struct StoryPlan: Decodable {
    let type: String?
    let move: String
    let title: String
    let prompt: String
    let imageUrl: String?
    let ms: Double?
    let cost: Double?
}
struct StoryRenderRequest: Encodable { let image: String; let prompt: String }
struct StoryRenderResponse: Decodable {
    let url: String?
    let ms: Double?
    let cost: Double?
    let mock: Bool?
}

/// A finished 5 s story clip (or, in mock mode, its first frame only).
struct StoryClip: Identifiable {
    let id: UUID
    let photoID: UUID
    let title: String
    let move: String
    let poster: UIImage
    let videoURL: URL?

    var moveLabel: String {
        switch move {
        case "pan-left": "Pan left"
        case "pan-right": "Pan right"
        case "tilt-up": "Tilt up"
        case "tilt-down": "Tilt down"
        case "push-in": "Push in"
        case "pull-out": "Pull back"
        case "orbit-left", "orbit-right": "Orbit"
        case "fly-forward": "Fly-in"
        case "crane-up": "Crane up"
        case "reveal": "Reveal"
        default: move
        }
    }
}

// MARK: - 9:16 framing

enum StoryFrame {
    /// Instagram stories are 9:16. The video model keeps the input's shape, so the photo is cropped to 9:16 around
    /// its subject (the person or the main object Vision finds), then scaled to 720×1280.
    static func make(from photo: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let upright = UIGraphicsImageRenderer(size: photo.size, format: format).image { _ in photo.draw(at: .zero) }
        guard let cg = upright.cgImage else { return photo }
        let width = CGFloat(cg.width), height = CGFloat(cg.height)
        let subject = FrameAnalyzer.subject(in: VNImageRequestHandler(cgImage: cg, orientation: .up))
        let target: CGFloat = 9.0 / 16.0
        let crop: CGRect
        if width / height > target {
            let w = height * target
            let cx = (subject?.midX ?? 0.5) * width
            crop = CGRect(x: min(max(cx - w / 2, 0), width - w), y: 0, width: w, height: height)
        } else {
            let h = width / target
            let cy = (subject?.midY ?? 0.5) * height
            crop = CGRect(x: 0, y: min(max(cy - h / 2, 0), height - h), width: width, height: h)
        }
        guard let cut = cg.cropping(to: crop.integral) else { return upright }
        let size = CGSize(width: 720, height: 1280)
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: cut).draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: - Player

/// Full-screen looping story with Share (Instagram is in the share sheet) and Save to Photos.
struct StoryPlayerView: View {
    let clip: StoryClip
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).glassCircle()
                }
                .buttonStyle(.plain)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(clip.title).font(.headline)
                    Text("5 s · 9:16 · \(clip.moveLabel)").font(.caption).foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.horizontal, 16)

            Group {
                if let url = clip.videoURL {
                    LoopingPlayer(url: url)
                } else {
                    // Mock mode: no video from the server; a slow zoom on the first frame stands in for it.
                    KenBurns(image: clip.poster)
                }
            }
            .aspectRatio(9.0 / 16.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 16)

            HStack(spacing: 12) {
                if let url = clip.videoURL {
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up").font(.headline)
                            .padding(.horizontal, 22).frame(height: 48)
                            .background(ContentView.accent, in: Capsule()).foregroundStyle(.black)
                    }
                    Button {
                        Task { saved = await Self.saveVideo(url) }
                    } label: {
                        Label(saved ? "Saved" : "Save", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                            .font(.headline).padding(.horizontal, 18).frame(height: 48).glassCapsule()
                    }
                    .buttonStyle(.plain)
                    .disabled(saved)
                } else {
                    Text("Mock mode: real clips come from the live server").font(.caption).foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.bottom, 12)
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
    }

    static func saveVideo(_ url: URL) async -> Bool {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            return true
        } catch {
            return false
        }
    }
}

/// A muted, looping, control-less video (it's a preview of the story, not a movie player).
private struct LoopingPlayer: UIViewRepresentable {
    let url: URL

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var looper: AVPlayerLooper?
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        let player = AVQueuePlayer()
        view.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspectFill
        player.isMuted = true
        player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerView, coordinator: ()) {
        uiView.playerLayer.player?.pause()
    }
}

private struct KenBurns: View {
    let image: UIImage
    @State private var zoomed = false
    var body: some View {
        Image(uiImage: image).resizable().scaledToFill()
            .scaleEffect(zoomed ? 1.15 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 5).repeatForever(autoreverses: true)) { zoomed = true } }
            .clipped()
    }
}
