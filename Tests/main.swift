import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL") \(name) \(detail)")
    if !ok { failures += 1 }
}

var seed: UInt64 = 7
func uniform() -> Float {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return Float(seed >> 40) / Float(1 << 24)
}
func gaussian() -> Float {
    (-2 * logf(max(uniform(), 1e-7))).squareRoot() * cosf(2 * Float.pi * uniform())
}

let W = 384, H = 288
// Random blocks at two scales give the aligner real texture.
var coarse = [Float](), fine = [Float]()
for _ in 0..<4000 { coarse.append(uniform()) }
for _ in 0..<20000 { fine.append(uniform()) }
func scene(_ x: Int, _ y: Int) -> Float {
    let a = coarse[((y + 64) / 24 * 53 + (x + 64) / 24) % 4000]
    let b = fine[((y + 64) / 5 * 131 + (x + 64) / 5) % 20000]
    return 0.02 + 0.14 * a + 0.05 * b
}

func frame(dx: Int = 0, dy: Int = 0, noise: Float = 0.012, gain: Float = 1,
           object: (Int, Int)? = nil) -> PixelImage {
    var image = PixelImage(width: W, height: H)
    for y in 0..<H {
        for x in 0..<W {
            var v = scene(x - dx, y - dy)
            if let o = object, x >= o.0, x < o.0 + 48, y >= o.1, y < o.1 + 48 { v = 0.75 }
            let value = min(max(v * gain + gaussian() * noise, 0), 1)
            for c in 0..<3 { image.data[(y * W + x) * 4 + c] = value }
            image.data[(y * W + x) * 4 + 3] = 1
        }
    }
    return image
}

func rmse(_ image: PixelImage, x0: Int = 24, y0: Int = 24, x1: Int = W - 24, y1: Int = H - 24) -> Float {
    var s: Float = 0, n: Float = 0
    for y in y0..<y1 {
        for x in x0..<x1 {
            let d = image.data[(y * W + x) * 4 + 1] - scene(x, y)
            s += d * d
            n += 1
        }
    }
    return (s / n).squareRoot()
}

func plane(_ image: PixelImage) -> Plane {
    var p = image.luma()
    for i in p.v.indices { p.v[i] = p.v[i].squareRoot() }
    return p
}

// Alignment
let motion = Aligner.align(Aligner.pyramid(plane(frame())), Aligner.pyramid(plane(frame(dx: 7, dy: -5))))
var good = 0, total = 0
for ty in 1..<(motion.rows - 1) {
    for tx in 1..<(motion.cols - 1) {
        total += 1
        let i = ty * motion.cols + tx
        if abs(motion.dx[i] - 7) <= 1 && abs(motion.dy[i] + 5) <= 1 { good += 1 }
    }
}
check(Float(good) / Float(total) > 0.85, "alignment recovers a shift", "\(good)/\(total)")

// Noise reduction with hand shake
let base = frame()
let merger = BurstMerger(reference: base)
for n in 1..<8 { merger.add(frame(dx: n % 3 * 3 - 3, dy: n % 2 * 4 - 2), gain: 1) }
let merged = merger.result()
check(rmse(merged) < rmse(base) * 0.6, "merge reduces noise", "\(rmse(base)) -> \(rmse(merged))")

// A moving object must not leave ghosts
let ghost = BurstMerger(reference: frame(object: (60, 100)))
for n in 1..<8 { ghost.add(frame(object: (60 + n * 30, 100)), gain: 1) }
let clean = ghost.result()
let trail = rmse(clean, x0: 160, y0: 108, x1: 300, y1: 140)
check(trail < 0.03, "no ghost trail", "\(trail)")

// Long exposure with clipped highlights
let bright = BurstMerger(reference: frame(object: (150, 100)))
let long = frame(gain: 6, object: (150, 100))
let ratio = bright.exposureRatio(of: long, fallback: 1)
check(abs(ratio - 6) < 0.8, "exposure ratio measured", "\(ratio)")
bright.add(long, gain: ratio)
let hdr = bright.result()
let highlight = hdr.data[((124 * W) + 174) * 4 + 1]
check(abs(highlight - 0.75) < 0.06, "clipped highlight keeps short exposure", "\(highlight)")
check(rmse(hdr, x0: 200, y0: 170) < rmse(base, x0: 200, y0: 170) * 0.6, "long frame cleans shadows")

// Tone mapping
var dim = PixelImage(width: W, height: H)
for y in 0..<H {
    for x in 0..<W {
        let v: Float = x < W / 2 ? 0.01 : 0.6
        for c in 0..<3 { dim.data[(y * W + x) * 4 + c] = v }
    }
}
let toned = Tone.map(dim, gain: 1.5)
let dark = toned.sdr.data[(144 * W + 60) * 4 + 1], light = toned.sdr.data[(144 * W + 320) * 4 + 1]
check(dark > 0.015, "shadows lifted", "\(dark)")
check(light > dark && light <= 1.0001, "highlights ordered and unclipped", "\(light)")
check(toned.sdr.data.allSatisfy { $0.isFinite }, "tone output finite")

// Skin smoothing
var face = PixelImage(width: 200, height: 260)
for y in 0..<260 {
    for x in 0..<200 {
        let n = gaussian() * 0.02
        let i = (y * 200 + x) * 4
        face.data[i] = 0.55 + n
        face.data[i + 1] = 0.30 + n
        face.data[i + 2] = 0.20 + n
    }
}
func roughness(_ image: PixelImage) -> Float {
    var s: Float = 0
    for y in 90..<170 {
        for x in 60..<140 { s += abs(image.data[(y * 200 + x) * 4] - image.data[(y * 200 + x + 1) * 4]) }
    }
    return s
}
let before = roughness(face)
Skin.smooth(&face, faces: [FaceBox(x: 40, y: 50, width: 120, height: 150)], strength: 0.8)
check(roughness(face) < before * 0.6, "skin smoothed", "\(before) -> \(roughness(face))")

// Speed on a 12 MP frame
let big = PixelImage(width: 4032, height: 3024)
let start = Date()
let speed = BurstMerger(reference: big)
speed.add(big, gain: 1)
_ = Tone.map(speed.result(), gain: 1)
print("12 MP: one merge plus tone map took \(Date().timeIntervalSince(start)) s in this VM")

exit(failures == 0 ? 0 : 1)
