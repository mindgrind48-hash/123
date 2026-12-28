import Foundation

/// Motion-aware temporal merge. The reference must be the shortest exposure.
final class BurstMerger {
    private let width: Int
    private let height: Int
    private var sum: PixelImage          // RGB = weighted sum, A = total weight
    private let reference: Plane         // square-root luminance
    private let referencePyramid: [Plane]
    static let clip: Float = 0.92

    init(reference image: PixelImage) {
        width = image.width
        height = image.height
        var plane = image.luma()
        for i in plane.v.indices { plane.v[i] = plane.v[i].squareRoot() }
        reference = plane
        referencePyramid = Aligner.pyramid(plane)
        sum = image
        for i in 0..<(width * height) { sum.data[i * 4 + 3] = 1 }
    }

    /// Median brightness ratio frame / reference over well-exposed pixels.
    func exposureRatio(of frame: PixelImage, fallback: Float) -> Float {
        var ratios: [Float] = []
        let step = max(1, width * height / 20000) | 1
        for i in stride(from: 0, to: width * height, by: step) {
            let r = reference.v[i] * reference.v[i]
            let red = frame.data[i * 4], green = frame.data[i * 4 + 1], blue = frame.data[i * 4 + 2]
            if r > 0.004, r < 0.5, max(red, green, blue) < BurstMerger.clip {
                ratios.append(luminance(red, green, blue) / r)
            }
        }
        guard ratios.count > 200 else { return fallback }
        ratios.sort()
        return min(max(ratios[ratios.count / 2], 0.1), 32)
    }

    /// `gain` is the frame's exposure relative to the reference.
    func add(_ image: PixelImage, gain: Float) {
        guard image.width == width, image.height == height else { return }
        var frame = image
        let w = width, h = height
        // Normalise to the reference exposure and mark clipped pixels in alpha.
        frame.data.withUnsafeMutableBufferPointer { p in
            parallelRows(h) { rows in
                for i in (rows.lowerBound * w)..<(rows.upperBound * w) {
                    let peak = max(p[i * 4], p[i * 4 + 1], p[i * 4 + 2])
                    p[i * 4 + 3] = min(max((0.96 - peak) / 0.08, 0), 1)
                    p[i * 4] /= gain
                    p[i * 4 + 1] /= gain
                    p[i * 4 + 2] /= gain
                }
            }
        }
        var plane = frame.luma()
        for i in plane.v.indices { plane.v[i] = plane.v[i].squareRoot() }
        let motion = Aligner.align(referencePyramid, Aligner.pyramid(plane))

        // Per-block mismatch after alignment.
        let block = 8
        let bw = (w + block - 1) / block, bh = (h + block - 1) / block
        var mismatch = Plane(width: bw, height: bh, fill: -1)
        var offsets = [(Int, Int)](repeating: (0, 0), count: bw * bh)
        offsets.withUnsafeMutableBufferPointer { off in
            mismatch.v.withUnsafeMutableBufferPointer { out in
                parallelRows(bh) { rows in
                    for by in rows {
                        for bx in 0..<bw {
                            let (ox, oy) = motion.offset(bx * block + block / 2, by * block + block / 2)
                            off[by * bw + bx] = (ox, oy)
                            var s: Float = 0
                            var n: Float = 0
                            for y in (by * block)..<min((by + 1) * block, h) {
                                for x in (bx * block)..<min((bx + 1) * block, w) {
                                    let j = min(max(y + oy, 0), h - 1) * w + min(max(x + ox, 0), w - 1)
                                    if frame.data[j * 4 + 3] > 0.5 {
                                        let d = plane.v[j] - reference.v[y * w + x]
                                        s += d * d
                                        n += 1
                                    }
                                }
                            }
                            if n > 0 { out[by * bw + bx] = s / n }
                        }
                    }
                }
            }
        }
        // Self-calibrating noise level: most of the scene is static.
        var sampled = mismatch.v.filter { $0 >= 0 }
        sampled.sort()
        let noise = max(sampled.isEmpty ? 1e-4 : sampled[sampled.count / 2], 1e-6)
        var weights = Plane(width: bw, height: bh)
        for i in weights.v.indices {
            let m = mismatch.v[i]
            if m < 0 { continue }
            let excess = max(0, m / noise - 1.8)
            weights.v[i] = m > noise * 8 ? 0 : 1 / (1 + excess * excess)
        }
        // Longer exposures carry less noise, so they count for more.
        let strength = min(max(gain, 1), 8)

        sum.data.withUnsafeMutableBufferPointer { acc in
            frame.data.withUnsafeBufferPointer { src in
                parallelRows(h) { rows in
                    for y in rows {
                        for x in 0..<w {
                            let (ox, oy) = offsets[(y / block) * bw + x / block]
                            let j = min(max(y + oy, 0), h - 1) * w + min(max(x + ox, 0), w - 1)
                            let smooth = weights.sample((Float(x) + 0.5) / Float(block) - 0.5,
                                                        (Float(y) + 0.5) / Float(block) - 0.5)
                            let weight = smooth * src[j * 4 + 3] * strength
                            let i = y * w + x
                            acc[i * 4] += src[j * 4] * weight
                            acc[i * 4 + 1] += src[j * 4 + 1] * weight
                            acc[i * 4 + 2] += src[j * 4 + 2] * weight
                            acc[i * 4 + 3] += weight
                        }
                    }
                }
            }
        }
    }

    func result() -> PixelImage {
        var out = sum
        out.data.withUnsafeMutableBufferPointer { p in
            parallelRows(height) { rows in
                for i in (rows.lowerBound * width)..<(rows.upperBound * width) {
                    let weight = p[i * 4 + 3]
                    p[i * 4] /= weight
                    p[i * 4 + 1] /= weight
                    p[i * 4 + 2] /= weight
                    p[i * 4 + 3] = 1
                }
            }
        }
        return out
    }

    /// Higher means sharper; used to pick the reference frame.
    static func sharpness(_ image: PixelImage) -> Float {
        var total: Float = 0
        var count: Float = 0
        for y in stride(from: 0, to: image.height - 1, by: 7) {
            for x in stride(from: 0, to: image.width - 1, by: 7) {
                let i = (y * image.width + x) * 4
                let a = image.data[i + 1].magnitude.squareRoot()
                total += abs(a - image.data[i + 5].magnitude.squareRoot())
                total += abs(a - image.data[i + image.width * 4 + 1].magnitude.squareRoot())
                count += 1
            }
        }
        return total / max(count, 1)
    }
}

/// Smooths colour noise while keeping luminance detail.
func denoiseChroma(_ image: inout PixelImage, radius: Int) {
    let luma = image.luma()
    let w = image.width, h = image.height
    for channel in 0..<3 {
        var chroma = Plane(width: w, height: h)
        for i in 0..<(w * h) { chroma.v[i] = image.data[i * 4 + channel] - luma.v[i] }
        let small = chroma.downscaled(2).boxed(radius)
        image.data.withUnsafeMutableBufferPointer { p in
            parallelRows(h) { rows in
                for y in rows {
                    for x in 0..<w {
                        let c = small.sample(Float(x) / 2 - 0.25, Float(y) / 2 - 0.25)
                        p[(y * w + x) * 4 + channel] = max(0, luma.v[y * w + x] + c)
                    }
                }
            }
        }
    }
}
