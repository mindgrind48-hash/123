import Foundation

@inline(__always) func srgbEncode(_ x: Float) -> Float {
    x <= 0.0031308 ? 12.92 * x : 1.055 * powf(x, 1 / 2.4) - 0.055
}
@inline(__always) func srgbDecode(_ x: Float) -> Float {
    x <= 0.04045 ? x / 12.92 : powf((x + 0.055) / 1.055, 2.4)
}
@inline(__always) func shoulder(_ x: Float, _ knee: Float) -> Float {
    x <= knee ? x : knee + (1 - knee) * (1 - expf(-(x - knee) / (1 - knee)))
}

enum Tone {
    /// Exposure gain that restores (day) or lifts (night) the merged burst.
    static func autoGain(_ image: PixelImage, referenceBias: Float, night: Bool) -> Float {
        var total: Float = 0
        var count: Float = 0
        for i in stride(from: 0, to: image.width * image.height, by: 97) {
            total += logf(max(0, luminance(image.data[i * 4], image.data[i * 4 + 1], image.data[i * 4 + 2])) + 1e-4)
            count += 1
        }
        let key = expf(total / max(count, 1))
        let restore = powf(2, -referenceBias)
        if night { return min(max(0.16 / key, restore), 16) }
        return restore * min(max(0.16 / (key * restore), 0.8), 3)
    }

    private static func upsampled(_ p: Plane, to w: Int, _ h: Int) -> Plane {
        var out = Plane(width: w, height: h)
        let sx = Float(p.width) / Float(w), sy = Float(p.height) / Float(h)
        for y in 0..<h {
            for x in 0..<w {
                out.v[y * w + x] = p.sample((Float(x) + 0.5) * sx - 0.5, (Float(y) + 0.5) * sy - 0.5)
            }
        }
        return out
    }

    /// Multi-scale exposure fusion of several planes with per-pixel weights.
    private static func fuse(_ images: [Plane], _ weights: [Plane]) -> Plane {
        var levels = 1
        var side = min(images[0].width, images[0].height)
        while side > 16 { side /= 2; levels += 1 }
        var blended: [Plane] = []
        for (n, image) in images.enumerated() {
            var gauss = [image]
            var weight = [weights[n]]
            for _ in 1..<levels {
                gauss.append(gauss[gauss.count - 1].boxed(1).downscaled(2))
                weight.append(weight[weight.count - 1].boxed(1).downscaled(2))
            }
            for l in 0..<levels {
                var band = gauss[l]
                if l < levels - 1 {
                    let up = upsampled(gauss[l + 1], to: band.width, band.height)
                    for i in band.v.indices { band.v[i] -= up.v[i] }
                }
                for i in band.v.indices { band.v[i] *= weight[l].v[i] }
                if n == 0 {
                    blended.append(band)
                } else {
                    for i in band.v.indices { blended[l].v[i] += band.v[i] }
                }
            }
        }
        var result = blended[levels - 1]
        for l in stride(from: levels - 2, through: 0, by: -1) {
            var up = upsampled(result, to: blended[l].width, blended[l].height)
            for i in up.v.indices { up.v[i] += blended[l].v[i] }
            result = up
        }
        return result
    }

    /// Returns the display (SDR) rendition and the extended-range (HDR) one.
    static func map(_ image: PixelImage, gain: Float) -> (sdr: PixelImage, hdr: PixelImage) {
        let w = image.width, h = image.height
        let factor = max(1, max(w, h) / 960)
        let small = image.luma().downscaled(factor)

        var exposures: [Plane] = []
        var weights: [Plane] = []
        for stop in [Float(0.4), 1, 2.6] {
            var e = small
            var q = small
            for i in e.v.indices {
                let v = srgbEncode(shoulder(small.v[i] * gain * stop, 0.75))
                e.v[i] = v
                let d = v - 0.5
                q.v[i] = expf(-d * d / 0.1) + 1e-4
            }
            exposures.append(e)
            weights.append(q)
        }
        for i in small.v.indices {
            let total = weights[0].v[i] + weights[1].v[i] + weights[2].v[i]
            for n in 0..<3 { weights[n].v[i] /= total }
        }
        let fused = fuse(exposures, weights)

        // Gain map, refined with a guided filter so edges do not halo.
        var guide = small
        var target = small
        for i in small.v.indices {
            guide.v[i] = small.v[i].squareRoot()
            let wanted = srgbDecode(min(max(fused.v[i], 0), 1))
            target.v[i] = logf((wanted + 2e-4) / (small.v[i] + 2e-4 / gain))
        }
        let radius = max(2, max(small.width, small.height) / 60)
        var product = guide
        var square = guide
        for i in guide.v.indices {
            product.v[i] = guide.v[i] * target.v[i]
            square.v[i] = guide.v[i] * guide.v[i]
        }
        let meanI = guide.boxed(radius), meanP = target.boxed(radius)
        let meanIP = product.boxed(radius), meanII = square.boxed(radius)
        var a = guide
        var b = guide
        for i in guide.v.indices {
            let variance = meanII.v[i] - meanI.v[i] * meanI.v[i]
            a.v[i] = (meanIP.v[i] - meanI.v[i] * meanP.v[i]) / (variance + 0.002)
            b.v[i] = meanP.v[i] - a.v[i] * meanI.v[i]
        }
        a = a.boxed(radius)
        b = b.boxed(radius)

        var sdr = image
        var hdr = image
        sdr.data.withUnsafeMutableBufferPointer { s in
            hdr.data.withUnsafeMutableBufferPointer { d in
                parallelRows(h) { rows in
                    for y in rows {
                        let sy = (Float(y) + 0.5) * Float(small.height) / Float(h) - 0.5
                        for x in 0..<w {
                            let sx = (Float(x) + 0.5) * Float(small.width) / Float(w) - 0.5
                            let i = (y * w + x) * 4
                            var r = max(0, image.data[i]), g = max(0, image.data[i + 1]), bl = max(0, image.data[i + 2])
                            let l = luminance(r, g, bl)
                            var local = expf(a.sample(sx, sy) * l.squareRoot() + b.sample(sx, sy))
                            local = min(max(local, gain * 0.2), gain * 5)
                            let exposed = (r * gain, g * gain, bl * gain)
                            r *= local
                            g *= local
                            bl *= local
                            let peak = max(r, g, bl)
                            if peak > 0.9 {
                                let scale = shoulder(peak, 0.9) / peak
                                r *= scale
                                g *= scale
                                bl *= scale
                            }
                            s[i] = r
                            s[i + 1] = g
                            s[i + 2] = bl
                            // Highlights keep their headroom for HDR screens.
                            let bright = luminance(exposed.0, exposed.1, exposed.2)
                            if bright > 0.7, bright > luminance(r, g, bl) {
                                let scale = min(1, 4 / max(exposed.0, exposed.1, exposed.2))
                                d[i] = exposed.0 * scale
                                d[i + 1] = exposed.1 * scale
                                d[i + 2] = exposed.2 * scale
                            } else {
                                d[i] = r
                                d[i + 1] = g
                                d[i + 2] = bl
                            }
                        }
                    }
                }
            }
        }
        return (sdr, hdr)
    }
}
