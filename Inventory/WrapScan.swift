import Accelerate
import CoreGraphics
import CoreVideo
import Foundation

/// Experimental, off by default. Reads a code that wraps around a can or bottle
/// while the item turns in front of a still camera. Center crops are tracked,
/// unrolled onto a flat strip and handed to the normal decoder, which still has
/// to read a complete symbol. Only camera pixels are combined, never digits, and
/// an unrolled strip is never fed back in as a view.
///
/// The per-pixel work uses Accelerate. Plain Swift loops here took 300 to 500 ms
/// a frame in an unoptimized build on the Intel Mac, too slow to track anything.
struct WrapScan {
    /// What to tell the person holding the item.
    enum Guide: Equatable {
        case idle
        case turning(progress: Double)
        case slower
        case steady
    }

    /// A square luminance crop, about a third of the frame. Never a capture buffer.
    struct Crop {
        static let side = 320
        let pixels: [UInt8]

        init(_ pixels: [UInt8]) {
            precondition(pixels.count == Self.side * Self.side)
            self.pixels = pixels
        }

        /// Around one object instead of the middle, scaled so a thin tube and a wide
        /// can look about the same size to the tracker.
        init?(_ luma: LumaPlane, x: Double, y: Double, size: Double) {
            let span = min(max(Int(size), 120), luma.width, luma.height), side = Self.side
            let left = max(0, min(luma.width - span, Int(x) - span / 2)), top = max(0, min(luma.height - span, Int(y) - span / 2))
            var bytes = [UInt8](repeating: 0, count: side * side)
            let done = bytes.withUnsafeMutableBytes { out -> Bool in
                var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: luma.base + top * luma.rowBytes + left),
                                           height: UInt(span), width: UInt(span), rowBytes: luma.rowBytes)
                var target = vImage_Buffer(data: out.baseAddress, height: UInt(side), width: UInt(side), rowBytes: side)
                return vImageScale_Planar8(&source, &target, nil, 0) == kvImageNoError
            }
            guard done else { return nil }
            pixels = bytes
        }

        /// 4K frames are averaged down so a can's curve still fits the crop.
        init?(_ luma: LumaPlane) {
            let factor = max(1, min(luma.width, luma.height) / 900), side = Self.side
            guard luma.width >= side * factor, luma.height >= side * factor else { return nil }
            let left = (luma.width - side * factor) / 2, top = (luma.height - side * factor) / 2
            var bytes = [UInt8](repeating: 0, count: side * side)
            let done = bytes.withUnsafeMutableBytes { out -> Bool in
                var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: luma.base + top * luma.rowBytes + left),
                                           height: UInt(side * factor), width: UInt(side * factor), rowBytes: luma.rowBytes)
                var target = vImage_Buffer(data: out.baseAddress, height: UInt(side), width: UInt(side), rowBytes: side)
                if factor == 1 { return vImageCopyBuffer(&source, &target, 1, 0) == kvImageNoError }
                return vImageScale_Planar8(&source, &target, nil, 0) == kvImageNoError
            }
            guard done else { return nil }
            pixels = bytes
        }

        fileprivate var floats: [Float] {
            var output = [Float](repeating: 0, count: pixels.count)
            vDSP_vfltu8(pixels, 1, &output, 1, vDSP_Length(pixels.count))
            return output
        }

        /// An upright can is sideways in a portrait iPhone's frames.
        var transposed: Crop {
            let side = vDSP_Length(Self.side)
            var turned = [Float](repeating: 0, count: pixels.count), bytes = pixels
            vDSP_mtrans(floats, 1, &turned, 1, side, side)
            vDSP_vfixu8(turned, 1, &bytes, 1, vDSP_Length(pixels.count))
            return Crop(bytes)
        }

        /// Mean squared difference near the center. Squared, because blur spreads
        /// an edge out without changing its total contrast.
        var sharpness: Double {
            let values = floats, width = 180
            var total: Float = 0, rows = 0
            values.withUnsafeBufferPointer { base in
                for y in stride(from: 32, to: Self.side - 32, by: 6) {
                    let row = base.baseAddress! + y * Self.side + 70
                    var sum: Float = 0
                    vDSP_distancesq(row, 1, row + 2, 1, &sum, vDSP_Length(width))
                    total += sum
                    rows += 1
                }
            }
            return Double(total) / Double(rows * width)
        }
    }

    private struct View {
        let crop: Crop
        /// Where the crop's center sits along the unrolled surface, in pixels.
        let position: Double
        let drift: Double
        let time: Double
        let sharpness: Double
    }

    /// 15 to 50 views, set from how long the device takes. About 100 KB each.
    var capacity = 30 { didSet { capacity = max(15, min(50, capacity)) } }
    static let maximumAge = 8.0

    private var views = [View]()
    private var sideways: Bool?
    private var position = 0.0, drift = 0.0, step = 0.0
    private var lastTime = -Double.infinity
    private var misses = 0
    /// Cylinder radius in pixels, scored over every tracked pair.
    private static let radii: [Double] = [110, 135, 165, 205, 270, 420, 2000]
    private var fit = [Double](repeating: 0, count: WrapScan.radii.count)
    private var fits = 0
    private var radius: Double {
        guard fits >= 3, let best = fit.indices.max(by: { fit[$0] < fit[$1] }) else { return 205 }
        return Self.radii[best]
    }

    /// Views added since the last reset. A new attempt needs new evidence.
    private(set) var revision = 0
    var viewCount: Int { views.count }
    var span: Double { (views.map(\.position).max() ?? 0) - (views.map(\.position).min() ?? 0) }

    mutating func reset() {
        let keep = capacity
        self = WrapScan()
        capacity = keep
    }

    // MARK: Tracking

    /// One crop at a time, in order. Returns what to show.
    /// `pause` is the longest gap that still counts as one turn. A slow device
    /// passes a longer one, or it would start over on every frame.
    mutating func add(_ crop: Crop, at time: Double, pause: Double = 0.6) -> Guide {
        if time - lastTime > pause || time <= lastTime { reset() }
        lastTime = time
        views.removeAll { time - $0.time > Self.maximumAge }
        var crop = sideways == true ? crop.transposed : crop
        guard !views.isEmpty else {
            start(crop, at: time)
            return .idle
        }

        // Compare with the stored view nearest to where this one should be, so a
        // reversed turn lines up with what was already seen instead of drifting.
        let expected = position + step
        let reference = views.min { abs($0.position - expected) < abs($1.position - expected) }!
        var match = Self.register(crop, reference.crop, near: expected - reference.position, radius: radius)
        if sideways == nil {
            // Which way does it turn? Decided once, by the first clear movement.
            let turned = crop.transposed, other = reference.crop.transposed
            let across = Self.register(turned, other, near: 0, radius: radius)
            if let across = across, abs(across.shift) >= 5, abs(across.shift) > abs(match?.shift ?? 0) {
                sideways = true
                crop = turned
                match = across
                views = views.map { View(crop: $0.crop.transposed, position: $0.position, drift: 0, time: $0.time, sharpness: $0.crop.transposed.sharpness) }
            } else if let along = match, abs(along.shift) >= 5 {
                sideways = false
            } else if match == nil && across == nil {
                return miss(crop, at: time)
            } else {
                return .idle   // not turning yet
            }
        }
        let base = views.min { abs($0.position - expected) < abs($1.position - expected) }!
        guard let found = match else { return miss(crop, at: time) }
        misses = 0
        let next = base.position + found.shift
        step = next - position
        position = next
        drift = base.drift + found.drift

        if abs(found.shift) >= 8, fits < 40 {
            let new = crop.floats, old = base.crop.floats
            for (index, candidate) in Self.radii.enumerated() {
                let scores = Surface(new, old, radius: candidate, window: 70).scores(drift: Int(found.drift), from: Int(found.shift.rounded()) - 1, count: 3)
                fit[index] += scores.max() ?? 0
            }
            fits += 1
        }

        let sharpness = crop.sharpness
        let usual = views.map(\.sharpness).sorted()[views.count / 2]
        if sharpness < usual * 0.55 { return .steady }
        let view = View(crop: crop, position: position, drift: drift, time: time, sharpness: sharpness)
        if let near = views.indices.min(by: { abs(views[$0].position - position) < abs(views[$1].position - position) }),
           abs(views[near].position - position) < 9 {
            // Same spot: keep the clearer one.
            if sharpness > views[near].sharpness * 1.1 { views[near] = view; revision += 1 }
        } else {
            views.append(view)
            revision += 1
            if views.count > capacity { views.remove(at: views.indices.min { views[$0].time < views[$1].time }!) }
        }
        if abs(step) > 34 { return .slower }
        return .turning(progress: min(1, span / 480))
    }

    private mutating func start(_ crop: Crop, at time: Double) {
        views = [View(crop: crop, position: 0, drift: 0, time: time, sharpness: crop.sharpness)]
        position = 0
        drift = 0
        step = 0
        revision += 1
    }

    /// A few frames can be lost to glare or blur. After that, whatever is in view
    /// is treated as a different object and nothing from before is kept.
    private mutating func miss(_ crop: Crop, at time: Double) -> Guide {
        misses += 1
        // A sharp view that fits nowhere has moved too far. A soft one is shaking.
        let usual = views.map(\.sharpness).sorted()[views.count / 2]
        let fast = crop.sharpness > usual * 0.6
        if misses >= 4 {
            reset()
            lastTime = time
            start(crop, at: time)
            return .idle
        }
        return fast ? .slower : .steady
    }

    private struct Match { let shift: Double, drift: Double }

    /// Finds how far the surface moved under the center, allowing for curvature.
    private static func register(_ new: Crop, _ old: Crop, near guess: Double, radius: Double) -> Match? {
        let surface = Surface(new.floats, old.floats, radius: radius, window: 100)
        let start = max(-surface.reach, Int(guess.rounded()) - 44), end = min(surface.reach, Int(guess.rounded()) + 44)
        guard end - start > 8 else { return nil }
        let coarse = surface.scores(drift: 0, from: start, count: end - start + 1)
        // A small preference for steady motion settles repeating patterns.
        func cost(_ index: Int) -> Double { abs(Double(start + index) - guess) * 0.0012 }
        let center = coarse.indices.max { coarse[$0] - cost($0) < coarse[$1] - cost($1) }!
        guard coarse[center] - cost(center) > 0.45 else { return nil }

        var best = (score: -1.0, shift: 0, drift: 0, before: 0.0, after: 0.0)
        for drift in -4...4 {
            let scores = surface.scores(drift: drift, from: start + center - 3, count: 7)
            for index in 1...5 where scores[index] > best.score {
                best = (scores[index], start + center - 3 + index, drift, scores[index - 1], scores[index + 1])
            }
        }
        guard best.score > 0.66 else { return nil }
        // Another position that fits just as well means the pattern can't be placed.
        for (index, score) in coarse.enumerated() where abs(start + index - best.shift) > 9 && score > best.score - 0.02 {
            if abs(Double(start + index) - guess) <= abs(Double(best.shift) - guess) + 6 { return nil }
        }
        let bend = best.before - 2 * best.score + best.after
        let offset = bend < 0 && best.before > -1 && best.after > -1 ? max(-0.5, min(0.5, (best.before - best.after) / (2 * bend))) : 0
        return Match(shift: Double(best.shift) + offset, drift: Double(best.drift))
    }

    /// Two views laid out along the surface for one assumed radius, so a turn
    /// becomes a plain sideways shift.
    private struct Surface {
        /// The largest shift that can be tested either way.
        let reach: Int
        private let window: Int      // samples in the new view
        private let length: Int      // samples in the old view
        private let new: [Float], old: [Float]
        private static let rows = Array(stride(from: 24, to: Crop.side - 24, by: 8)), margin = 4

        init(_ new: [Float], _ old: [Float], radius: Double, window half: Int) {
            let center = Double(Crop.side) / 2
            let limit = Int(radius * min(1.2, asin(min(1, (center - 1.5) / radius))))
            let half = min(half, limit - 48)
            reach = min(70, limit - half)
            window = half * 2 + 1
            length = window + reach * 2
            func columns(_ count: Int) -> [Float] {
                (0..<count).map { Float(center + radius * sin(Double($0 - count / 2) / radius)) }
            }
            func lay(_ source: [Float], _ rows: [Int], _ columns: [Float]) -> [Float] {
                var output = [Float](repeating: 0, count: rows.count * columns.count)
                source.withUnsafeBufferPointer { from in
                    output.withUnsafeMutableBufferPointer { to in
                        for (index, row) in rows.enumerated() {
                            vDSP_vlint(from.baseAddress! + row * Crop.side, columns, 1, to.baseAddress! + index * columns.count, 1,
                                       vDSP_Length(columns.count), vDSP_Length(Crop.side))
                        }
                    }
                }
                return output
            }
            self.new = lay(new, Self.rows, columns(window))
            self.old = lay(old, Array(Self.rows[0] - Self.margin...Self.rows.last! + Self.margin), columns(length))
        }

        /// Normalized, so a change in light doesn't matter. -1 where there's too
        /// little detail to compare.
        func scores(drift: Int, from first: Int, count: Int) -> [Double] {
            var result = [Double](repeating: -1, count: count)
            let low = max(first, -reach), high = min(first + count - 1, reach)
            guard low <= high else { return result }
            let shifts = high - low + 1, span = window + shifts - 1
            var products = [Float](repeating: 0, count: shifts), part = products
            var sums = [Float](repeating: 0, count: span), squares = sums
            new.withUnsafeBufferPointer { a in
                old.withUnsafeBufferPointer { b in
                    for (index, row) in Self.rows.enumerated() {
                        let line = row - Self.rows[0] + Self.margin + drift
                        let from = b.baseAddress! + line * length + reach + low
                        vDSP_conv(from, 1, a.baseAddress! + index * window, 1, &part, 1, vDSP_Length(shifts), vDSP_Length(window))
                        vDSP_vadd(products, 1, part, 1, &products, 1, vDSP_Length(shifts))
                        vDSP_vadd(sums, 1, from, 1, &sums, 1, vDSP_Length(span))
                        vDSP_vma(from, 1, from, 1, squares, 1, &squares, 1, vDSP_Length(span))
                    }
                }
            }
            var sumA: Float = 0, squareA: Float = 0
            vDSP_sve(new, 1, &sumA, vDSP_Length(new.count))
            vDSP_svesq(new, 1, &squareA, vDSP_Length(new.count))
            let n = Double(new.count), meanA = Double(sumA) / n, varianceA = Double(squareA) / n - meanA * meanA
            guard varianceA > 60 else { return result }
            for shift in 0..<shifts {
                var sumB: Float = 0, squareB: Float = 0
                sums.withUnsafeBufferPointer { vDSP_sve($0.baseAddress! + shift, 1, &sumB, vDSP_Length(window)) }
                squares.withUnsafeBufferPointer { vDSP_sve($0.baseAddress! + shift, 1, &squareB, vDSP_Length(window)) }
                let meanB = Double(sumB) / n, varianceB = Double(squareB) / n - meanB * meanB
                guard varianceB > 60 else { continue }
                result[low - first + shift] = (Double(products[shift]) / n - meanA * meanB) / (varianceA * varianceB).squareRoot()
            }
            return result
        }
    }

    // MARK: Unrolling

    /// The surface seen so far as a flat grayscale image. nil until it has turned
    /// enough to show more than one view could.
    func flattened() -> (pixels: [UInt8], width: Int, height: Int)? {
        guard views.count >= 3, span >= 40 else { return nil }
        let side = Crop.side, center = Double(side) / 2, radius = self.radius
        let reach = min(radius * 0.75, 130)
        let start = views.map(\.position).min()! - reach
        let width = Int(span + reach * 2)
        // Unseen columns stay gray.
        var sum = [Float](repeating: 128e-6, count: width * side), total = [Float](repeating: 1e-6, count: width * side)
        for view in views {
            let first = max(0, Int((view.position - reach - start).rounded(.up)))
            let last = min(width - 1, Int(view.position + reach - start))
            guard first <= last else { continue }
            let offsets = (first...last).map { start + Double($0) - view.position }
            let columns = offsets.map { Float(min(max(center + radius * sin($0 / radius), 0), Double(side) - 1.01)) }
            // The most head-on view of a column counts most. A few blend to calm noise.
            let weights = offsets.map { Float(exp(-pow($0 / 24, 2)) + 0.0004) }
            let count = vDSP_Length(columns.count), drift = Int(view.drift.rounded())
            var line = [Float](repeating: 0, count: columns.count), mask = line
            // A reflection stays put while the label moves under it, so another
            // view usually shows what it hides. Near-white counts for little.
            var bright: Float = 247, down: Float = -0.495, base: Float = 0.505
            view.crop.floats.withUnsafeBufferPointer { source in
                sum.withUnsafeMutableBufferPointer { sum in
                    total.withUnsafeMutableBufferPointer { total in
                        for y in max(0, -drift)..<min(side, side - drift) {
                            vDSP_vlint(source.baseAddress! + (y + drift) * side, columns, 1, &line, 1, count, vDSP_Length(side))
                            vDSP_vlim(line, 1, &bright, &down, &mask, 1, count)
                            vDSP_vsadd(mask, 1, &base, &mask, 1, count)
                            vDSP_vmul(mask, 1, weights, 1, &mask, 1, count)
                            let s = sum.baseAddress! + y * width + first, t = total.baseAddress! + y * width + first
                            vDSP_vma(line, 1, mask, 1, s, 1, s, 1, count)
                            vDSP_vadd(t, 1, mask, 1, t, 1, count)
                        }
                    }
                }
            }
        }
        var flat = [Float](repeating: 0, count: sum.count), bytes = [UInt8](repeating: 0, count: sum.count)
        vDSP_vdiv(total, 1, sum, 1, &flat, 1, vDSP_Length(sum.count))
        vDSP_vfixru8(flat, 1, &bytes, 1, vDSP_Length(sum.count))
        return (bytes, width, side)
    }

    static func image(_ flat: (pixels: [UInt8], width: Int, height: Int)) -> CGImage? {
        CGDataProvider(data: Data(flat.pixels) as CFData).flatMap {
            CGImage(width: flat.width, height: flat.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: flat.width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: $0, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent)
        }
    }
}
