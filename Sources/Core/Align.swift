import Foundation

/// Per-tile displacement: frame(x + dx, y + dy) matches reference(x, y).
struct Motion {
    let tile: Int
    let cols: Int
    let rows: Int
    var dx: [Int]
    var dy: [Int]

    init(tile: Int, cols: Int, rows: Int) {
        self.tile = tile
        self.cols = cols
        self.rows = rows
        dx = [Int](repeating: 0, count: cols * rows)
        dy = [Int](repeating: 0, count: cols * rows)
    }

    /// Smoothly interpolated displacement at a pixel.
    func offset(_ x: Int, _ y: Int) -> (Int, Int) {
        let fx = min(max((Float(x) - Float(tile) / 2) / Float(tile), 0), Float(cols - 1))
        let fy = min(max((Float(y) - Float(tile) / 2) / Float(tile), 0), Float(rows - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, cols - 1), y1 = min(y0 + 1, rows - 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        func mix(_ a: [Int]) -> Int {
            let top = Float(a[y0 * cols + x0]) * (1 - tx) + Float(a[y0 * cols + x1]) * tx
            let bottom = Float(a[y1 * cols + x0]) * (1 - tx) + Float(a[y1 * cols + x1]) * tx
            return Int((top * (1 - ty) + bottom * ty).rounded())
        }
        return (mix(dx), mix(dy))
    }
}

/// Coarse-to-fine block matching on perceptual (square-root) luminance.
enum Aligner {
    static func pyramid(_ base: Plane) -> [Plane] {
        var levels = [base]
        while levels.count < 5, min(levels[levels.count - 1].width, levels[levels.count - 1].height) >= 64 {
            levels.append(levels[levels.count - 1].downscaled(2))
        }
        return levels
    }

    static func align(_ reference: [Plane], _ frame: [Plane]) -> Motion {
        var coarse: Motion?
        for level in stride(from: reference.count - 1, through: 0, by: -1) {
            let r = reference[level], f = frame[level]
            let tile = level == 0 ? 32 : 16
            var motion = Motion(tile: tile, cols: (r.width + tile - 1) / tile,
                                rows: (r.height + tile - 1) / tile)
            let cols = motion.cols, rows = motion.rows
            var foundX = motion.dx, foundY = motion.dy
            let previous = coarse
            let radius = previous == nil ? 4 : (level == 0 ? 1 : 2)
            let step = level == 0 ? 2 : 1
            r.v.withUnsafeBufferPointer { rp in
                f.v.withUnsafeBufferPointer { fp in
                    foundX.withUnsafeMutableBufferPointer { outX in
                        foundY.withUnsafeMutableBufferPointer { outY in
                            parallelRows(rows) { range in
                                for ty in range {
                                    for tx in 0..<cols {
                                        func cost(_ ox: Int, _ oy: Int) -> Float {
                                            var sum: Float = 0
                                            var n: Float = 0
                                            for y in stride(from: ty * tile, to: min((ty + 1) * tile, r.height), by: step) {
                                                let fy = min(max(y + oy, 0), f.height - 1) * f.width
                                                for x in stride(from: tx * tile, to: min((tx + 1) * tile, r.width), by: step) {
                                                    sum += abs(rp[y * r.width + x] - fp[fy + min(max(x + ox, 0), f.width - 1)])
                                                    n += 1
                                                }
                                            }
                                            // Flat areas should prefer little motion.
                                            return sum / max(n, 1) + 0.0002 * Float(abs(ox) + abs(oy))
                                        }
                                        var best = (x: 0, y: 0)
                                        var bestCost = cost(0, 0)
                                        func consider(_ ox: Int, _ oy: Int) {
                                            let c = cost(ox, oy)
                                            if c < bestCost { bestCost = c; best = (ox, oy) }
                                        }
                                        if let p = previous {
                                            let px = min((tx * tile + tile / 2) / 2 / p.tile, p.cols - 1)
                                            let py = min((ty * tile + tile / 2) / 2 / p.tile, p.rows - 1)
                                            for (nx, ny) in [(0, 0), (-1, 0), (1, 0), (0, -1), (0, 1)] {
                                                let i = min(max(py + ny, 0), p.rows - 1) * p.cols + min(max(px + nx, 0), p.cols - 1)
                                                consider(p.dx[i] * 2, p.dy[i] * 2)
                                            }
                                        }
                                        let centre = best
                                        for oy in -radius...radius {
                                            for ox in -radius...radius { consider(centre.x + ox, centre.y + oy) }
                                        }
                                        outX[ty * cols + tx] = best.x
                                        outY[ty * cols + tx] = best.y
                                    }
                                }
                            }
                        }
                    }
                }
            }
            motion.dx = foundX
            motion.dy = foundY
            coarse = motion
        }
        return coarse!
    }
}
