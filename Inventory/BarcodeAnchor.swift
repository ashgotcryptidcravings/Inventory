import CoreGraphics
import CoreVideo
import Foundation

// MARK: - Luminance access

/// Camera luminance borrowed for the duration of one call. Never retained.
struct LumaPlane {
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int
    let rowBytes: Int

    /// Bi-planar 420 buffers only, like ScanFrame. Packed webcams return nil.
    static func with<T>(_ buffer: CVPixelBuffer, _ body: (LumaPlane) -> T) -> T? {
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let plane = LumaPlane(base: UnsafePointer(base.assumingMemoryBound(to: UInt8.self)),
                              width: CVPixelBufferGetWidthOfPlane(buffer, 0),
                              height: CVPixelBufferGetHeightOfPlane(buffer, 0),
                              rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
        guard plane.width >= 64, plane.height >= 64 else { return nil }
        return body(plane)
    }

    /// Bilinear sample, clamped to the frame.
    @inline(__always) func sample(_ x: Float, _ y: Float) -> Float {
        let cx = min(max(x, 0), Float(width - 2)), cy = min(max(y, 0), Float(height - 2))
        let x0 = Int(cx), y0 = Int(cy)
        let fx = cx - Float(x0), fy = cy - Float(y0)
        let i = y0 * rowBytes + x0
        let a = Float(base[i]), b = Float(base[i + 1])
        let c = Float(base[i + rowBytes]), d = Float(base[i + rowBytes + 1])
        let top = a + (b - a) * fx
        return top + (c + (d - c) * fx - top) * fy
    }
}

// MARK: - Anchor

/// A patch of parallel stripes: where a linear barcode probably is, before
/// anything has been decoded. Pixel coordinates of the unmirrored buffer.
struct BarcodeAnchor: Equatable {
    var center: CGPoint
    /// Direction across the bars, in radians.
    var angle: Double
    /// Extent across the bars and along them, in pixels.
    var length: Double
    var height: Double
    var cells: Int

    /// Axis-aligned box around the rotated region, with room for quiet zones.
    func bounds(margin: Double = 1.3) -> CGRect {
        let c = abs(cos(angle)), s = abs(sin(angle))
        let w = (length * c + height * s) * margin, h = (length * s + height * c) * margin
        return CGRect(x: Double(center.x) - w / 2, y: Double(center.y) - h / 2, width: w, height: h)
    }
}

/// Finds stripe regions from a sparse structure tensor. A barcode's gradients all
/// point one way; text, faces and textures point many ways.
enum BarcodeLocator {
    static func find(_ luma: LumaPlane) -> BarcodeAnchor? {
        let cell = max(16, luma.width / 80 / 2 * 2)
        let step = max(2, cell / 8)
        let cols = (luma.width - 2) / cell, rows = (luma.height - 2) / cell
        guard cols >= 8, rows >= 6 else { return nil }
        let count = cols * rows
        var energy = [Float](repeating: 0, count: count)
        var coherence = [Float](repeating: 0, count: count)
        var angle = [Float](repeating: 0, count: count)
        let base = luma.base, stride = luma.rowBytes
        var strongest: Float = 0
        for r in 0..<rows {
            for c in 0..<cols {
                var xx: Float = 0, yy: Float = 0, xy: Float = 0, n: Float = 0
                let x0 = c * cell + 1, y0 = r * cell + 1
                var y = y0
                while y < y0 + cell {
                    let row = base + y * stride
                    var x = x0
                    while x < x0 + cell {
                        let gx = Float(Int(row[x + 1]) - Int(row[x - 1]))
                        let gy = Float(Int(row[x + stride]) - Int(row[x - stride]))
                        xx += gx * gx; yy += gy * gy; xy += gx * gy
                        n += 1
                        x += step
                    }
                    y += step
                }
                let i = r * cols + c
                let total = xx + yy
                energy[i] = total / n
                coherence[i] = total > 0 ? ((xx - yy) * (xx - yy) + 4 * xy * xy).squareRoot() / total : 0
                angle[i] = 0.5 * atan2(2 * xy, xx - yy)
                strongest = max(strongest, energy[i])
            }
        }
        let floor = max(60, strongest * 0.1)
        var stripe = [Bool](repeating: false, count: count)
        for i in 0..<count { stripe[i] = energy[i] > floor && coherence[i] > 0.72 }

        // Connected cells with a similar bar direction.
        var seen = [Bool](repeating: false, count: count)
        var best: BarcodeAnchor?
        var bestScore: Float = 0
        func similar(_ a: Float, _ b: Float) -> Bool {
            var d = abs(a - b).truncatingRemainder(dividingBy: .pi)
            if d > .pi / 2 { d = .pi - d }
            return d < 0.35
        }
        for start in 0..<count where stripe[start] && !seen[start] {
            var queue = [start], members = [Int]()
            seen[start] = true
            while let i = queue.popLast() {
                members.append(i)
                let r = i / cols, c = i % cols
                for dr in -1...1 {
                    for dc in -1...1 where dr != 0 || dc != 0 {
                        let nr = r + dr, nc = c + dc
                        guard nr >= 0, nr < rows, nc >= 0, nc < cols else { continue }
                        let j = nr * cols + nc
                        if stripe[j] && !seen[j] && similar(angle[i], angle[j]) {
                            seen[j] = true
                            queue.append(j)
                        }
                    }
                }
            }
            guard members.count >= 6 else { continue }
            var sx: Float = 0, sy: Float = 0, weight: Float = 0
            for i in members {
                let w = energy[i] * coherence[i]
                sx += w * cos(2 * angle[i]); sy += w * sin(2 * angle[i]); weight += w
            }
            let theta = 0.5 * atan2(sy, sx)
            let ux = cos(theta), uy = sin(theta)
            var smin = Float.infinity, smax = -Float.infinity, tmin = Float.infinity, tmax = -Float.infinity
            for i in members {
                let px = (Float(i % cols) + 0.5) * Float(cell), py = (Float(i / cols) + 0.5) * Float(cell)
                let s = px * ux + py * uy, t = -px * uy + py * ux
                smin = min(smin, s); smax = max(smax, s); tmin = min(tmin, t); tmax = max(tmax, t)
            }
            let length = smax - smin + Float(cell), height = tmax - tmin + Float(cell)
            // A single straight edge is coherent too, but only one cell thick.
            guard length >= Float(cell) * 3, height >= Float(cell) * 2 else { continue }
            let score = weight / Float(members.count) * Float(members.count).squareRoot() * Float(members.count)
            guard score > bestScore else { continue }
            bestScore = score
            let s = (smin + smax) / 2, t = (tmin + tmax) / 2
            best = BarcodeAnchor(center: CGPoint(x: Double(s * ux - t * uy), y: Double(s * uy + t * ux)),
                                 angle: Double(theta), length: Double(length), height: Double(height),
                                 cells: members.count)
        }
        return best
    }
}

// MARK: - Tall-bar retail reader

/// Reads EAN-13, UPC-A (as zero-led EAN-13) and EAN-8 by averaging many lines
/// along the bar direction. Tall bars give more lines, so thin, blurry or grainy
/// bars still produce a clean profile. Reports only complete checksum-valid
/// numbers; the caller still requires a repeated read.
enum RetailBarReader {
    enum Read: Equatable {
        case none
        /// Guard bars found, but some digits or the checksum did not resolve.
        case partial
        case code(String)
    }

    static func read(_ luma: LumaPlane, _ anchor: BarcodeAnchor) -> Read {
        let theta = refinedAngle(luma, anchor)
        var partial = false
        // Full height first, then halves in case glare or a finger covers part.
        for band in [(-0.45, 0.45), (-0.45, 0.0), (0.0, 0.45)] {
            let profile = self.profile(luma, anchor, angle: theta, band: band, lines: 40)
            switch decode(profile) {
            case .code(let digits): return .code(digits)
            case .partial: partial = true
            case .none: break
            }
        }
        return partial ? .partial : .none
    }

    /// A small angle error smears tall bars together, so search for the sharpest profile.
    private static func refinedAngle(_ luma: LumaPlane, _ anchor: BarcodeAnchor) -> Double {
        var best = anchor.angle, sharpest = -Float.infinity
        func test(_ theta: Double) {
            let p = profile(luma, anchor, angle: theta, band: (-0.4, 0.4), lines: 14)
            var sum: Float = 0
            for i in 1..<p.count { let d = p[i] - p[i - 1]; sum += d * d }
            if sum > sharpest { sharpest = sum; best = theta }
        }
        let degree = Double.pi / 180
        let coarse = anchor.angle
        for k in -4...4 { test(coarse + Double(k) * degree) }
        let middle = best
        for k in [-3, -2, -1, 1, 2, 3] { test(middle + Double(k) * 0.25 * degree) }
        return best
    }

    /// Half-pixel samples across the bars, averaged over `lines` along them.
    static func profile(_ luma: LumaPlane, _ anchor: BarcodeAnchor, angle: Double,
                        band: (Double, Double), lines: Int) -> [Float] {
        let ux = Float(cos(angle)), uy = Float(sin(angle))
        let half = Float(anchor.length * 0.625 + 8)
        let count = max(64, min(4096, Int(half * 4)))
        let cx = Float(anchor.center.x), cy = Float(anchor.center.y)
        let t0 = Float(band.0 * anchor.height), t1 = Float(band.1 * anchor.height)
        let n = max(2, lines)
        var output = [Float](repeating: 0, count: count)
        for k in 0..<n {
            let t = t0 + (t1 - t0) * Float(k) / Float(n - 1)
            let ox = cx - t * uy - half * ux, oy = cy + t * ux - half * uy
            for i in 0..<count {
                let s = Float(i) * 0.5
                output[i] += luma.sample(ox + s * ux, oy + s * uy)
            }
        }
        let scale = 1 / Float(n)
        for i in 0..<count { output[i] *= scale }
        return output
    }

    // Element widths for L codes (space, bar, space, bar). R codes use the same
    // widths starting with a bar; G codes are the reverse.
    static let patterns: [[Float]] = [[3, 2, 1, 1], [2, 2, 2, 1], [2, 1, 2, 2], [1, 4, 1, 1], [1, 1, 3, 2],
                                      [1, 2, 3, 1], [1, 1, 1, 4], [1, 3, 1, 2], [1, 2, 1, 3], [3, 1, 1, 2]]
    private static let parities = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG",
                                   "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"]

    static func decode(_ raw: [Float]) -> Read {
        let n = raw.count
        guard n >= 64 else { return .none }
        var s = raw
        for i in 1..<(n - 1) { s[i] = (raw[i - 1] + 2 * raw[i] + raw[i + 1]) / 4 }
        var d = [Float](repeating: 0, count: n)
        for i in 1..<(n - 1) { d[i] = s[i + 1] - s[i - 1] }
        let magnitudes = d.map(abs).sorted()
        let peak = magnitudes[n * 98 / 100]
        guard peak >= 1.5 else { return .none }
        let threshold = peak * 0.1

        // Alternating edges with subpixel positions. Falling = light to dark (a bar starts).
        var edges = [(position: Float, falling: Bool, strength: Float)]()
        for i in 1..<(n - 1) {
            let v = d[i]
            let isMax = v > threshold && v > d[i - 1] && v >= d[i + 1]
            let isMin = v < -threshold && v < d[i - 1] && v <= d[i + 1]
            guard isMax || isMin else { continue }
            let denominator = d[i - 1] - 2 * v + d[i + 1]
            let offset = denominator != 0 ? max(-0.5, min(0.5, 0.5 * (d[i - 1] - d[i + 1]) / denominator)) : 0
            let edge = (position: Float(i) + offset, falling: isMin, strength: abs(v))
            if let last = edges.last, last.falling == edge.falling {
                if edge.strength > last.strength { edges[edges.count - 1] = edge }
            } else {
                edges.append(edge)
            }
        }
        guard edges.count >= 44 else { return edges.count >= 20 ? .partial : .none }

        // Widths, including the open regions before the first and after the last edge.
        var widths = [edges[0].position]
        var bars = [!edges[0].falling]
        for k in 0..<(edges.count - 1) {
            widths.append(edges[k + 1].position - edges[k].position)
            bars.append(edges[k].falling)
        }
        widths.append(Float(n - 1) - edges[edges.count - 1].position)
        bars.append(edges[edges.count - 1].falling)

        var partial = false
        // Exact element widths first: fast and reliable when the bars are sharp.
        for reversed in [false, true] {
            let w = reversed ? Array(widths.reversed()) : widths
            let b = reversed ? Array(bars.reversed()) : bars
            for (elements, modules) in [(59, 95), (43, 67)] {
                guard w.count >= elements + 2 else { continue }
                for j in 1...(w.count - elements - 1) where b[j] {
                    switch symbol(w, start: j, elements: elements, modules: modules) {
                    case .code(let digits): return .code(digits)
                    case .partial: partial = true
                    case .none: break
                    }
                }
            }
        }
        // Blur can merge narrow elements. Locate the outer guards against their quiet
        // zones and match each digit against blurred templates instead.
        let template = templateDecode(s, edges: edges.map { ($0.position, $0.falling) })
        if case .code = template { return template }
        return partial || template == .partial ? .partial : .none
    }

    // MARK: Template matching for blurred bars

    private static func templateDecode(_ p: [Float], edges: [(position: Float, falling: Bool)]) -> Read {
        let n = p.count
        var gapBefore = [Float](), gapAfter = [Float]()
        for (k, e) in edges.enumerated() {
            gapBefore.append(e.position - (k > 0 ? edges[k - 1].position : 0))
            gapAfter.append((k + 1 < edges.count ? edges[k + 1].position : Float(n - 1)) - e.position)
        }
        var partial = false
        for reversed in [false, true] {
            let profile = reversed ? Array(p.reversed()) : p
            // In the reversed profile, a rising edge becomes a falling one.
            var starts = [(Float, Float)](), ends = [(Float, Float)]()
            for (k, e) in edges.enumerated() {
                let position = reversed ? Float(n - 1) - e.position : e.position
                let before = reversed ? gapAfter[k] : gapBefore[k], after = reversed ? gapBefore[k] : gapAfter[k]
                let falling = e.falling != reversed
                if falling { starts.append((position, before)) } else { ends.append((position, after)) }
            }
            for (start, quietBefore) in starts {
                for (end, quietAfter) in ends where end > start {
                    for modules in [95, 67] {
                        let module = (end - start) / Float(modules)
                        guard module >= 0.9, quietBefore >= module * 4, quietAfter >= module * 4 else { continue }
                        let inside = edges.filter {
                            let x = reversed ? Float(n - 1) - $0.position : $0.position
                            return x > start && x < end
                        }.count
                        guard inside >= (modules == 95 ? 30 : 22) else { continue }
                        switch matchTemplates(profile, start: start, module: module, ean13: modules == 95) {
                        case .code(let digits): return .code(digits)
                        case .partial: partial = true
                        case .none: break
                        }
                    }
                }
            }
        }
        return partial ? .partial : .none
    }

    private static func matchTemplates(_ p: [Float], start: Float, module: Float, ean13: Bool) -> Read {
        let perSide = ean13 ? 6 : 4
        let samplesPerModule = 4
        func observed(_ firstModule: Int, _ count: Int) -> [Float] {
            (0..<(count * samplesPerModule)).map { k in
                let x = start + (Float(firstModule) + (Float(k) + 0.5) / Float(samplesPerModule)) * module
                let i = max(0, min(Float(p.count - 2), x))
                let i0 = Int(i)
                return p[i0] + (p[i0 + 1] - p[i0]) * (i - Float(i0))
            }
        }
        var best: (score: Float, value: String)?
        var structural = false
        for sigma: Float in [0.35, 0.55, 0.75, 0.95] {
            // The guards must look like guards at this blur before digits count.
            let guardBits: [Bool] = [false, false, true, false, true]
            let middleBits: [Bool] = [true, false, true, false, true, false, true]
            let middle = ean13 ? 45 : 31
            guard correlation(observed(-2, 5), render(guardBits, sigma)) > 0.75,
                  correlation(observed(middle - 1, 7), render(middleBits, sigma)) > 0.6 else { continue }
            structural = true
            var digits = [Int](), parity = "", total: Float = 0, failed = false
            for k in 0..<(perSide * 2) {
                let right = k >= perSide
                let first = right ? middle + 5 + 7 * (k - perSide) : 3 + 7 * k
                let o = observed(first - 1, 9)
                var top = (score: -Float.infinity, digit: 0, g: false), second = -Float.infinity
                for (digit, widths) in patterns.enumerated() {
                    for g in (right || !ean13) ? [false] : [false, true] {
                        let w = g ? Array(widths.reversed()) : widths
                        var bits = [Bool]()
                        for (i, width) in w.enumerated() {
                            // L and G start with a space, R with a bar.
                            let bar = right ? i % 2 == 0 : i % 2 == 1
                            bits += Array(repeating: bar, count: Int(width))
                        }
                        let context = right ? [false] + bits + [true] : [true] + bits + [false]
                        let score = correlation(o, render(context, sigma))
                        if score > top.score { second = top.score; top = (score, digit, g) }
                        else if score > second { second = score }
                    }
                }
                guard top.score > 0.6, top.score - second > 0.04 else { failed = true; break }
                digits.append(top.digit)
                if !right { parity += top.g ? "G" : "L" }
                total += top.score
            }
            guard !failed else { continue }
            if ean13 {
                guard let first = parities.firstIndex(of: parity) else { continue }
                digits.insert(first, at: 0)
            }
            let value = digits.map(String.init).joined()
            let mean = total / Float(perSide * 2)
            guard mean > 0.78, RetailCode.hasValidCheckDigit(value) else { continue }
            if best == nil || mean > best!.score { best = (mean, value) }
        }
        if let best = best { return .code(best.value) }
        return structural ? .partial : .none
    }

    /// Module bits blurred by a Gaussian of `sigma` modules, at four samples per module.
    /// Bars are dark, so a bar renders low like the camera profile.
    private static func render(_ bits: [Bool], _ sigma: Float) -> [Float] {
        let count = bits.count * 4
        return (0..<count).map { k in
            let x = (Float(k) + 0.5) / 4
            var ink: Float = 0
            let lo = max(0, Int(x - 3 * sigma) - 1), hi = min(bits.count - 1, Int(x + 3 * sigma) + 1)
            if lo <= hi {
                for b in lo...hi where bits[b] {
                    ink += 0.5 * (erf((Float(b + 1) - x) / (sigma * 1.4142)) - erf((Float(b) - x) / (sigma * 1.4142)))
                }
            }
            return 1 - ink
        }
    }

    private static func correlation(_ a: [Float], _ b: [Float]) -> Float {
        let n = Float(min(a.count, b.count))
        guard n > 2 else { return 0 }
        var ma: Float = 0, mb: Float = 0
        for i in 0..<Int(n) { ma += a[i]; mb += b[i] }
        ma /= n; mb /= n
        var ab: Float = 0, aa: Float = 0, bb: Float = 0
        for i in 0..<Int(n) {
            let x = a[i] - ma, y = b[i] - mb
            ab += x * y; aa += x * x; bb += y * y
        }
        return aa > 0 && bb > 0 ? ab / (aa * bb).squareRoot() : 0
    }

    private static func symbol(_ all: [Float], start j: Int, elements: Int, modules: Int) -> Read {
        var w = Array(all[j..<(j + elements)])
        let module = w.reduce(0, +) / Float(modules)
        guard module >= 0.9 else { return .none } // half-pixel samples: under ~0.45 px per module
        let ean13 = elements == 59
        let middle = ean13 ? 27 : 19
        let guardBars = [0, 2, middle + 1, middle + 3, elements - 3, elements - 1]
        let guardSpaces = [1, middle, middle + 2, middle + 4, elements - 2]
        for i in guardBars + guardSpaces where w[i] < module * 0.35 || w[i] > module * 2.2 { return .none }
        // Quiet zones on both sides, a little narrower than the standard allows.
        guard all[j - 1] >= module * 3, all[j + elements] >= module * 3 else { return .none }

        // Ink spread or blur widens bars and narrows spaces by the same amount.
        let spread = guardBars.map { w[$0] }.reduce(0, +) / Float(guardBars.count)
            - guardSpaces.map { w[$0] }.reduce(0, +) / Float(guardSpaces.count)
        for i in 0..<elements {
            let bar = i % 2 == 0 // the symbol starts with a bar
            w[i] = max(0.05, w[i] + (bar ? -spread / 2 : spread / 2))
        }

        let perSide = ean13 ? 6 : 4
        var digits = [Int](), parity = ""
        for k in 0..<perSide {
            guard let (digit, g) = match(Array(w[(3 + 4 * k)..<(7 + 4 * k)]), allowG: ean13) else { return .partial }
            digits.append(digit)
            parity += g ? "G" : "L"
        }
        if !ean13 && parity.contains("G") { return .partial }
        for k in 0..<perSide {
            let i = middle + 5 + 4 * k
            guard let (digit, _) = match(Array(w[i..<(i + 4)]), allowG: false) else { return .partial }
            digits.append(digit)
        }
        if ean13 {
            guard let first = parities.firstIndex(of: parity) else { return .partial }
            digits.insert(first, at: 0)
        }
        let value = digits.map(String.init).joined()
        return RetailCode.hasValidCheckDigit(value) ? .code(value) : .partial
    }

    /// Best digit for four element widths, rejecting ambiguous matches.
    private static func match(_ widths: [Float], allowG: Bool) -> (Int, Bool)? {
        let unit = widths.reduce(0, +) / 7
        guard unit > 0 else { return nil }
        let normalized = widths.map { $0 / unit }
        var best = (error: Float.infinity, digit: 0, g: false), second = Float.infinity
        for (digit, pattern) in patterns.enumerated() {
            for g in allowG ? [false, true] : [false] {
                let p = g ? Array(pattern.reversed()) : pattern
                var error: Float = 0, worst: Float = 0
                for i in 0..<4 {
                    let e = abs(normalized[i] - p[i])
                    error += e
                    worst = max(worst, e)
                }
                if worst > 0.85 { error += 10 }
                if error < best.error {
                    second = best.error
                    best = (error, digit, g)
                } else if error < second {
                    second = error
                }
            }
        }
        guard best.error < 1.5, second - best.error > 0.3 else { return nil }
        return (best.digit, best.g)
    }
}
