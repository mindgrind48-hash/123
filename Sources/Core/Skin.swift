import Foundation

/// Face rectangle in pixels, origin at the top left.
struct FaceBox {
    var x: Float
    var y: Float
    var width: Float
    var height: Float
}

/// Edge-preserving skin smoothing limited to skin-coloured pixels around faces.
enum Skin {
    static func isSkin(_ r: Float, _ g: Float, _ b: Float) -> Float {
        // Soft window in gamma-encoded Cb/Cr.
        let y = 0.299 * r + 0.587 * g + 0.114 * b
        let cb = (b - y) * 0.564, cr = (r - y) * 0.713
        func window(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
            min(max((v - lo) / 0.03, 0), 1) * min(max((hi - v) / 0.03, 0), 1)
        }
        return window(cb, -0.22, 0.01) * window(cr, 0.0, 0.22)
    }

    static func smooth(_ image: inout PixelImage, faces: [FaceBox], strength: Float) {
        for face in faces where strength > 0 {
            smooth(&image, face: face, strength: min(strength, 1))
        }
    }

    private static func smooth(_ image: inout PixelImage, face: FaceBox, strength: Float) {
        let x0 = max(0, Int(face.x - face.width * 0.3))
        let x1 = min(image.width, Int(face.x + face.width * 1.3))
        let y0 = max(0, Int(face.y - face.height * 0.35))
        let y1 = min(image.height, Int(face.y + face.height * 1.6))
        let w = x1 - x0, h = y1 - y0
        guard w > 8, h > 8 else { return }

        var channels = [Plane](repeating: Plane(width: w, height: h), count: 3)
        var mask = Plane(width: w, height: h)
        let cx = face.x + face.width / 2, cy = face.y + face.height * 0.58
        for y in 0..<h {
            for x in 0..<w {
                let i = ((y + y0) * image.width + x + x0) * 4
                var p = [Float](repeating: 0, count: 3)
                for c in 0..<3 {
                    p[c] = srgbEncode(min(max(image.data[i + c], 0), 1))
                    channels[c].v[y * w + x] = p[c]
                }
                let dx = (Float(x + x0) - cx) / (face.width * 0.72)
                let dy = (Float(y + y0) - cy) / (face.height * 0.95)
                let inside = min(max((1.15 - (dx * dx + dy * dy).squareRoot()) / 0.3, 0), 1)
                mask.v[y * w + x] = inside * isSkin(p[0], p[1], p[2])
            }
        }
        let feather = max(1, Int(face.width * 0.015))
        mask = mask.boxed(feather)

        let radius = max(2, Int(face.width * 0.035))
        let fine = max(1, radius / 6)
        for c in 0..<3 {
            let p = channels[c]
            var square = p
            for i in p.v.indices { square.v[i] = p.v[i] * p.v[i] }
            let mean = p.boxed(radius), meanSquare = square.boxed(radius)
            var a = p
            var b = p
            for i in p.v.indices {
                let variance = max(0, meanSquare.v[i] - mean.v[i] * mean.v[i])
                a.v[i] = variance / (variance + 0.004)
                b.v[i] = mean.v[i] * (1 - a.v[i])
            }
            a = a.boxed(radius)
            b = b.boxed(radius)
            let detail = p.boxed(fine)
            for y in 0..<h {
                for x in 0..<w {
                    let k = y * w + x
                    let amount = mask.v[k] * strength
                    if amount <= 0 { continue }
                    // Keep some pore texture so skin does not look like plastic.
                    let keep = 0.55 * (1 - strength * 0.6)
                    let soft = a.v[k] * p.v[k] + b.v[k] + keep * (p.v[k] - detail.v[k])
                    let value = p.v[k] + (soft - p.v[k]) * amount
                    image.data[((y + y0) * image.width + x + x0) * 4 + c] = srgbDecode(min(max(value, 0), 1))
                }
            }
        }
    }
}
