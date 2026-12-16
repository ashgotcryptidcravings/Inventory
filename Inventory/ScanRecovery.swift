import CoreGraphics
import CoreVideo
import Foundation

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
