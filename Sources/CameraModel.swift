import AVFoundation
import CoreImage
import Photos
import SwiftUI

enum Mode: String, CaseIterable, Identifiable {
    case photo = "Photo", night = "Night Sight", portrait = "Portrait", raw = "Zero"
    var id: String { rawValue }
}

enum HDRStyle: String, CaseIterable, Identifiable {
    case quick = "HDR", plus = "HDR+", enhanced = "HDR+ Enhanced"
    var id: String { rawValue }
}

struct Options: Equatable {
    var style = HDRStyle.plus
    var frames = 8.0
    var night = false          // Night Sight inside Portrait
    var steady = false         // braced phone or tripod
    var enhance = true
    var skin = 0               // 0 off, 1...3
    var blur = 0.6
}

struct Lens: Identifiable {
    let label: String
    let device: AVCaptureDevice
    var id: String { device.uniqueID }
}

@MainActor
final class CameraModel: ObservableObject {
    let engine = CameraEngine()
    @Published var mode = Mode.photo { didSet { if oldValue != mode { reload() } } }
    @Published var front = false { didSet { if oldValue != front { reload() } } }
    @Published var lenses: [Lens] = []
    @Published var lensID = ""
    @Published var options = Options()
    @Published var status = ""
    @Published var busy = true
    private var authorised = false

    func start() async {
        authorised = await AVCaptureDevice.requestAccess(for: .video)
        guard authorised else {
            status = "Allow camera access in Settings"
            return
        }
        reload()
    }

    private func reload() {
        guard authorised else { return }
        lenses = CameraEngine.lenses(front: front, portrait: mode == .portrait)
            .map { Lens(label: $0.label, device: $0.device) }
        let current = lenses.first { $0.id == lensID }
        guard let lens = current ?? lenses.first(where: { $0.label == "1×" }) ?? lenses.first else {
            status = "No camera found"
            return
        }
        select(lens)
    }

    func select(_ lens: Lens) {
        busy = true
        lensID = lens.id
        let depth = mode == .portrait
        Task {
            do {
                try await engine.use(lens.device, depth: depth)
                status = ""
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }

    func shoot() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let mode = self.mode
        let options = self.options
        do {
            if mode == .raw {
                let shot = try await engine.captureRaw()
                try await Library.saveToPhotos(shot.data, name: Library.name("dng"))
                status = "Saved untouched RAW (DNG)"
                return
            }

            var depth: Shot?
            if mode == .portrait && engine.hasDepth {
                status = "Measuring depth…"
                depth = try await engine.captureDepth()
            }

            let night = mode == .night || (mode == .portrait && options.night)
            let frames = Int(options.frames)
            var shots: [Shot]
            var referenceBias: Float = 0
            let hold: (Int, Int) -> Void = { done, total in
                Task { @MainActor [weak self] in self?.status = "Hold still \(done)/\(total)" }
            }
            status = "Hold still…"
            if night {
                shots = try await engine.nightBurst(frames: frames, steady: options.steady) { hold($0, frames) }
            } else {
                let biases: [Float]
                switch options.style {
                case .quick:
                    biases = [-1.5, 0, 1.3]
                case .plus:
                    biases = Array(repeating: -1.5, count: frames)
                case .enhanced:
                    // Short frames hold highlights, three long ones clean the shadows.
                    biases = Array(repeating: -2, count: frames) + [1, 1, 1]
                }
                referenceBias = biases[0]
                let total = biases.count
                shots = try await engine.burst(biases: biases) { hold($0, total) }
            }

            status = "Processing…"
            let burst = shots
            let depthShot = depth
            let bias = referenceBias
            let report: @Sendable (String) -> Void = { text in
                Task { @MainActor [weak self] in if self?.busy == true { self?.status = text } }
            }
            let (data, note) = try await Task.detached(priority: .userInitiated) { () -> (Data, String) in
                var note = ""
                var picture = try Pipeline.merge(burst, referenceBias: bias, night: night, progress: report)
                // Matte first: smoothing must not change what counts as the subject.
                let mask = mode == .portrait ? Effects.subjectMask(picture.sdr) : nil
                if options.skin > 0 {
                    report("Smoothing skin…")
                    picture = Effects.smoothSkin(picture, strength: [0, 0.35, 0.6, 0.9][options.skin])
                }
                if options.enhance { picture = Effects.enhance(picture) }
                if mode == .portrait {
                    if let mask {
                        report("Portrait blur…")
                        picture = Effects.portrait(picture, mask: mask, depthShot: depthShot,
                                                   strength: Float(options.blur))
                    } else {
                        note = " (no subject found, so no blur)"
                    }
                }
                report("Saving…")
                return (try Pipeline.encode(picture), note)
            }.value

            let name = Library.name("heic")
            try Library.keep(data, name: name)
            try await Library.saveToPhotos(data, name: name)
            status = "Saved \(shots.count)-frame photo\(note)"
        } catch {
            status = error.localizedDescription
        }
    }
}

enum Library {
    static var folder: URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func name(_ ext: String) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return "GShot_\(format.string(from: Date())).\(ext)"
    }

    static func keep(_ data: Data, name: String) throws {
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }

    static func all() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "heic" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// The bytes are stored exactly as written, with no re-encoding.
    static func saveToPhotos(_ data: Data, name: String) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
        }
    }
}
