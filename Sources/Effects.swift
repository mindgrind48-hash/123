import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

enum Effects {
    // MARK: Portrait

    private static func coverage(_ mask: CIImage) -> Float {
        let average = CIFilter.areaAverage()
        average.inputImage = mask
        average.extent = mask.extent
        var pixel = [Float](repeating: 0, count: 4)
        Pipeline.context.render(average.outputImage!, toBitmap: &pixel, rowBytes: 16,
                                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                format: .RGBAf, colorSpace: nil)
        return pixel[0]
    }

    private static func stretched(_ image: CIImage, to extent: CGRect) -> CIImage {
        image.transformed(by: CGAffineTransform(scaleX: extent.width / image.extent.width,
                                                y: extent.height / image.extent.height))
    }

    /// Copies the red channel to grey, with no colour conversion.
    private static func grey(_ buffer: CVPixelBuffer) -> CIImage {
        let raw = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let copy = CIFilter.colorMatrix()
        copy.inputImage = raw
        let red = CIVector(x: 1, y: 0, z: 0, w: 0)
        copy.rVector = red
        copy.gVector = red
        copy.bVector = red
        copy.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        copy.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return copy.outputImage!.cropped(to: raw.extent)
    }

    /// Matte of the people (or main subject) in the merged photo itself.
    static func subjectMask(_ image: CIImage) -> CIImage? {
        let handler = VNImageRequestHandler(ciImage: image)
        var mask: CIImage?
        let person = VNGeneratePersonSegmentationRequest()
        person.qualityLevel = .accurate
        person.outputPixelFormat = kCVPixelFormatType_OneComponent8
        if (try? handler.perform([person])) != nil, let result = person.results?.first {
            let found = stretched(grey(result.pixelBuffer), to: image.extent)
            if coverage(found) > 0.02 { mask = found }
        }
        if mask == nil {
            let subject = VNGenerateForegroundInstanceMaskRequest()
            if (try? handler.perform([subject])) != nil, let result = subject.results?.first,
               let buffer = try? result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler) {
                mask = stretched(grey(buffer), to: image.extent)
            }
        }
        guard let coarse = mask else { return nil }
        // Snap the matte edge to the real edges in the photo.
        let refine = CIFilter.edgePreserveUpsample()
        refine.inputImage = image
        refine.smallImage = coarse.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        refine.spatialSigma = 3
        refine.lumaSigma = 0.1
        return refine.outputImage?.cropped(to: image.extent) ?? coarse
    }

    /// How strongly each background pixel should blur, from depth.
    private static func blurAmount(depth: AVDepthData, orientation: CGImagePropertyOrientation,
                                   mask: CIImage) -> CIImage {
        let converted = depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            .applyingExifOrientation(orientation)
        let extent = mask.extent
        let disparity = stretched(grey(converted.depthDataMap), to: extent)

        let inside = CIFilter.multiplyCompositing()
        inside.inputImage = disparity
        inside.backgroundImage = mask
        let share = coverage(mask)
        let measured = share > 0.001 ? coverage(inside.outputImage!.cropped(to: extent)) / share : 1
        let focus = measured.isFinite ? measured : 1

        let difference = CIFilter.colorAbsoluteDifference()
        difference.inputImage = disparity
        difference.inputImage2 = CIImage(color: CIColor(red: CGFloat(focus), green: CGFloat(focus),
                                                        blue: CGFloat(focus),
                                                        colorSpace: Pipeline.linear)!).cropped(to: extent)
        let scale = CIFilter.colorMatrix()
        scale.inputImage = difference.outputImage
        scale.rVector = CIVector(x: 1.3, y: 0, z: 0, w: 0)
        scale.gVector = CIVector(x: 1.3, y: 0, z: 0, w: 0)
        scale.bVector = CIVector(x: 1.3, y: 0, z: 0, w: 0)
        scale.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        scale.biasVector = CIVector(x: 0.3, y: 0.3, z: 0.3, w: 1)
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = scale.outputImage
        return clamp.outputImage!.cropped(to: extent)
    }

    /// Blurs only background pixels, so the subject never bleeds into a halo.
    static func portrait(_ picture: Picture, mask: CIImage, depthShot: Shot?, strength: Float) -> Picture {
        let extent = picture.sdr.extent
        let invert = CIFilter.colorInvert()
        invert.inputImage = mask
        var amount = invert.outputImage!.cropped(to: extent)
        if let shot = depthShot, let depth = shot.depth {
            let multiply = CIFilter.multiplyCompositing()
            multiply.inputImage = blurAmount(depth: depth, orientation: shot.orientation, mask: mask)
            multiply.backgroundImage = amount
            amount = multiply.outputImage!.cropped(to: extent)
        }
        let radius = strength * Float(max(extent.width, extent.height)) * 0.012

        var result = picture
        result.apply { image in
            let background = CIFilter.blendWithMask()
            background.inputImage = image
            background.backgroundImage = CIImage(color: .clear).cropped(to: extent)
            background.maskImage = invert.outputImage
            let blur = CIFilter.maskedVariableBlur()
            blur.inputImage = background.outputImage!.cropped(to: extent).clampedToExtent()
            blur.mask = amount
            blur.radius = radius
            let soft = blur.outputImage!.cropped(to: extent)
                .unpremultiplyingAlpha().settingAlphaOne(in: extent)
            let front = CIFilter.blendWithMask()
            front.inputImage = image
            front.backgroundImage = soft
            front.maskImage = mask
            return front.outputImage!.cropped(to: extent)
        }
        return result
    }

    // MARK: Skin

    static func faces(_ image: CIImage) -> [FaceBox] {
        let request = VNDetectFaceRectanglesRequest()
        guard (try? VNImageRequestHandler(ciImage: image).perform([request])) != nil else { return [] }
        let w = Float(image.extent.width), h = Float(image.extent.height)
        return (request.results ?? []).map {
            let box = $0.boundingBox
            return FaceBox(x: Float(box.minX) * w, y: (1 - Float(box.maxY)) * h,
                           width: Float(box.width) * w, height: Float(box.height) * h)
        }
    }

    static func smoothSkin(_ picture: Picture, strength: Float) -> Picture {
        guard strength > 0 else { return picture }
        let found = faces(picture.sdr)
        guard !found.isEmpty else { return picture }
        var result = picture
        result.apply { image in
            var pixels = Pipeline.render(image)
            // Smoothing works on the 0...1 range; brighter HDR pixels are left alone.
            let original = pixels
            Skin.smooth(&pixels, faces: found, strength: strength)
            for i in pixels.data.indices where original.data[i] > 1 { pixels.data[i] = original.data[i] }
            return Pipeline.image(pixels)
        }
        return result
    }

    // MARK: Finishing

    /// Local contrast and fine detail.
    static func enhance(_ picture: Picture) -> Picture {
        var result = picture
        result.apply { image in
            let local = CIFilter.unsharpMask()
            local.inputImage = image.clampedToExtent()
            local.radius = Float(max(image.extent.width, image.extent.height)) * 0.008
            local.intensity = 0.25
            let sharp = CIFilter.sharpenLuminance()
            sharp.inputImage = local.outputImage
            sharp.sharpness = 0.35
            return sharp.outputImage!.cropped(to: image.extent)
        }
        return result
    }
}
