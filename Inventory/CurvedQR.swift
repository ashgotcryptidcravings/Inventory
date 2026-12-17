import Accelerate
import CoreGraphics
import Foundation

/// Experimental, part of curved label mode. Reads a QR code on a thin tube from a
/// single frame. The three corner squares and the dotted timing lines have known
/// shapes, so they show the tube's tilt, width and curve. Each module is then
/// sampled where it really is and redrawn flat for the normal decoder, which
/// still checks the whole symbol. The corner squares and timing lines are the
/// same on every QR code and are drawn as they must be. Every data module comes
/// from the picture.
enum CurvedQR {
    /// A square grayscale patch around something that looks like a 2D code.
    struct Patch {
        static let side = 480
        let pixels: [UInt8]
        /// 1 where darker than the surroundings.
        let ink: [UInt8]

        init(_ pixels: [UInt8]) {
            precondition(pixels.count == Self.side * Self.side)
            self.pixels = pixels
            let side = Self.side
            var mean = [UInt8](repeating: 0, count: pixels.count), source = pixels
            source.withUnsafeMutableBytes { from in
                mean.withUnsafeMutableBytes { to in
                    var a = vImage_Buffer(data: from.baseAddress, height: UInt(side), width: UInt(side), rowBytes: side)
                    var b = vImage_Buffer(data: to.baseAddress, height: UInt(side), width: UInt(side), rowBytes: side)
                    vImageBoxConvolve_Planar8(&a, &b, nil, 0, 0, 71, 71, 0, vImage_Flags(kvImageEdgeExtend))
                }
            }
            let n = vDSP_Length(pixels.count)
            var a = [Float](repeating: 0, count: pixels.count), b = a, marks = pixels
            vDSP_vfltu8(pixels, 1, &a, 1, n)
            vDSP_vfltu8(mean, 1, &b, 1, n)
            vDSP_vsub(a, 1, b, 1, &a, 1, n)   // how much darker
            var level: Float = 6, half: Float = 0.5
            vDSP_vlim(a, 1, &level, &half, &a, 1, n)
            vDSP_vsadd(a, 1, &half, &a, 1, n)
            vDSP_vfixu8(a, 1, &marks, 1, n)
            ink = marks
        }

        @inline(__always) func value(_ x: Double, _ y: Double) -> Double {
            let side = Self.side
            guard x >= 0, y >= 0, x < Double(side - 1), y < Double(side - 1) else { return 0 }
            let i = Int(x), j = Int(y), fx = x - Double(i), fy = y - Double(j), at = j * side + i
            return pixels.withUnsafeBufferPointer { p in
                let top = Double(p[at]) * (1 - fx) + Double(p[at + 1]) * fx
                let low = Double(p[at + side]) * (1 - fx) + Double(p[at + side + 1]) * fx
                return top * (1 - fy) + low * fy
            }
        }
    }

    // MARK: Where to look

    /// The busiest spots with edges in both directions, anywhere in the frame.
    /// Plain bars, wood grain and cables only have edges one way.
    static func patches(_ luma: LumaPlane, limit: Int = 2) -> [Patch] {
        spots(luma, limit: limit).compactMap { cut(luma, $0.x, $0.y, $0.size) }
    }

    /// Center and size in frame pixels.
    struct Spot { let x: Double, y: Double, size: Double }

    static func spots(_ luma: LumaPlane, limit: Int) -> [Spot] {
        let shrink = max(1, Double(max(luma.width, luma.height)) / 960)
        let w = Int(Double(luma.width) / shrink), h = Int(Double(luma.height) / shrink)
        guard w >= 200, h >= 200 else { return [] }
        var small = [UInt8](repeating: 0, count: w * h)
        small.withUnsafeMutableBytes { out in
            var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: luma.base), height: UInt(luma.height),
                                     width: UInt(luma.width), rowBytes: luma.rowBytes)
            var to = vImage_Buffer(data: out.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w)
            vImageScale_Planar8(&from, &to, nil, 0)
        }
        var values = [Float](repeating: 0, count: w * h)
        vDSP_vfltu8(small, 1, &values, 1, vDSP_Length(w * h))
        func busy(_ offset: Int) -> [Float] {
            var change = [Float](repeating: 0, count: w * h), bytes = small, smooth = small
            values.withUnsafeBufferPointer { v in
                vDSP_vsub(v.baseAddress!, 1, v.baseAddress! + offset, 1, &change, 1, vDSP_Length(w * h - offset))
            }
            vDSP_vabs(change, 1, &change, 1, vDSP_Length(w * h))
            vDSP_vfixu8(change, 1, &bytes, 1, vDSP_Length(w * h))
            bytes.withUnsafeMutableBytes { a in
                smooth.withUnsafeMutableBytes { b in
                    var from = vImage_Buffer(data: a.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w)
                    var to = vImage_Buffer(data: b.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w)
                    vImageBoxConvolve_Planar8(&from, &to, nil, 0, 0, 41, 41, 0, vImage_Flags(kvImageEdgeExtend))
                }
            }
            vDSP_vfltu8(smooth, 1, &change, 1, vDSP_Length(w * h))
            return change
        }
        var map = [Float](repeating: 0, count: w * h)
        vDSP_vmin(busy(2), 1, busy(2 * w), 1, &map, 1, vDSP_Length(w * h))

        var found = [Spot]()
        for _ in 0..<limit {
            var peak: Float = 0, at: vDSP_Length = 0
            vDSP_maxvi(map, 1, &peak, &at, vDSP_Length(w * h))
            guard peak >= 10 else { break }
            let px = Int(at) % w, py = Int(at) / w
            func extent(_ dx: Int, _ dy: Int) -> Int {
                var n = 0
                while n < 230, (0..<w).contains(px + dx * (n + 1)), (0..<h).contains(py + dy * (n + 1)),
                      map[(py + dy * (n + 1)) * w + px + dx * (n + 1)] > peak * 0.45 { n += 1 }
                return n
            }
            let left = extent(-1, 0), right = extent(1, 0), up = extent(0, -1), down = extent(0, 1)
            let size = min(Double(min(w, h)), max(110, Double(max(left + right, up + down)) * 1.45))
            let cx = Double(px) + Double(right - left) / 2, cy = Double(py) + Double(down - up) / 2
            found.append(Spot(x: cx * shrink, y: cy * shrink, size: size * shrink))
            let clear = Int(size / 2)
            for y in max(0, Int(cy) - clear)..<min(h, Int(cy) + clear) {
                let from = max(0, Int(cx) - clear), to = min(w, Int(cx) + clear)
                if from < to { map.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress! + y * w + from, 1, vDSP_Length(to - from)) } }
            }
        }
        return found
    }

    static func cut(_ luma: LumaPlane, _ cx: Double, _ cy: Double, _ size: Double) -> Patch? {
        let span = min(Int(size), luma.width, luma.height)
        let x = max(0, min(luma.width - span, Int(cx) - span / 2)), y = max(0, min(luma.height - span, Int(cy) - span / 2))
        var pixels = [UInt8](repeating: 0, count: Patch.side * Patch.side)
        let done = pixels.withUnsafeMutableBytes { out -> Bool in
            var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: luma.base + y * luma.rowBytes + x), height: UInt(span),
                                     width: UInt(span), rowBytes: luma.rowBytes)
            var to = vImage_Buffer(data: out.baseAddress, height: UInt(Patch.side), width: UInt(Patch.side), rowBytes: Patch.side)
            return vImageScale_Planar8(&from, &to, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
        }
        return done ? Patch(pixels) : nil
    }

    // MARK: Corner squares

    struct Corner {
        var x: Double, y: Double
        /// Widths of the solid center through 16 directions, half a turn.
        var widths: [Double]
        var clear: Int

        func width(along angle: Double) -> Double {
            let place = (angle / .pi * 16).truncatingRemainder(dividingBy: 16), at = place < 0 ? place + 16 : place
            let i = Int(at) % 16, part = at - at.rounded(.down)
            return widths[i] * (1 - part) + widths[(i + 1) % 16] * part
        }
    }

    private static let rays = (0..<32).map { (cos(Double($0) * .pi / 16), sin(Double($0) * .pi / 16)) }

    /// Solid squares inside a light ring inside something dark. The outer ring is
    /// often cut off by the tube's edge, so it only has to show most of the way.
    static func corners(_ patch: Patch) -> [Corner] {
        let side = Patch.side
        var found = [Corner]()
        patch.ink.withUnsafeBufferPointer { ink in
            @inline(__always) func dark(_ x: Double, _ y: Double) -> Bool? {
                let i = Int(x), j = Int(y)
                return (0..<side).contains(i) && (0..<side).contains(j) ? ink[j * side + i] == 1 : nil
            }
            func look(_ x: Double, _ y: Double) -> Corner? {
                var inner = [Double](), good = 0
                for (dx, dy) in rays {
                    var n = 0.0
                    while n < 60, dark(x + dx * n, y + dy * n) == true { n += 1 }
                    guard n >= 3, n < 60 else { return nil }
                    inner.append(n)
                    let from = n
                    while n < from + 50, dark(x + dx * n, y + dy * n) == false { n += 1 }
                    let gap = (n - from) / from
                    if gap > 0.25, gap < 1.35, dark(x + dx * n, y + dy * n) == true, dark(x + dx * (n + 2), y + dy * (n + 2)) == true { good += 1 }
                }
                guard good >= 21 else { return nil }
                var cx = 0.0, cy = 0.0
                for i in 0..<16 {
                    cx += (inner[i] - inner[i + 16]) * rays[i].0
                    cy += (inner[i] - inner[i + 16]) * rays[i].1
                }
                return Corner(x: x + cx / 16, y: y + cy / 16, widths: (0..<16).map { inner[$0] + inner[$0 + 16] }, clear: good)
            }
            for y in stride(from: 6, to: side - 6, by: 4) {
                var x = 0
                let row = y * side
                while x < side {
                    if ink[row + x] == 0 { x += 1; continue }
                    let began = x
                    while x < side, ink[row + x] == 1 { x += 1 }
                    guard (7...110).contains(x - began), began > 0, x < side else { continue }
                    let middle = Double(began + x) / 2
                    if found.contains(where: { hypot($0.x - middle, $0.y - Double(y)) < $0.widths.min()! / 2 }) { continue }
                    guard let first = look(middle, Double(y)), let second = look(first.x, first.y) else { continue }
                    // A square stays roughly as tall as it is wide.
                    guard second.widths.max()! / second.widths.min()! < 4 else { continue }
                    if !found.contains(where: { hypot($0.x - second.x, $0.y - second.y) < 8 }) { found.append(second) }
                }
            }
        }
        return Array(found.sorted { $0.clear > $1.clear }.prefix(6))
    }

    // MARK: Fitting the tube

    /// Where a module sits in the patch, for a code whose columns run around a tube.
    private struct Tube {
        /// x, y of the first corner's center, axis angle, skew, module size, radius,
        /// angle of that corner from the front, sag of the rows, widening.
        var p: [Double]
        let count: Int
        /// The tube runs along the code's rows instead.
        let turned: Bool

        func point(_ column: Double, _ row: Double) -> (Double, Double) {
            let around = (turned ? row : column) - 3, along = (turned ? column : row) - 3
            let angle = p[6] + around * p[4] / p[5]
            let grow = 1 + p[8] * along / Double(count)
            let u = p[5] * (sin(angle) - sin(p[6])) * grow
            let v = along * p[4] + p[7] * p[5] * (cos(p[6]) - cos(angle))
            // With the axis pointing down, around points right, or the other way
            // when the code is turned, since the picture isn't mirrored.
            let side = (turned ? 1.0 : -1.0) * .pi / 2
            return (p[0] + v * cos(p[2]) + u * cos(p[2] + side + p[3]), p[1] + v * sin(p[2]) + u * sin(p[2] + side + p[3]))
        }
    }

    /// Modules every QR code of this size has: corners, their borders, timing
    /// lines and the last alignment square.
    private static func known(_ n: Int) -> [(column: Double, row: Double, dark: Bool)] {
        var list = [(column: Double, row: Double, dark: Bool)]()
        for (ox, oy) in [(0, 0), (n - 7, 0), (0, n - 7)] {
            for y in -1...7 { for x in -1...7 where (0..<n).contains(ox + x) && (0..<n).contains(oy + y) {
                let ring = max(abs(x - 3), abs(y - 3))
                list.append((Double(ox + x), Double(oy + y), ring == 3 || ring <= 1))
            } }
        }
        for i in 8..<(n - 8) {
            list.append((Double(i), 6, i % 2 == 0))
            list.append((6, Double(i), i % 2 == 0))
        }
        if n > 21 {
            for y in -2...2 { for x in -2...2 { list.append((Double(n - 7 + x), Double(n - 7 + y), max(abs(x), abs(y)) != 1)) } }
        }
        return list
    }

    /// How well the known modules match, up to 1. With `all`, also how crisp every
    /// module is: centers that slip onto edges turn gray. That settles the corner
    /// without a square, which the known modules say nothing about.
    private static func score(_ tube: Tube, _ modules: [(column: Double, row: Double, dark: Bool)], _ patch: Patch, all: Bool = false) -> Double {
        var sum = 0.0, squares = 0.0, product = 0.0, darkCount = 0.0
        for module in modules {
            let at = tube.point(module.column, module.row)
            let value = patch.value(at.0, at.1)
            sum += value; squares += value * value
            if module.dark { product += value; darkCount += 1 }
        }
        let n = Double(modules.count), variance = squares / n - (sum / n) * (sum / n), share = darkCount / n
        guard variance > 40 else { return -1 }
        // Skew and widening are small in any real view. Ask for evidence.
        let match = (sum / n * share - product / n) / (variance * share * (1 - share)).squareRoot()
            - 3 * (tube.p[3] * tube.p[3] + tube.p[8] * tube.p[8])
        guard all else { return match }
        var total = 0.0, spread = 0.0
        for row in 0..<tube.count { for column in 0..<tube.count {
            let at = tube.point(Double(column), Double(row)), value = patch.value(at.0, at.1)
            total += value; spread += value * value
        } }
        let cells = Double(tube.count * tube.count)
        return match + (max(0, spread / cells - (total / cells) * (total / cells)) / variance).squareRoot()
    }

    private static func refine(_ start: Tube, _ modules: [(column: Double, row: Double, dark: Bool)], _ patch: Patch, rounds: Int, all: Bool = false) -> (Tube, Double) {
        var tube = start, best = score(start, modules, patch, all: all)
        let m = start.p[4]
        var steps = [m * 0.5, m * 0.5, 0.03, 0.03, m * 0.015, start.p[5] * 0.08, 0.1, 0.1, 0.04]
        if all { steps = steps.map { $0 * 0.4 } }
        for _ in 0..<rounds {
            for i in steps.indices {
                var improved = false
                for sign in [1.0, -1.0] {
                    var trial = tube
                    trial.p[i] += steps[i] * sign
                    guard trial.p[5] > m * 4, abs(trial.p[6]) < 1.45 else { continue }
                    let value = score(trial, modules, patch, all: all)
                    if value > best { best = value; tube = trial; improved = true; break }
                }
                steps[i] *= improved ? 1.15 : 0.6
            }
        }
        return (tube, best)
    }

    /// Flat, clean pictures of the code to try, best fit first. Usually none.
    static func flattened(_ patch: Patch) -> [CGImage] {
        let corners = self.corners(patch)
        guard corners.count >= 3 else { return [] }
        var fits = [(Tube, Double)]()
        for a in 0..<corners.count { for b in (a + 1)..<corners.count { for c in (b + 1)..<corners.count {
            guard let fit = fit([corners[a], corners[b], corners[c]], patch) else { continue }
            fits.append(fit)
        } } }
        return fits.sorted { $0.1 > $1.1 }.prefix(2).filter { $0.1 > 0.72 }.flatMap { fit, _ -> [CGImage] in
            redraw(refine(fit, known(fit.count), patch, rounds: 9, all: true).0, patch)
        }
    }

    private static func fit(_ three: [Corner], _ patch: Patch) -> (Tube, Double)? {
        // The first corner is the one nearest a right angle.
        func square(_ i: Int) -> Double {
            let o = three[i], p = three[(i + 1) % 3], q = three[(i + 2) % 3]
            let a = (p.x - o.x, p.y - o.y), b = (q.x - o.x, q.y - o.y)
            return abs(a.0 * b.0 + a.1 * b.1) / max(1, hypot(a.0, a.1) * hypot(b.0, b.1))
        }
        let first = (0..<3).min { square($0) < square($1) }!
        guard square(first) < 0.5 else { return nil }
        let o = three[first]
        var right = three[(first + 1) % 3], below = three[(first + 2) % 3]
        if (right.x - o.x) * (below.y - o.y) - (right.y - o.y) * (below.x - o.x) < 0 { swap(&right, &below) }

        var best: (Tube, Double)?
        for turned in [false, true] {
            let end = turned ? right : below, across = turned ? below : right
            let length = hypot(end.x - o.x, end.y - o.y), width = hypot(across.x - o.x, across.y - o.y)
            let axis = atan2(end.y - o.y, end.x - o.x)
            // The length along the tube isn't shortened, so it gives the size.
            let guess = length / ((o.width(along: axis) + end.width(along: axis)) / 6) + 7
            let nearest = 17 + 4 * max(1, Int(((guess - 17) / 4).rounded()))
            for count in [nearest, nearest + 4, nearest - 4] where (21...57).contains(count) {
                let m = length / Double(count - 7), ratio = min(0.998, width / length)
                guard ratio > 0.45 else { continue }
                // sin(a) / a = ratio gives half the angle between the corners.
                var low = 0.02, high = 2.2
                for _ in 0..<30 { let a = (low + high) / 2; if sin(a) / a > ratio { low = a } else { high = a } }
                let modules = known(count)
                var starts = [(Tube, Double)]()
                for lean in [-0.3, 0, 0.3] { for sag in [-0.3, 0, 0.3] {
                    let tube = Tube(p: [o.x, o.y, axis, 0, m, length / (2 * low), -low + lean, sag, 0], count: count, turned: turned)
                    starts.append((tube, score(tube, modules, patch)))
                } }
                for start in starts.sorted(by: { $0.1 > $1.1 }).prefix(2) where start.1 > 0.2 {
                    let quick = refine(start.0, modules, patch, rounds: 5)
                    guard quick.1 > 0.45, quick.1 > (best?.1 ?? 0) - 0.1 else { continue }
                    let full = refine(quick.0, modules, patch, rounds: 12)
                    if full.1 > best?.1 ?? 0 { best = full }
                }
            }
        }
        return best
    }

    /// Samples each module in place. Two ways of telling dark from light, since
    /// glare and the tube's dark edges can mislead either one.
    private static func redraw(_ tube: Tube, _ patch: Patch) -> [CGImage] {
        let n = tube.count
        var values = [Double](repeating: 0, count: n * n)
        for row in 0..<n { for column in 0..<n {
            var sum = 0.0
            for (dx, dy, weight) in [(0.0, 0.0, 2.0), (-0.22, 0, 1), (0.22, 0, 1), (0, -0.22, 1), (0, 0.22, 1)] {
                let at = tube.point(Double(column) + dx, Double(row) + dy)
                sum += patch.value(at.0, at.1) * weight
            }
            values[row * n + column] = sum / 6
        } }
        let fixed = Dictionary(known(n).map { (Int($0.row) * n + Int($0.column), $0.dark) }, uniquingKeysWith: { a, _ in a })
        func image(_ reach: Int, _ level: ([Double]) -> Double) -> CGImage? {
            let scale = 6, quiet = 4, side = (n + quiet * 2) * scale
            var pixels = [UInt8](repeating: 255, count: side * side)
            for row in 0..<n { for column in 0..<n {
                var near = [Double]()
                for y in max(0, row - reach)...min(n - 1, row + reach) {
                    for x in max(0, column - reach)...min(n - 1, column + reach) { near.append(values[y * n + x]) }
                }
                guard fixed[row * n + column] ?? (values[row * n + column] < level(near)) else { continue }
                for y in 0..<scale { for x in 0..<scale {
                    pixels[((row + quiet) * scale + y) * side + (column + quiet) * scale + x] = 0
                } }
            } }
            return WrapScan.image((pixels, side, side))
        }
        return [image(3) { ($0.max()! + $0.min()!) / 2 }, image(4) { $0.reduce(0, +) / Double($0.count) }].compactMap { $0 }
    }
}
