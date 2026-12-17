import CoreGraphics
import CoreVideo
import Foundation

#if os(macOS)
import Accelerate
import CoreImage

/// One full-frame fallback on the analysis queue. Reuse the normal contrast
/// retry's time slot, never the camera's preview or the original Vision pass.
struct WebcamFilter {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    mutating func image(_ buffer: CVPixelBuffer, bars: Bool) -> CGImage? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard (128...1920).contains(width), (128...1080).contains(height) else { return nil }
        let pixels: [UInt8]?
        let format = CVPixelBufferGetPixelFormatType(buffer)
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard CVPixelBufferGetPlaneCount(buffer) == 2,
                  CVPixelBufferGetWidthOfPlane(buffer, 0) == width,
                  CVPixelBufferGetHeightOfPlane(buffer, 0) == height,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let source = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                                       height: UInt(height), width: UInt(width),
                                       rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
            pixels = Self.enhance(source, bars: bars)
        } else {
            // Some USB cameras only offer packed pixels.
            let input = CIImage(cvPixelBuffer: buffer)
            var gray = [UInt8](repeating: 0, count: width * height)
            pixels = gray.withUnsafeMutableBytes { bytes in
                context.render(input, toBitmap: bytes.baseAddress!, rowBytes: width, bounds: input.extent,
                               format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
                return Self.enhance(vImage_Buffer(data: bytes.baseAddress, height: UInt(height),
                                                  width: UInt(width), rowBytes: width), bars: bars)
            }
        }
        guard let pixels = pixels, let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    static func enhance(_ src: vImage_Buffer, bars: Bool) -> [UInt8]? {
        let w = Int(src.width), h = Int(src.height)
        guard (128...1920).contains(w), (128...1080).contains(h), src.rowBytes >= w, let base = src.data else { return nil }
        // Sample small patches. A diagonal difference cancels smooth light gradients
        // and straight edges while retaining high-frequency webcam grain.
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var samples = 0, dark = 0, grainy = 0
        for y in stride(from: 0, to: h - 1, by: 19) {
            for x in stride(from: 0, to: w - 1, by: 23) {
                let i = y * src.rowBytes + x
                let j = i + src.rowBytes
                let gradient = Int(bytes[i]) - Int(bytes[i + 1])
                let adjacent = Int(bytes[j]) - Int(bytes[j + 1])
                if bytes[i] < 85 { dark += 1 }
                if abs(gradient - adjacent) > 14 { grainy += 1 }
                samples += 1
            }
        }
        guard dark * 3 >= samples || grainy * 6 >= samples else { return nil }

        var input = src
        guard var smooth = try? vImage_Buffer(width: w, height: h, bitsPerPixel: 8) else { return nil }
        defer { smooth.free() }
        guard var local = try? vImage_Buffer(width: w, height: h, bitsPerPixel: 8) else { return nil }
        defer { local.free() }
        let edge = vImage_Flags(kvImageEdgeExtend)
        // Smooth along upright bars without merging adjacent narrow bars. A square
        // kernel handles QR, Aztec and rotated labels on the other pass.
        guard vImageBoxConvolve_Planar8(&input, &smooth, nil, 0, 0, bars ? 7 : 3, bars ? 1 : 3, 0, edge) == 0,
              vImageBoxConvolve_Planar8(&smooth, &local, nil, 0, 0, 49, 49, 0, edge) == 0 else { return nil }
        // Compare against the nearby 49-pixel average rather than global middle gray.
        // Keep flat paper just above midgray and saturate only strong differences.
        var pixels = [UInt8](repeating: 0, count: w * h)
        let result = pixels.withUnsafeMutableBytes { bytes in
            let output = vImage_Buffer(data: bytes.baseAddress, height: src.height, width: src.width, rowBytes: w)
            return withUnsafePointer(to: smooth) { signal in
                withUnsafePointer(to: local) { background in
                    withUnsafePointer(to: output) { dest in
                        var inputs: [UnsafePointer<vImage_Buffer>?] = [signal, background]
                        var target: UnsafePointer<vImage_Buffer>? = dest
                        return vImageMatrixMultiply_Planar8(&inputs, &target, 2, 1, [6, -6], 1, nil, [140], 0)
                    }
                }
            }
        }
        return result == 0 ? pixels : nil
    }
}
#endif

/// Keeps the direct decoder first on slow devices. Every fallback after a failed
/// frame used to run in a row, so an Intel Mac spent most of its time on them,
/// and reads could fall too far apart to confirm each other.
struct ScanPacer {
    enum Step: CaseIterable { case crop, contrast, center }

    private var cycle = 0.0
    private var last: Double?
    private var resume = -Double.infinity
    private var cost = 0.0
    private var turn = 0

    /// Fallbacks take turns, one per slot, when a slot costs more than this.
    var slow: Bool { cost > 0.1 }

    /// Call at the start of every analyzed frame.
    mutating func frame(at now: Double) {
        if let last = last, now > last, now - last < 3 { cycle = cycle == 0 ? now - last : cycle * 0.7 + (now - last) * 0.3 }
        last = now
    }

    /// Two matching reads must be at most this far apart. Half a second, longer
    /// only when this device can't look twice in that time.
    var confirmation: Double {
        let rotation = slow ? (cost + max(0.16, cost * 2)) * Double(Step.allCases.count) * 1.3 : 0
        return min(1.5, max(0.5, cycle * 3, rotation))
    }

    /// The fallbacks to run on this frame, in order. Usually none.
    mutating func steps(at now: Double) -> [Step] {
        guard now >= resume else { return [] }
        resume = now + 0.16
        guard slow else { return Step.allCases }
        defer { turn += 1 }
        return [Step.allCases[turn % Step.allCases.count]]
    }

    /// Leaves at least twice as long for direct reads as the fallbacks just took.
    mutating func finished(at now: Double, cost: Double) {
        self.cost = self.cost == 0 ? cost : self.cost * 0.5 + cost * 0.5
        resume = max(resume, now + cost * 2)
    }
}

/// The decoder still has to read a complete symbol. We combine pixels, never payload fragments.
struct ScanRecovery {
    private var last: (frame: ScanFrame, time: TimeInterval)?

    mutating func enhance(_ frame: ScanFrame, at time: TimeInterval) -> ScanFrame {
        let current = frame.stretched()
        defer { last = (current, time) }
        guard let last = last, time > last.time, time - last.time < 0.45,
              let offset = current.alignment(with: last.frame) else { return current }
        return current.blending(last.frame, dx: offset.x, dy: offset.y)
    }
}

/// Bounded center crop from the camera's luminance plane. Never retain capture buffers.
struct ScanFrame {
    let side: Int
    let pixels: [UInt8]

    init(side: Int, pixels: [UInt8]) {
        precondition(side >= 128 && side % 16 == 0 && pixels.count == side * side)
        self.side = side
        self.pixels = pixels
    }

    init?(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let size = min(640, width, height) / 16 * 16
        guard size >= 128 else { return nil }
        let origin = base.advanced(by: (height - size) / 2 * row + (width - size) / 2)
        var bytes = [UInt8](repeating: 0, count: size * size)
        bytes.withUnsafeMutableBytes { output in
            for y in 0..<size {
                memcpy(output.baseAddress! + y * size, origin + y * row, size)
            }
        }
        self.init(side: size, pixels: bytes)
    }

    var image: CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    /// Ignore isolated highlights and limit gain so a dark frame doesn't become pure noise.
    func stretched() -> ScanFrame {
        var histogram = [Int](repeating: 0, count: 256)
        for i in stride(from: 0, to: pixels.count, by: 7) { histogram[Int(pixels[i])] += 1 }
        func percentile(_ percent: Int) -> Int {
            var left = pixels.count * percent / 700
            for i in histogram.indices {
                left -= histogram[i]
                if left <= 0 { return i }
            }
            return 255
        }
        let low = percentile(3), high = percentile(97)
        let span = max(36, high - low)
        let table = (0...255).map { UInt8(clamping: 128 + ($0 - (low + high) / 2) * 255 / span) }
        return ScanFrame(side: side, pixels: pixels.map { table[Int($0)] })
    }

    /// Coarse-to-fine translation search. Reject weak matches, abrupt changes and blank frames.
    func alignment(with previous: ScanFrame) -> (x: Int, y: Int)? {
        guard side == previous.side else { return nil }
        var samples = [Int]()
        for y in stride(from: 32, to: side - 32, by: 7) {
            for x in stride(from: 32, to: side - 32, by: 7) {
                let i = y * side + x
                let value = Int(pixels[i])
                if abs(value - Int(pixels[i + 5])) > 60 || abs(value - Int(pixels[i + 5 * side])) > 60 {
                    samples.append(i)
                }
            }
        }
        guard samples.count >= 40 else { return nil }
        var best = (x: 0, y: 0)
        var minimum = 42 * samples.count
        func search(radius: Int, step: Int) {
            let center = best
            for y in stride(from: center.y - radius, through: center.y + radius, by: step) {
                for x in stride(from: center.x - radius, through: center.x + radius, by: step) {
                    let offset = y * side + x
                    var cost = abs(x) + abs(y)
                    for i in samples {
                        cost += min(100, abs(Int(pixels[i]) - Int(previous.pixels[i + offset])))
                        if cost >= minimum { break }
                    }
                    if cost < minimum { minimum = cost; best = (x, y) }
                }
            }
        }
        search(radius: 24, step: 3)
        search(radius: 2, step: 1)
        guard minimum < 30 * samples.count else { return nil }
        // Compare only edges visible in both frames. Shared QR finder patterns alone
        // must not be enough to pair different symbols.
        var shared = 0, mismatches = 0
        for i in samples {
            let j = i + best.y * side + best.x
            let old = Int(previous.pixels[j])
            guard abs(old - Int(previous.pixels[j + 5])) > 60 ||
                  abs(old - Int(previous.pixels[j + 5 * side])) > 60 else { continue }
            for delta in [-5, 0, 5, -5 * side, 5 * side] {
                shared += 1
                if abs(Int(pixels[i + delta]) - Int(previous.pixels[j + delta])) > 75 { mismatches += 1 }
            }
        }
        return shared >= samples.count * 2 && mismatches * 15 < shared ? best : nil
    }

    /// Prefer the clearer tile when glare or a shadow covers one view. Average comparable
    /// tiles to reduce sensor noise. Keep the unaligned outer edges from the current frame.
    fileprivate func blending(_ previous: ScanFrame, dx: Int, dy: Int) -> ScanFrame {
        let offset = dy * side + dx
        var output = pixels
        for y in stride(from: 0, to: side, by: 16) where y + dy >= 0 && y + dy + 16 <= side {
            for x in stride(from: 0, to: side, by: 16) where x + dx >= 0 && x + dx + 16 <= side {
                let start = y * side + x
                func contrast(_ bytes: [UInt8], _ origin: Int) -> Int {
                    var low = 255, high = 0
                    for row in stride(from: 0, to: 16, by: 2) {
                        for col in stride(from: 0, to: 16, by: 2) {
                            let value = Int(bytes[origin + row * side + col])
                            low = min(low, value)
                            high = max(high, value)
                        }
                    }
                    return high - low
                }
                let delta = contrast(previous.pixels, start + offset) - contrast(pixels, start)
                if delta < -50 { continue }
                for row in 0..<16 {
                    let line = start + row * side
                    for i in line..<(line + 16) {
                        let old = previous.pixels[i + offset]
                        let current = pixels[i]
                        if delta > 50 {
                            output[i] = old
                        } else if max(current, old) > 230 && min(current, old) < 35 {
                            // A washed-out white reflection can hide ink even within a sharp tile.
                            output[i] = min(current, old)
                        } else {
                            output[i] = UInt8((Int(current) + Int(old)) / 2)
                        }
                    }
                }
            }
        }
        return ScanFrame(side: side, pixels: output)
    }
}

/// Human-readable retail digits may be split across boxes by the guard bars.
struct RetailTextReader {
    struct Fragment {
        let text: String
        let bounds: CGRect
    }

    private var previous: (digits: String, time: Double)?

    mutating func read(_ fragments: [Fragment], at time: Double) -> String? {
        var remaining = fragments.sorted { $0.bounds.minX < $1.bounds.minX }
        var candidates = Set<String>()
        while !remaining.isEmpty {
            let first = remaining.removeFirst()
            var line = first.text
            var box = first.bounds
            // Join only neighboring groups along the same baseline. Validate the
            // whole row so a valid substring of a longer number cannot win.
            while let i = remaining.firstIndex(where: { part in
                let h = max(box.height, part.bounds.height)
                let gap = part.bounds.minX - box.maxX
                return abs(part.bounds.midY - box.midY) < h * 0.6 &&
                    gap >= -h * 0.2 && gap <= h * 1.5
            }) {
                let next = remaining.remove(at: i)
                line += next.text
                box = next.bounds
            }
            let digits = line.filter { !$0.isWhitespace && $0 != "-" }
            guard [8, 12, 13].contains(digits.count),
                  digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  Set(digits).count > 1, RetailCode.hasValidCheckDigit(digits) else { continue }
            candidates.insert(digits)
        }
        guard candidates.count == 1, let digits = candidates.first else {
            previous = nil
            return nil
        }
        defer { previous = (digits, time) }
        guard let last = previous, last.digits == digits,
              time > last.time, time - last.time < 1.5 else { return nil }
        return digits
    }
}
