import SwiftUI
import UIKit

/// One photo you generated for, with every preview and pose that came back for it.
struct LibraryEntry: Codable, Identifiable {
    struct Preview: Codable, Identifiable {
        let id: UUID
        let title: String
        let isPose: Bool
        let file: String
        var tip: Tip?           // angles: the camera move, so the ghost can be matched again
        var posePrompt: String? // poses: what to tell the subject
        var ms: Double?
        var videoFile: String?  // stories: the 5 s clip (poster image is `file`)
        var move: String?       // stories: the camera move
        var isStory: Bool? = nil

        var story: Bool { isStory == true }
    }

    let id: UUID // the photo's id in the view model
    let date: Date
    var type: String?
    let photoFile: String
    var previews: [Preview]
}

/// Past generations, kept inside the app (Application Support), never in the photo gallery.
/// Results that arrive after you took a new photo still land here, so nothing you paid for is lost.
@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published private(set) var entries: [LibraryEntry] = [] // newest first

    private let root: URL
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Library", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([LibraryEntry].self, from: data) {
            entries = saved
        }
    }

    private var indexURL: URL { root.appendingPathComponent("index.json") }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// Called when a generation starts for a photo (once per photo).
    func begin(id: UUID, photo: UIImage, type: ShootType?) {
        guard !entries.contains(where: { $0.id == id }) else { return }
        let file = "\(id.uuidString)-photo.jpg"
        write(photo, to: file, maxSide: 1600)
        entries.insert(LibraryEntry(id: id, date: Date(), type: type?.rawValue, photoFile: file, previews: []), at: 0)
        persist()
    }

    func setType(_ type: ShootType?, for id: UUID) {
        guard let type, let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].type = type.rawValue
        persist()
    }

    /// Adds a finished preview or pose to its photo's entry.
    func add(to id: UUID, previewID: UUID, title: String, image: UIImage, tip: Tip? = nil,
             posePrompt: String? = nil, ms: Double?) {
        guard let i = entries.firstIndex(where: { $0.id == id }),
              !entries[i].previews.contains(where: { $0.id == previewID }) else { return }
        let file = "\(id.uuidString)-\(previewID.uuidString).jpg"
        write(image, to: file, maxSide: 1200)
        entries[i].previews.append(.init(id: previewID, title: title, isPose: posePrompt != nil, file: file,
                                         tip: tip, posePrompt: posePrompt, ms: ms))
        persist()
    }

    /// Adds a story: its 9:16 first frame, and the downloaded clip (moved into the library) when there is one.
    @discardableResult
    func addStory(to id: UUID, storyID: UUID, title: String, move: String, poster: UIImage, videoAt temp: URL?) -> URL? {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let base = "\(id.uuidString)-\(storyID.uuidString)"
        write(poster, to: base + ".jpg", maxSide: 1280)
        var videoFile: String?
        if let temp {
            let dest = root.appendingPathComponent(base + ".mp4")
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.moveItem(at: temp, to: dest)) != nil { videoFile = base + ".mp4" }
        }
        entries[i].previews.append(.init(id: storyID, title: title, isPose: false, file: base + ".jpg", tip: nil, posePrompt: nil,
                                         ms: nil, videoFile: videoFile, move: move, isStory: true))
        persist()
        return videoFile.map { root.appendingPathComponent($0) }
    }

    func url(_ file: String) -> URL { root.appendingPathComponent(file) }

    func delete(_ id: UUID) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries.remove(at: i)
        for file in [entry.photoFile] + entry.previews.map(\.file) + entry.previews.compactMap(\.videoFile) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(file))
            cache.removeObject(forKey: file as NSString)
        }
        persist()
    }

    func image(_ file: String) -> UIImage? {
        if let cached = cache.object(forKey: file as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: root.appendingPathComponent(file).path) else { return nil }
        cache.setObject(image, forKey: file as NSString)
        return image
    }

    private func write(_ image: UIImage, to file: String, maxSide: CGFloat) {
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        cache.setObject(resized, forKey: file as NSString)
        try? resized.jpegData(compressionQuality: 0.85)?.write(to: root.appendingPathComponent(file), options: .atomic)
    }
}

/// Grid of past generations. Tap one to reopen it (compare, match the angle, show a pose).
struct LibraryView: View {
    @ObservedObject var store = LibraryStore.shared
    let onOpen: (LibraryEntry) -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    var body: some View {
        NavigationStack {
            Group {
                if store.entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "square.grid.2x2").font(.largeTitle).foregroundStyle(.secondary)
                        Text("Your generations will appear here.").foregroundStyle(.secondary)
                        Text("They stay in the app, not in your photo gallery.").font(.caption).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(store.entries) { entry in
                                Button {
                                    onOpen(entry)
                                    dismiss()
                                } label: {
                                    LibraryTile(entry: entry, store: store)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) { store.delete(entry.id) } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct LibraryTile: View {
    let entry: LibraryEntry
    let store: LibraryStore

    static func summary(angles: Int, poses: Int, stories: Int) -> String {
        var parts: [String] = []
        if angles > 0 { parts.append("\(angles) angle\(angles == 1 ? "" : "s")") }
        if poses > 0 { parts.append("\(poses) pose\(poses == 1 ? "" : "s")") }
        if stories > 0 { parts.append("\(stories) stor\(stories == 1 ? "y" : "ies")") }
        return parts.isEmpty ? "no previews" : parts.joined(separator: " · ")
    }

    var body: some View {
        let angles = entry.previews.filter { !$0.isPose && !$0.story }.count
        let poses = entry.previews.filter(\.isPose).count
        let stories = entry.previews.filter(\.story).count
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let photo = store.image(entry.photoFile) {
                        Image(uiImage: photo).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.08)
                    }
                }
                .frame(height: 200)
                .frame(maxWidth: .infinity)
                .clipped()
                // A peek at up to two previews, so you recognise the shoot.
                HStack(spacing: 4) {
                    ForEach(entry.previews.prefix(2)) { p in
                        if let img = store.image(p.file) {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 38, height: 50).clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.8), lineWidth: 1))
                        }
                    }
                }
                .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 6) {
                if let type = entry.type.flatMap(ShootType.init(rawValue:)) {
                    Image(systemName: type.icon).font(.caption2)
                }
                Text(entry.date, format: .dateTime.hour().minute()).font(.caption.bold())
                Spacer()
                Text(Self.summary(angles: angles, poses: poses, stories: stories))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
