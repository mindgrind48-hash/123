import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

enum Merger {
    static func merge(_ shots: [Data]) throws -> Data {
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

        func develop(_ data: Data) throws -> CIImage {
            guard let raw = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else {
                throw Failure("Cannot read RAW")
            }
            raw.sharpnessAmount = 0
            raw.luminanceNoiseReductionAmount = 0
            guard let image = raw.outputImage else { throw Failure("Cannot develop RAW") }
            return image
        }
        // Render to 16-bit float memory so the filter chain does not grow per frame.
        func bake(_ image: CIImage, _ rect: CGRect) -> CIImage {
            let w = Int(rect.width), h = Int(rect.height)
            var bytes = Data(count: w * h * 8)
            bytes.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 8,
                               bounds: rect, format: .RGBAh, colorSpace: linear)
            }
            return CIImage(bitmapData: bytes, bytesPerRow: w * 8, size: rect.size,
                           format: .RGBAh, colorSpace: linear)
        }

        let first = try develop(shots[0])
        let reference = bake(first, first.extent)
        var sum = reference
        for (i, shot) in shots.enumerated().dropFirst() {
            try autoreleasepool {
                var frame = try develop(shot)
                let request = VNTranslationalImageRegistrationRequest(targetedCIImage: frame)
                try VNImageRequestHandler(ciImage: reference).perform([request])
                if let shift = request.results?.first as? VNImageTranslationAlignmentObservation {
                    frame = frame.transformed(by: shift.alignmentTransform)
                }
                let mix = CIFilter.dissolveTransition()   // running average
                mix.inputImage = sum
                mix.targetImage = frame.composited(over: reference).cropped(to: reference.extent)
                mix.time = 1 / Float(i + 1)
                sum = bake(mix.outputImage!, reference.extent)
            }
        }

        // Lift shadows and midtones without clipping highlights.
        let shadows = CIFilter.highlightShadowAdjust()
        shadows.inputImage = sum
        shadows.shadowAmount = 0.5
        let curve = CIFilter.toneCurve()
        curve.inputImage = shadows.outputImage
        curve.point0 = CGPoint(x: 0, y: 0)
        curve.point1 = CGPoint(x: 0.25, y: 0.38)
        curve.point2 = CGPoint(x: 0.5, y: 0.68)
        curve.point3 = CGPoint(x: 0.75, y: 0.87)
        curve.point4 = CGPoint(x: 1, y: 1)

        return try context.heif10Representation(
            of: curve.outputImage!.cropped(to: reference.extent),
            colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, options: [:])
    }
}
