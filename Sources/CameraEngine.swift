import AVFoundation
import ImageIO

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Shot {
    let data: Data
    let isRaw: Bool
    /// Shutter seconds times ISO.
    let exposure: Double
    let depth: AVDepthData?
    let orientation: CGImagePropertyOrientation
}

private final class Collector: NSObject, AVCapturePhotoCaptureDelegate {
    private var shots: [Shot] = []
    private var failure: Error?
    private let done: (Result<[Shot], Error>) -> Void

    init(done: @escaping (Result<[Shot], Error>) -> Void) { self.done = done }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { failure = error; return }
        guard let data = photo.fileDataRepresentation() else { return }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let time = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? 0
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? 0
        let raw = photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber
        let orientation = CGImagePropertyOrientation(rawValue: raw?.uint32Value ?? 1) ?? .up
        shots.append(Shot(data: data, isRaw: photo.isRawPhoto, exposure: time * iso,
                          depth: photo.depthData, orientation: orientation))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error = error ?? failure, shots.isEmpty { done(.failure(error)) }
        else if shots.isEmpty { done(.failure(Failure("The camera returned no photo"))) }
        else { done(.success(shots)) }
    }
}

/// Owns the capture session. All session work runs on one queue.
final class CameraEngine: @unchecked Sendable {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "gshot.camera")
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var collectors: [Int64: Collector] = [:]
    private(set) var device: AVCaptureDevice?

    static func lenses(front: Bool, portrait: Bool) -> [(label: String, device: AVCaptureDevice)] {
        func find(_ type: AVCaptureDevice.DeviceType, _ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
            AVCaptureDevice.default(type, for: .video, position: position)
        }
        if front {
            let d = find(.builtInTrueDepthCamera, .front) ?? find(.builtInWideAngleCamera, .front)
            return d.map { [("Front", $0)] } ?? []
        }
        var list: [(String, AVCaptureDevice)] = []
        if portrait {
            let depth = find(.builtInLiDARDepthCamera, .back) ?? find(.builtInDualWideCamera, .back)
                ?? find(.builtInDualCamera, .back)
            if let d = depth ?? find(.builtInWideAngleCamera, .back) { list.append(("1×", d)) }
        } else {
            if let d = find(.builtInUltraWideCamera, .back) { list.append(("0.5×", d)) }
            if let d = find(.builtInWideAngleCamera, .back) { list.append(("1×", d)) }
        }
        if let d = find(.builtInTelephotoCamera, .back) { list.append(("Tele", d)) }
        return list
    }

    func use(_ newDevice: AVCaptureDevice, depth: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.configure(newDevice, depth: depth)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func configure(_ newDevice: AVCaptureDevice, depth: Bool) throws {
        let input = try AVCaptureDeviceInput(device: newDevice)
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw Failure("This lens cannot be opened")
        }
        session.addInput(input)
        if !session.outputs.contains(output), session.canAddOutput(output) { session.addOutput(output) }
        if output.isAppleProRAWSupported { output.isAppleProRAWEnabled = false }
        session.commitConfiguration()
        // Depth can block RAW, so it is only on in Portrait.
        session.beginConfiguration()
        output.isDepthDataDeliveryEnabled = depth && output.isDepthDataDeliverySupported
        session.commitConfiguration()
        device = newDevice

        // The dual-wide camera starts on the ultra wide; move it to 1x.
        if newDevice.deviceType == .builtInDualWideCamera,
           let factor = newDevice.virtualDeviceSwitchOverVideoZoomFactors.first {
            try newDevice.lockForConfiguration()
            newDevice.videoZoomFactor = CGFloat(truncating: factor)
            newDevice.unlockForConfiguration()
        }
        rotation = AVCaptureDevice.RotationCoordinator(device: newDevice, previewLayer: nil)
        if !session.isRunning { session.startRunning() }
    }

    var bayerFormat: OSType? {
        // RAW capture is not allowed on a zoomed lens.
        guard device?.videoZoomFactor == 1 else { return nil }
        return output.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
    }
    var hasDepth: Bool { output.isDepthDataDeliveryEnabled }
    var bracketLimit: Int { max(1, output.maxBracketedCapturePhotoCount) }

    private var processedFormat: [String: Any] {
        let codec: AVVideoCodecType = output.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
        return [AVVideoCodecKey: codec]
    }

    private func capture(_ settings: AVCapturePhotoSettings) async throws -> [Shot] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Shot], Error>) in
            queue.async {
                guard self.session.isRunning,
                      let connection = self.output.connection(with: .video), connection.isActive else {
                    continuation.resume(throwing: Failure("Camera is not ready"))
                    return
                }
                if let angle = self.rotation?.videoRotationAngleForHorizonLevelCapture,
                   connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                let id = settings.uniqueID
                let collector = Collector { result in
                    self.queue.async { self.collectors[id] = nil }
                    continuation.resume(with: result)
                }
                self.collectors[id] = collector
                self.output.capturePhoto(with: settings, delegate: collector)
            }
        }
    }

    /// One untouched Bayer RAW frame.
    func captureRaw() async throws -> Shot {
        guard let raw = bayerFormat else { throw Failure("This lens has no Bayer RAW. Pick another lens.") }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
        settings.photoQualityPrioritization = .speed
        settings.flashMode = .off
        return try await capture(settings)[0]
    }

    /// A processed photo that carries the TrueDepth or LiDAR depth map.
    func captureDepth() async throws -> Shot {
        let settings = AVCapturePhotoSettings(format: processedFormat)
        settings.isDepthDataDeliveryEnabled = true
        settings.embedsDepthDataInPhoto = false
        settings.photoQualityPrioritization = .speed
        settings.flashMode = .off
        return try await capture(settings)[0]
    }

    private func bracket(_ steps: [AVCaptureBracketedStillImageSettings]) async throws -> [Shot] {
        // RAW where the lens offers it, otherwise a processed frame.
        let settings = AVCapturePhotoBracketSettings(
            rawPixelFormatType: bayerFormat ?? 0,
            processedFormat: bayerFormat == nil ? processedFormat : nil,
            bracketedSettings: steps)
        settings.photoQualityPrioritization = .speed
        return try await capture(settings)
    }

    private var canBracket: Bool {
        guard let device else { return false }
        return !device.isVirtualDevice && !output.isDepthDataDeliveryEnabled
            && output.maxBracketedCapturePhotoCount > 0
    }

    private func setBias(_ bias: Float) async throws {
        guard let device else { return }
        try device.lockForConfiguration()
        let value = min(max(bias, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(value, completionHandler: nil)
        device.unlockForConfiguration()
        // Give auto exposure a few frames to settle.
        try await Task.sleep(nanoseconds: 350_000_000)
    }

    private func single() async throws -> Shot {
        let settings: AVCapturePhotoSettings
        if let raw = bayerFormat {
            settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
        } else {
            settings = AVCapturePhotoSettings(format: processedFormat)
        }
        settings.photoQualityPrioritization = .speed
        settings.flashMode = .off
        return try await capture(settings)[0]
    }

    /// Frames at the given exposure biases (EV).
    func burst(biases: [Float], progress: @escaping (Int) -> Void) async throws -> [Shot] {
        guard let device else { throw Failure("Camera is not ready") }
        var shots: [Shot] = []
        // Depth and multi-camera devices may reject brackets, which would crash.
        if !canBracket {
            for (i, bias) in biases.enumerated() {
                if i == 0 || bias != biases[i - 1] { try await setBias(bias) }
                shots.append(try await single())
                progress(i + 1)
            }
            try await setBias(0)
            return shots
        }
        var next = 0
        while next < biases.count {
            let chunk = biases[next..<min(next + bracketLimit, biases.count)]
            let steps = chunk.map {
                AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(
                    exposureTargetBias: min(max($0, device.minExposureTargetBias), device.maxExposureTargetBias))
            }
            shots += try await bracket(steps)
            next += chunk.count
            progress(next)
        }
        return shots
    }

    /// Long hand-held (or braced) frames for Night Sight on the back camera.
    func nightBurst(frames: Int, steady: Bool, progress: @escaping (Int) -> Void) async throws -> [Shot] {
        guard let device else { throw Failure("Camera is not ready") }
        // Front sensors are driven by exposure bias, which they honour reliably.
        guard device.position == .back, canBracket, device.isExposureModeSupported(.custom) else {
            return try await burst(biases: Array(repeating: 0.7, count: frames), progress: progress)
        }
        let format = device.activeFormat
        let metered = device.exposureDuration.seconds * Double(device.iso)
        let longest = min(format.maxExposureDuration.seconds, steady ? 0.5 : 0.1)
        let shortest = format.minExposureDuration.seconds
        var duration = longest
        var iso = metered * 1.4 / duration
        if iso < Double(format.minISO) {
            iso = Double(format.minISO)
            duration = max(shortest, min(longest, metered / iso))
        }
        iso = min(iso, Double(format.maxISO))
        let time = CMTime(seconds: duration, preferredTimescale: 1_000_000)
        let exposure = CMTimeClampToRange(time, range: CMTimeRange(start: format.minExposureDuration,
                                                                   end: format.maxExposureDuration))
        var shots: [Shot] = []
        while shots.count < frames {
            let count = min(bracketLimit, frames - shots.count)
            let steps = (0..<count).map { _ in
                AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                    exposureDuration: exposure, iso: Float(iso))
            }
            shots += try await bracket(steps)
            progress(min(shots.count, frames))
        }
        return shots
    }
}
