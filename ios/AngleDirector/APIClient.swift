import CoreImage
import ImageIO
import UIKit

/// Talks to the Angle Director Node server, which holds the fal key. The app never sees the key.
enum API {
    /// One id per app launch, so the server can keep a running cost per demo session.
    static let sessionID = UUID().uuidString

    /// Servers to try, in order: the gear-button override, the Mac's server baked in at build time
    /// (tunnel or LAN), then the always-on cloud server. ServerStatus picks the first one that answers.
    static var candidates: [URL] {
        let saved = UserDefaults.standard.string(forKey: "serverURL")
        let local = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String
        let cloud = Bundle.main.object(forInfoDictionaryKey: "API_CLOUD_URL") as? String
        var seen = Set<String>()
        return [saved, local, cloud].compactMap { raw -> URL? in
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), raw.hasPrefix("http"),
                  !raw.contains("$("), seen.insert(raw).inserted else { return nil }
            return URL(string: raw)
        }
    }

    /// The server that answered the last health check (set by ServerStatus).
    nonisolated(unsafe) static var activeURL: URL?

    static var baseURL: URL {
        activeURL ?? candidates.first ?? URL(string: "http://localhost:3000")!
    }

    /// Shared secret the server checks (x-app-token), so a public server URL can't spend our fal credits.
    static let appToken = (Bundle.main.object(forInfoDictionaryKey: "APP_TOKEN") as? String) ?? ""

    static func post<T: Decodable>(_ path: String, body: some Encodable, timeout: TimeInterval = 120) async throws -> T {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(sessionID, forHTTPHeaderField: "x-session-id")
        if !appToken.isEmpty { request.setValue(appToken, forHTTPHeaderField: "x-app-token") }
        request.timeoutInterval = timeout

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        request.httpBody = try encoder.encode(body)

        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError {
            // Server unreachable: re-run the health check now so we fail over instead of waiting 20 s.
            Task { @MainActor in ServerStatus.shared.checkSoon() }
            throw error
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let message = (try? JSONDecoder().decode(ServerError.self, from: data))?.error
            throw APIError.message(message ?? "Server error \(http.statusCode)")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    /// Loads an image from an https URL or a data: URI (mock mode echoes data URIs back).
    static func loadImage(_ string: String) async throws -> UIImage {
        let data: Data
        if string.hasPrefix("data:"), let comma = string.firstIndex(of: ",") {
            guard let decoded = Data(base64Encoded: String(string[string.index(after: comma)...])) else {
                throw APIError.message("Bad image data")
            }
            data = decoded
        } else {
            guard let url = URL(string: string) else { throw APIError.message("Bad image URL") }
            data = try await URLSession.shared.data(from: url).0
        }
        guard let image = UIImage(data: data) else { throw APIError.message("Could not decode image") }
        return image
    }
}

enum APIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

/// Running spend for this app session, shown in the header during the demo.
@MainActor
final class Spend: ObservableObject {
    static let shared = Spend()
    @Published private(set) var dollars: Double = 0
    @Published private(set) var calls = 0

    func add(_ cost: Double?) {
        calls += 1
        dollars += cost ?? 0
    }
}

// MARK: - Models (same JSON contract as server.js)

/// One suggested viewpoint. The angles map 1:1 to fal's multiple-angles model.
struct Tip: Codable, Identifiable, Equatable {
    var id = UUID()
    let title: String
    let horizontalAngle: Double
    let verticalAngle: Double
    let zoom: Double

    enum CodingKeys: String, CodingKey {
        case title, horizontalAngle, verticalAngle, zoom
    }
}

/// What kind of photo this is: the coach and the planner give different advice for each.
enum ShootType: String, Codable, CaseIterable, Identifiable {
    case person, product, view
    var id: String { rawValue }
    var label: String {
        switch self { case .person: "Portrait"; case .product: "Product"; case .view: "Scenery" }
    }
    var icon: String {
        switch self { case .person: "person.fill"; case .product: "cube.fill"; case .view: "mountain.2.fill" }
    }
}

/// A pose idea for the person in the photo; the server renders the same person doing it.
struct Pose: Codable, Identifiable, Equatable {
    var id = UUID()
    let title: String
    let prompt: String
    enum CodingKeys: String, CodingKey { case title, prompt }
}

struct DirectRequest: Encodable {
    let image: String
    var count = 3
    var taken: [Tip] = [] // angles already rendering, so the planner picks different ones
    var type: String?     // shoot type from the user or the live coach
    var avoid: [String] = [] // titles suggested recently, so repeated generates bring fresh ideas
}
struct DirectResponse: Decodable {
    let type: String?
    let poses: [Pose]?
    let tips: [Tip]
    let imageUrl: String?
    let ms: Double?
    let cost: Double?
}

struct PreviewRequest: Encodable { let image: String; let tip: Tip }
struct PoseRequest: Encodable { let image: String; let pose: Pose }
struct PreviewResponse: Decodable {
    let url: String?
    let ms: Double?
    let cost: Double?
}

/// What the live model should know besides the frame, so it doesn't repeat itself or suggest the zoom in use.
struct LiveContext: Encodable {
    let typeHint: String?
    let forced: Bool
    let zoom: Double
    let zooms: [Double]
    let lastCue: String?
}

struct LiveRequest: Encodable { let image: String; let target: Tip?; let context: LiveContext }
struct LiveResponse: Decodable {
    let type: String?
    let cue: String?
    let kind: String?
    let skipped: Bool? // server gave the fal slots to previews; keep showing on-device cues
    let zoom: Double?
    let ms: Double?
    let cost: Double?
}

struct ServerError: Decodable { let error: String }

// MARK: - Image helpers

extension UIImage {
    /// Downscales to maxSide and returns a JPEG data URI, small enough to upload fast.
    func jpegDataURI(maxSide: CGFloat = 768, quality: CGFloat = 0.82) -> String? {
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
        guard let data = resized.jpegData(compressionQuality: quality) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }
}

enum FrameEncoder {
    private static let context = CIContext()

    /// A camera frame -> small JPEG data URI for the live cue model (~384 px, ~20 KB).
    static func jpegDataURI(_ buffer: CVPixelBuffer, maxSide: CGFloat = 384, quality: CGFloat = 0.6) -> String? {
        let image = CIImage(cvPixelBuffer: buffer)
        let extent = image.extent
        let scale = min(1, maxSide / max(extent.width, extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(
                of: scaled, colorSpace: space,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }
}

// MARK: - Server health (LIVE vs MOCK badge)

struct HealthResponse: Decodable {
    struct Models: Decodable { let live: String?; let director: String?; let preview: String? }
    let ok: Bool
    let mock: Bool
    let models: Models?
}

@MainActor
final class ServerStatus: ObservableObject {
    enum State: Equatable { case checking, live, mock, offline(String) }
    static let shared = ServerStatus()
    @Published private(set) var state: State = .checking
    @Published private(set) var models: HealthResponse.Models?
    @Published private(set) var activeHost = ""
    private var wakeEarly = false

    /// Re-checks every 3 s while offline, every 15 s while online, and right away after a failed request.
    func keepChecking() async {
        while !Task.isCancelled {
            await refresh()
            let wait: Double = { if case .offline = state { return 3 } else { return 15 } }()
            var waited = 0.0
            while waited < wait, !wakeEarly, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
            }
            wakeEarly = false
        }
    }

    func checkSoon() { wakeEarly = true }

    /// Tries the servers in order and switches to the first one that answers: the Mac's server when it's
    /// up, the cloud server when the Mac sleeps or its tunnel changed.
    func refresh() async {
        var lastError = "no server configured"
        for url in API.candidates {
            var request = URLRequest(url: url.appendingPathComponent("api/health"))
            request.timeoutInterval = 4
            request.cachePolicy = .reloadIgnoringLocalCacheData // never trust a cached "I'm alive"
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                let health = try JSONDecoder().decode(HealthResponse.self, from: data)
                if API.activeURL != url { print("[server] using \(url.absoluteString)") }
                API.activeURL = url
                activeHost = url.host ?? url.absoluteString
                models = health.models
                state = health.mock ? .mock : .live
                return
            } catch {
                lastError = "\(url.host ?? "?"): \(error.localizedDescription)"
                print("[server] \(url.absoluteString) unreachable: \(error.localizedDescription)")
            }
        }
        state = .offline(lastError)
    }
}
