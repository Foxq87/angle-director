import CoreImage
import ImageIO
import UIKit

/// Talks to the Angle Director Node server, which holds the fal key. The app never sees the key.
enum API {
    /// One id per app launch, so the server can keep a running cost per demo session.
    static let sessionID = UUID().uuidString

    /// Runtime override (gear button) > Info.plist `API_BASE_URL` > localhost.
    static var baseURL: URL {
        if let saved = UserDefaults.standard.string(forKey: "serverURL"), !saved.isEmpty, let url = URL(string: saved) {
            return url
        }
        if let plist = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String, let url = URL(string: plist) {
            return url
        }
        return URL(string: "http://localhost:3000")!
    }

    static func post<T: Decodable>(_ path: String, body: some Encodable, timeout: TimeInterval = 120) async throws -> T {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(sessionID, forHTTPHeaderField: "x-session-id")
        request.timeoutInterval = timeout

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        request.httpBody = try encoder.encode(body)

        let (data, response) = try await URLSession.shared.data(for: request)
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

struct DirectRequest: Encodable { let image: String }
struct DirectResponse: Decodable {
    let tips: [Tip]
    let imageUrl: String?
    let ms: Double?
    let cost: Double?
}

struct PreviewRequest: Encodable { let image: String; let tip: Tip }
struct PreviewResponse: Decodable {
    let url: String?
    let ms: Double?
    let cost: Double?
}

struct LiveRequest: Encodable { let image: String; let target: Tip? }
struct LiveResponse: Decodable {
    let cue: String
    let kind: String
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
