import Foundation

/// SUPVAN T50M Pro BLE framing and monochrome raster. Protocol references in AGENTS.md.
enum SupvanProtocol {
    static func frame(_ command: UInt8, _ a: Int = 0, _ b: Int = 0) -> Data {
        var bytes: [UInt8] = [0x7e, 0x5a, 12, 0, 16, 1, 0xaa, command, 0, 0, 0, 1, 0, 0, 0, 0]
        put(a, at: 12, in: &bytes)
        put(b, at: 14, in: &bytes)
        return checked(bytes)
    }

    private static func put(_ value: Int, at index: Int, in bytes: inout [UInt8]) {
        bytes[index] = UInt8(truncatingIfNeeded: value)
        bytes[index + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private static func checked(_ data: [UInt8]) -> Data {
        var bytes = data
        put(data.dropFirst(10).reduce(0) { $0 + Int($1) }, at: 8, in: &bytes)
        return Data(bytes)
    }

    static func packets(_ stream: [UInt8]) -> [Data] {
        let count = (stream.count + 499) / 500
        return (0..<count).map { i in
            var bytes = [UInt8](repeating: 0, count: 512)
            bytes[0..<12] = [126, 90, 252, 1, 16, 2, 170, 187, 0, 0, UInt8(i), UInt8(count)]
            let part = stream.dropFirst(500 * i).prefix(500)
            bytes.replaceSubrange(12..<(12 + part.count), with: part)
            return checked(bytes)
        }
    }

    /// Accumulate complete notifications even when the BLE MTU splits a reply.
    struct Reader {
        var bytes = [UInt8]()
        mutating func append(_ data: Data) -> [[UInt8]] {
            bytes.append(contentsOf: data)
            var frames = [[UInt8]]()
            while bytes.count >= 8 {
                let length = Int(bytes[2]) + Int(bytes[3]) * 256 + 4
                guard bytes.starts(with: [126, 90]), (8...2048).contains(length) else { bytes.removeFirst(); continue }
                guard bytes.count >= length else { break }
                frames.append(Array(bytes.prefix(length)))
                bytes.removeFirst(length)
            }
            return frames
        }
    }

    struct Status {
        let printing: Bool
        let busy: Bool
        let full: Bool
        let pages: Int
        let volts: Double?
        let fault: String?

        // Only evaluate after seeing the active job and acknowledging its last buffer.
        // The firmware can clear the page counter before the final idle response.
        var finishedPrinting: Bool { fault == nil && !printing && !busy }

        init?(_ reply: [UInt8]) {
            guard reply.count >= 20, reply[7] == 0x11 else { return nil }
            let m = reply[14]
            printing = reply[16] & 64 != 0
            busy = reply[15] & 4 != 0
            full = m & 1 != 0
            pages = Int(reply[18]) + 256 * Int(reply[19])
            let mv = reply.count >= 26 ? Int(reply[24]) + 256 * Int(reply[25]) : 0
            volts = mv > 0 ? Double(mv) / 1000 : nil
            if reply[15] & 8 != 0 { fault = "Print head is hot" }
            else if reply[16] & 8 != 0 { fault = "Close the cover" }
            else if m & 4 != 0 { fault = "Out of labels" }
            else if m & 0x3a != 0 { fault = "Check the label roll" }
            else { fault = nil }
        }
    }

    /// Nominal width across the head, in mm. The leading edge exits first.
    enum LeadingEdge: Int {
        case long = 40
        case short = 30
    }

    // Roll metadata describes the stock but does not reliably identify the feed edge.
    static func supportsRoll(_ reply: [UInt8]) -> Bool {
        reply.count >= 43 && Set([reply[40], reply[41]]) == Set<UInt8>([30, 40])
    }

    /// Maximum print density, sent in every raster buffer.
    static let density: UInt8 = 15

    static func blocks(gray: [UInt8], leadingEdge: LeadingEdge, material: UInt8) -> [[UInt8]] {
        precondition(gray.count == 320 * 240)
        let rows = leadingEdge.rawValue * 8, columns = leadingEdge == .long ? 240 : 320
        let strideBytes = rows / 8, capacity = 4074 / strideBytes
        return stride(from: 0, to: columns, by: capacity).map { start in
            let count = min(capacity, columns - start)
            var block = [UInt8](repeating: 0, count: 4096)
            block[2] = (start == 0 ? 2 : 0) | (start + count == columns ? 12 : 0)
            // Bits 6-7 material, bits 2-5 black density trim (0-15). Always the
            // darkest, so labels don't print faded. Mask the material so a code
            // above 3 can't spill into the density bits.
            block[3] = ((material & 0x03) << 6) | (density << 2)
            put(count, at: 4, in: &block)
            block[6] = UInt8(strideBytes)
            block[8] = 1
            block[10] = 1
            for x in 0..<count {
                for y in 0..<rows {
                    let index = leadingEdge == .long ? (start + x) * 320 + 319 - y : y * 320 + start + x
                    if gray[index] < 160 { block[14 + x * strideBytes + y / 8] |= 1 << (y % 8) }
                }
            }
            var checksum = block[2..<14].reduce(0) { $0 + Int($1) }
            for i in stride(from: 255, to: 14 + count * strideBytes, by: 256) { checksum += Int(block[i]) }
            put(checksum, at: 0, in: &block)
            return block
        }
    }

    /// A literal-only LZMA1 range encoder. The printer expects an 8 KiB dictionary,
    /// lc=3/lp=0/pb=2, a known output size and no end marker.
    static func compress(_ bytes: [UInt8]) -> [UInt8] {
        var output: [UInt8] = [0x5d, 0, 32, 0, 0]
        for i in 0..<8 { output.append(UInt8(truncatingIfNeeded: UInt64(bytes.count) >> (8 * i))) }
        var probabilities = [UInt32](repeating: 1024, count: 4 + 8 * 256)
        var low: UInt64 = 0, range = UInt32.max
        var cached: UInt8 = 0
        var waiting = 1

        func shift() {
            let carry = UInt8(low >> 32)
            if carry != 0 || low < 0xff000000 {
                for _ in 0..<waiting {
                    output.append(cached &+ carry)
                    cached = 255
                }
                cached = UInt8(truncatingIfNeeded: low >> 24)
                waiting = 0
            }
            waiting += 1
            low = (low & 0xffffff) << 8
        }

        func bit(_ index: Int, _ one: Bool) {
            let probability = probabilities[index]
            let split = (range >> 11) * probability
            if one {
                low += UInt64(split)
                range -= split
                probabilities[index] -= probability >> 5
            } else {
                range = split
                probabilities[index] += (2048 - probability) >> 5
            }
            if range < 1 << 24 { range <<= 8; shift() }
        }
        var context = 0
        for (position, byte) in bytes.enumerated() {
            bit(position % 4, false)
            var node = 1
            for n in (0..<8).reversed() {
                let value = Int((byte >> n) & 1)
                bit(4 + context * 256 + node, value == 1)
                node = node * 2 + value
            }
            context = Int(byte >> 5)
        }
        for _ in 0..<5 { shift() }
        return output
    }
}
