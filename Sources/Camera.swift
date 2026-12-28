import AVFoundation
import Combine
import Photos

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class Camera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private var device: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var pending: CheckedContinuation<Data, Error>?
    @Published var status = ""
    @Published var busy = false

    func start() async {
        guard device == nil, await AVCaptureDevice.requestAccess(for: .video),
              let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: d) else { return }
        session.beginConfiguration()
        session.sessionPreset = .photo
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        device = d
        rotation = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        session.startRunning()
    }

    @MainActor
    func shoot(zero: Bool, frames: Int) async {
        guard let device, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if zero {
                try await save(try await capture())
                status = "Saved RAW (DNG)"
                return
            }
            var shots: [Data] = []
            do {
                // Underexpose to protect highlights, then lock so all frames match.
                try device.lockForConfiguration()
                defer {
                    device.exposureMode = .continuousAutoExposure
                    device.setExposureTargetBias(0, completionHandler: nil)
                    device.unlockForConfiguration()
                }
                _ = await device.setExposureTargetBias(max(-1.5, device.minExposureTargetBias))
                try await Task.sleep(nanoseconds: 400_000_000)
                device.exposureMode = .locked
                for i in 1...frames {
                    status = "Hold still \(i)/\(frames)"
                    shots.append(try await capture())
                }
            }
            status = "Merging…"
            let burst = shots
            let heic = try await Task.detached { try Merger.merge(burst) }.value
            try await save(heic)
            status = "Saved HDR+ (\(frames) frames)"
        } catch {
            status = error.localizedDescription
        }
    }

    private func capture() async throws -> Data {
        guard let raw = output.availableRawPhotoPixelFormatTypes
            .first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
        else { throw Failure("Bayer RAW is not available") }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
        settings.photoQualityPrioritization = .speed
        settings.flashMode = .off
        if let angle = rotation?.videoRotationAngleForHorizonLevelCapture,
           let c = output.connection(with: .video), c.isVideoRotationAngleSupported(angle) {
            c.videoRotationAngle = angle
        }
        return try await withCheckedThrowingContinuation {
            pending = $0
            output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { pending?.resume(throwing: error) }
        else if let data = photo.fileDataRepresentation() { pending?.resume(returning: data) }
        else { pending?.resume(throwing: Failure("Empty photo")) }
        pending = nil
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { pending?.resume(throwing: error); pending = nil }
    }

    private func save(_ data: Data) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }
}
