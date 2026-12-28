import Foundation

/// Linear-light RGBA float image, row 0 at the top.
struct PixelImage {
    let width: Int
    let height: Int
    var data: [Float]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        data = [Float](repeating: 0, count: width * height * 4)
    }
}

struct Plane {
    let width: Int
    let height: Int
    var v: [Float]

    init(width: Int, height: Int, fill: Float = 0) {
        self.width = width
        self.height = height
        v = [Float](repeating: fill, count: width * height)
    }

    /// Box-average downscale by an integer factor.
    func downscaled(_ f: Int) -> Plane {
        var out = Plane(width: max(1, width / f), height: max(1, height / f))
        let ow = out.width, w = width, h = height
        v.withUnsafeBufferPointer { src in
            out.v.withUnsafeMutableBufferPointer { dst in
                parallelRows(dst.count / ow) { rows in
                    for y in rows {
                        for x in 0..<ow {
                            var s: Float = 0
                            for j in 0..<f {
                                let row = min(y * f + j, h - 1) * w
                                for i in 0..<f { s += src[row + min(x * f + i, w - 1)] }
                            }
                            dst[y * ow + x] = s / Float(f * f)
                        }
                    }
                }
            }
        }
        return out
    }

    /// Bilinear sample at continuous pixel coordinates.
    @inline(__always)
    func sample(_ x: Float, _ y: Float) -> Float {
        let cx = min(max(x, 0), Float(width - 1)), cy = min(max(y, 0), Float(height - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let tx = cx - Float(x0), ty = cy - Float(y0)
        let a = v[y0 * width + x0] * (1 - tx) + v[y0 * width + x1] * tx
        let b = v[y1 * width + x0] * (1 - tx) + v[y1 * width + x1] * tx
        return a * (1 - ty) + b * ty
    }

    /// Mean over a (2r+1) square window, using running sums.
    func boxed(_ r: Int) -> Plane {
        var tmp = Plane(width: width, height: height)
        var out = Plane(width: width, height: height)
        let w = width, h = height
        v.withUnsafeBufferPointer { src in
            tmp.v.withUnsafeMutableBufferPointer { dst in
                parallelRows(h) { rows in
                    for y in rows {
                        let base = y * w
                        var s: Float = 0
                        for i in -r...r { s += src[base + min(max(i, 0), w - 1)] }
                        for x in 0..<w {
                            dst[base + x] = s / Float(2 * r + 1)
                            s += src[base + min(x + r + 1, w - 1)] - src[base + max(x - r, 0)]
                        }
                    }
                }
            }
        }
        tmp.v.withUnsafeBufferPointer { src in
            out.v.withUnsafeMutableBufferPointer { dst in
                parallelRows(w) { columns in
                    for x in columns {
                        var s: Float = 0
                        for i in -r...r { s += src[min(max(i, 0), h - 1) * w + x] }
                        for y in 0..<h {
                            dst[y * w + x] = s / Float(2 * r + 1)
                            s += src[min(y + r + 1, h - 1) * w + x] - src[max(y - r, 0) * w + x]
                        }
                    }
                }
            }
        }
        return out
    }
}

func parallelRows(_ count: Int, _ body: (Range<Int>) -> Void) {
    let chunks = max(1, min(count, ProcessInfo.processInfo.activeProcessorCount * 3))
    DispatchQueue.concurrentPerform(iterations: chunks) { i in
        let from = count * i / chunks, to = count * (i + 1) / chunks
        if from < to { body(from..<to) }
    }
}

@inline(__always)
func luminance(_ r: Float, _ g: Float, _ b: Float) -> Float {
    0.23 * r + 0.69 * g + 0.08 * b
}

extension PixelImage {
    func luma() -> Plane {
        var out = Plane(width: width, height: height)
        let w = width
        data.withUnsafeBufferPointer { src in
            out.v.withUnsafeMutableBufferPointer { dst in
                parallelRows(height) { rows in
                    for i in (rows.lowerBound * w)..<(rows.upperBound * w) {
                        dst[i] = max(0, luminance(src[i * 4], src[i * 4 + 1], src[i * 4 + 2]))
                    }
                }
            }
        }
        return out
    }
}
