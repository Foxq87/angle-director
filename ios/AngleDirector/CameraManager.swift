import AVFoundation
import SwiftUI
import UIKit

/// Back camera: live preview, a ~10 Hz frame stream for on-device analysis, zoom, and photo capture.
/// Uses the triple / dual-wide virtual camera when present so 0.5x, 1x, 2x, 3x/5x switch lenses for real.
/// In the Simulator (no camera) it plays a synthetic scene so the whole UI can be developed on a Mac.
final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published var permissionDenied = false
    @Published private(set) var zoomPresets: [CGFloat] = [1, 2]
    @Published private(set) var displayZoom: CGFloat = 1
    @Published private(set) var simulatedFrame: UIImage? // Simulator only
    /// Back camera, or front for selfies.
    @Published private(set) var position: AVCaptureDevice.Position = .back

    /// Called on the video queue about 10 times a second with a portrait frame.
    var onFrame: ((CVPixelBuffer) -> Void)?

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "angle-director.session")
    private let videoQueue = DispatchQueue(label: "angle-director.video")
    private var device: AVCaptureDevice?
    private var wideBase: CGFloat = 1 // device zoom factor that the UI calls "1x"
    private var continuation: CheckedContinuation<UIImage, Error>?
    private var frameCount = 0

    private let bufferLock = NSLock()
    private var _latest: CVPixelBuffer?

    /// The most recent camera frame (thread safe).
    func latestPixelBuffer() -> CVPixelBuffer? {
        bufferLock.lock(); defer { bufferLock.unlock() }
        return _latest
    }

    private func setLatest(_ buffer: CVPixelBuffer) {
        bufferLock.lock(); _latest = buffer; bufferLock.unlock()
    }

    // MARK: - Start

    func start() {
        #if targetEnvironment(simulator)
        startSimulatedFeed()
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    self.configureAndRun()
                } else {
                    DispatchQueue.main.async { self.permissionDenied = true }
                }
            }
        default:
            permissionDenied = true
        }
        #endif
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func configureAndRun() {
        sessionQueue.async {
            if self.session.inputs.isEmpty { self.configure() }
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configure() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        guard attachCamera(.back), session.canAddOutput(photoOutput), session.canAddOutput(videoOutput) else { return }
        session.addOutput(photoOutput)

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        session.addOutput(videoOutput)
        orientVideoConnection()
    }

    private func orientVideoConnection() {
        if let connection = videoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90 // portrait frames, so Vision sees the image upright
        }
    }

    // MARK: - Front / back

    /// Switches between the back camera and the front (selfie) camera.
    func flip() {
        let next: AVCaptureDevice.Position = position == .back ? .front : .back
        #if targetEnvironment(simulator)
        position = next
        zoomPresets = next == .front ? [1] : [0.5, 1, 1.5, 2, 3]
        displayZoom = 1
        #else
        sessionQueue.async {
            self.session.beginConfiguration()
            let previous = self.session.inputs
            previous.forEach { self.session.removeInput($0) }
            if !self.attachCamera(next) { previous.forEach { if self.session.canAddInput($0) { self.session.addInput($0) } } }
            self.orientVideoConnection()
            self.session.commitConfiguration()
        }
        #endif
    }

    /// Adds the best camera for `position` as input and sets up its zoom presets. Runs on the session queue.
    @discardableResult
    private func attachCamera(_ position: AVCaptureDevice.Position) -> Bool {
        // Back: prefer virtual multi-lens devices so zoom presets switch lenses optically.
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        guard
            let device = types.lazy.compactMap({ AVCaptureDevice.default($0, for: .video, position: position) }).first,
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input)
        else { return false }
        session.addInput(input)
        self.device = device
        if position == .front {
            wideBase = 1
            DispatchQueue.main.async {
                self.position = .front
                self.zoomPresets = [1]
                self.displayZoom = 1
            }
            applyZoom(1)
            return true
        }
        let lenses = device.constituentDevices.map(\.deviceType)
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let hasUltraWide = lenses.contains(.builtInUltraWideCamera)
        wideBase = hasUltraWide ? (switchOvers.first ?? 2) : 1

        // 1.5x and 2x crop the main sensor (still sharp on 12–48 MP sensors); 0.5x and 3x/5x switch lenses.
        var presets: [CGFloat] = hasUltraWide ? [0.5, 1, 1.5, 2] : [1, 1.5, 2]
        if lenses.contains(.builtInTelephotoCamera), let teleFactor = switchOvers.last {
            let tele = (teleFactor / wideBase).rounded()
            if tele > 2 { presets.append(tele) }
        }
        DispatchQueue.main.async {
            self.position = .back
            self.zoomPresets = presets
            self.displayZoom = 1
        }
        applyZoom(1)
        return true
    }

    // MARK: - Zoom

    /// `factor` is what the user sees (0.5x, 1x, 2x ...), not the raw device factor.
    func setZoom(_ factor: CGFloat) {
        DispatchQueue.main.async { self.displayZoom = factor }
        #if !targetEnvironment(simulator)
        sessionQueue.async { self.applyZoom(factor) }
        #endif
    }

    private func applyZoom(_ factor: CGFloat) {
        guard let device else { return }
        let raw = min(max(factor * wideBase, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            device.ramp(toVideoZoomFactor: raw, withRate: 12)
            device.unlockForConfiguration()
        } catch {
            print("zoom failed: \(error)")
        }
    }

    // MARK: - Photo

    /// Takes a full-resolution portrait photo.
    func capture() async throws -> UIImage {
        #if targetEnvironment(simulator)
        guard let frame = simulatedFrame else { throw APIError.message("No simulated frame yet") }
        return frame
        #else
        return try await withCheckedThrowingContinuation { cont in
            sessionQueue.async {
                guard self.session.isRunning else {
                    cont.resume(throwing: APIError.message("Camera is not running"))
                    return
                }
                self.continuation = cont
                if let connection = self.photoOutput.connection(with: .video),
                   connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
                self.photoOutput.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
            }
        }
        #endif
    }

    // MARK: - Simulator feed

    #if targetEnvironment(simulator)
    private var simTimer: Timer?
    private var simTime: Double = 0

    private func startSimulatedFeed() {
        zoomPresets = [0.5, 1, 1.5, 2, 3]
        simTimer?.invalidate()
        simTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.simTime += 0.1
            // The "subject" drifts slowly so scene-change detection and cues have something to react to.
            if self.simulatedFrame == nil || Int(self.simTime * 10) % 5 == 0 {
                var image = SyntheticScene.render(time: self.simTime, zoom: self.displayZoom)
                if self.position == .front, let cg = image.cgImage {
                    image = UIImage(cgImage: cg, scale: 1, orientation: .upMirrored) // looks like a selfie view
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    image = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
                }
                self.simulatedFrame = image
                if let buffer = SyntheticScene.pixelBuffer(from: image) { self.setLatest(buffer) }
            }
            if let buffer = self.latestPixelBuffer() {
                self.videoQueue.async { self.onFrame?(buffer) }
            }
        }
    }
    #endif
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        setLatest(buffer)
        frameCount += 1
        if frameCount % 3 == 0 { onFrame?(buffer) } // ~10 Hz from a 30 fps stream
    }
}

extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let cont = continuation
        continuation = nil
        if let error {
            cont?.resume(throwing: error)
            return
        }
        guard let data = photo.fileDataRepresentation(), let image = UIImage(data: data) else {
            cont?.resume(throwing: APIError.message("Could not read the photo"))
            return
        }
        cont?.resume(returning: image)
    }
}

/// Live camera feed as a SwiftUI view.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

// MARK: - Synthetic scene (Simulator only, but compiled everywhere so previews work)

enum SyntheticScene {
    static let size = CGSize(width: 720, height: 960) // 3:4 portrait, like the real photo preset

    static func render(time: Double, zoom: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            let w = size.width, h = size.height
            // Zoom the whole scene around its center, like a real lens (so ghost matching can be tested here).
            UIColor(red: 0.35, green: 0.45, blue: 0.75, alpha: 1).setFill()
            c.fill(CGRect(origin: .zero, size: size))
            c.translateBy(x: w / 2, y: h / 2)
            c.scaleBy(x: zoom, y: zoom)
            c.translateBy(x: -w / 2, y: -h / 2)
            // Sky and ground
            let sky = CGGradient(colorsSpace: nil,
                                 colors: [UIColor(red: 0.98, green: 0.62, blue: 0.38, alpha: 1).cgColor,
                                          UIColor(red: 0.35, green: 0.45, blue: 0.75, alpha: 1).cgColor] as CFArray,
                                 locations: [0, 1])!
            c.drawLinearGradient(sky, start: CGPoint(x: 0, y: h * 0.6), end: CGPoint(x: 0, y: 0), options: [])
            UIColor(red: 0.18, green: 0.26, blue: 0.2, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: h * 0.6, width: w, height: h * 0.4))
            UIColor(red: 1, green: 0.85, blue: 0.5, alpha: 1).setFill()
            c.fillEllipse(in: CGRect(x: w * 0.68, y: h * 0.4, width: 90, height: 90))

            // A small "person" that drifts left and right
            let s: CGFloat = 0.6
            let cx = w * (0.5 + 0.22 * sin(time * 0.35))
            let bodyH = 220 * s, bodyW = 90 * s, head = 64 * s
            let feetY = h * 0.78
            UIColor(white: 0.08, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: cx - bodyW / 2, y: feetY - bodyH, width: bodyW, height: bodyH),
                         cornerRadius: 30 * s).fill()
            UIColor(red: 0.85, green: 0.68, blue: 0.55, alpha: 1).setFill()
            c.fillEllipse(in: CGRect(x: cx - head / 2, y: feetY - bodyH - head * 0.95, width: head, height: head))
        }
    }

    static func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cg = image.cgImage else { return nil }
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, cg.width, cg.height, kCVPixelFormatType_32BGRA, attrs, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: cg.width, height: cg.height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return buffer
    }
}
