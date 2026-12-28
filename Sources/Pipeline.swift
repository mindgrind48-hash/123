import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

/// SDR image plus its extended-range version for HDR screens.
struct Picture {
    var sdr: CIImage
    var hdr: CIImage

    mutating func apply(_ edit: (CIImage) -> CIImage) {
        sdr = edit(sdr)
        hdr = edit(hdr)
    }
}

enum Pipeline {
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    static let display = CGColorSpace(name: CGColorSpace.displayP3)!
    static let context = CIContext(options: [.workingColorSpace: linear,
                                             .workingFormat: CIFormat.RGBAh,
                                             .cacheIntermediates: false])

    static func render(_ image: CIImage) -> PixelImage {
        let extent = image.extent.integral
        var out = PixelImage(width: Int(extent.width), height: Int(extent.height))
        let rowBytes = out.width * 16
        out.data.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: rowBytes,
                           bounds: extent, format: .RGBAf, colorSpace: linear)
        }
        return out
    }

    static func image(_ pixels: PixelImage) -> CIImage {
        let data = pixels.data.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: pixels.width * 16,
                       size: CGSize(width: pixels.width, height: pixels.height),
                       format: .RGBAf, colorSpace: linear)
    }

    /// Decodes a frame to linear light with Apple's tone curve and sharpening off.
    static func develop(_ shot: Shot) throws -> PixelImage {
        var result: CIImage
        if shot.isRaw {
            guard let raw = CIRAWFilter(imageData: shot.data, identifierHint: "com.adobe.raw-image") else {
                throw Failure("Cannot read the RAW frame")
            }
            raw.boostAmount = 0
            raw.baselineExposure = 0
            raw.sharpnessAmount = 0
            raw.luminanceNoiseReductionAmount = 0
            raw.colorNoiseReductionAmount = 0.5
            guard let output = raw.outputImage else { throw Failure("Cannot develop the RAW frame") }
            result = output
        } else {
            guard let decoded = CIImage(data: shot.data, options: [.applyOrientationProperty: true]) else {
                throw Failure("Cannot read the frame")
            }
            result = decoded
        }
        let origin = result.extent.origin
        return render(result.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y)))
    }

    /// Aligns, merges and tone maps a burst.
    static func merge(_ shots: [Shot], referenceBias: Float, night: Bool,
                      progress: (String) -> Void) throws -> Picture {
        let shortest = shots.map(\.exposure).min() ?? 0
        let candidates = shots.indices.filter { shots[$0].exposure <= shortest * 1.2 }.prefix(3)
        var best: (index: Int, image: PixelImage, score: Float)?
        for i in candidates {
            try autoreleasepool {
                let image = try develop(shots[i])
                let score = BurstMerger.sharpness(image)
                if score > (best?.score ?? -1) { best = (i, image, score) }
            }
        }
        guard best != nil else { throw Failure("No usable frame") }
        let index = best!.index
        let merger = BurstMerger(reference: best!.image)
        best = nil       // free the extra full-size copy
        let base = shots[index].exposure
        var done = 1
        for i in shots.indices where i != index {
            try autoreleasepool {
                let image = try develop(shots[i])
                let expected = base > 0 ? Float(shots[i].exposure / base) : 1
                merger.add(image, gain: merger.exposureRatio(of: image, fallback: max(expected, 0.1)))
            }
            done += 1
            progress("Merging \(done)/\(shots.count)")
        }
        progress("Tone mapping…")
        var merged = merger.result()
        denoiseChroma(&merged, radius: night ? 3 : 1)
        let gain = Tone.autoGain(merged, referenceBias: referenceBias, night: night)
        let toned = Tone.map(merged, gain: gain)
        return Picture(sdr: image(toned.sdr), hdr: image(toned.hdr))
    }

    /// HEIC with a gain map, so bright areas really are bright in Photos.
    static func encode(_ picture: Picture) throws -> Data {
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = context.heifRepresentation(of: picture.sdr, format: .RGBA8, colorSpace: display,
                                                    options: [.hdrImage: picture.hdr, quality: 0.95])
        else { throw Failure("Cannot save the photo") }
        return data
    }
}
