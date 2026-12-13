import Foundation

/// Zebra Simple Serial Interface (SSI) packets, as spoken by the RS5100 in
/// "SSI over Bluetooth Classic" mode.
///
/// Packet layout: [length][opcode][source][status][data...][checksum hi][checksum lo]
/// `length` counts every byte except the two checksum bytes. The checksum is
/// the 2's complement of the sum of those bytes.
enum SSI {
    enum Opcode: UInt8 {
        case paramSend = 0xC6
        case ack = 0xD0
        case nak = 0xD1
        case beep = 0xE6
        case decodeData = 0xF3
    }

    static let hostSource: UInt8 = 0x04
    static let decoderSource: UInt8 = 0x00

    /// Beep codes for the BEEP command (0...26 in the SSI guide).
    enum Beep: UInt8 {
        case oneShortHigh = 0x00
        case twoShortHigh = 0x01
        case oneLongLow = 0x0F
        case highHighLowLow = 0x1A
    }

    static func packet(_ opcode: Opcode, status: UInt8 = 0, data: [UInt8] = []) -> Data {
        var bytes: [UInt8] = [UInt8(4 + data.count), opcode.rawValue, hostSource, status]
        bytes += data
        let sum = bytes.reduce(0) { $0 + Int($1) }
        let checksum = (0x10000 - sum) & 0xFFFF
        bytes += [UInt8(checksum >> 8), UInt8(checksum & 0xFF)]
        return Data(bytes)
    }

    static var ack: Data { packet(.ack) }

    static func beep(_ beep: Beep) -> Data { packet(.beep, data: [beep.rawValue]) }
}

/// Turns the raw RFCOMM byte stream into barcode strings.
///
/// The scanner may send either SSI packets or raw (unpacketed) decode data,
/// depending on its configuration, so both are handled: valid SSI packets are
/// parsed out of the stream and anything else is treated as raw text ending
/// in CR/LF or a short pause.
final class SSIStreamParser {
    enum Event: Equatable {
        case barcode(String)
        case ack
        case nak
    }

    /// Called with each packet that needs an ACK from the host.
    var sendAck: () -> Void = {}

    private var buffer: [UInt8] = []
    private var rawText: [UInt8] = []
    private var multipartBarcode: [UInt8] = []

    func feed(_ bytes: [UInt8]) -> [Event] {
        buffer += bytes
        var events: [Event] = []

        while !buffer.isEmpty {
            if let packet = completePacket() {
                buffer.removeFirst(packet.count)
                events += handle(packet: packet)
                continue
            }
            if couldBeStartOfPacket() {
                break   // wait for more bytes
            }
            let byte = buffer.removeFirst()
            if byte == 0x0D || byte == 0x0A {
                if let text = flushRaw() { events.append(.barcode(text)) }
            } else {
                rawText.append(byte)
            }
        }
        return events
    }

    /// Drops any partial data, e.g. when a new connection opens.
    func reset() {
        buffer.removeAll()
        rawText.removeAll()
        multipartBarcode.removeAll()
    }

    /// Call after a short pause in incoming data; returns any raw scan that
    /// arrived without a CR/LF suffix.
    func flushPending() -> String? {
        if !buffer.isEmpty, completePacket() == nil {
            rawText += buffer
            buffer.removeAll()
        }
        return flushRaw()
    }

    // MARK: - Packets

    private func completePacket() -> [UInt8]? {
        guard buffer.count >= 6 else { return nil }
        let length = Int(buffer[0])
        guard length >= 4, buffer.count >= length + 2,
              SSI.Opcode(rawValue: buffer[1]) != nil,
              buffer[2] == SSI.decoderSource || buffer[2] == SSI.hostSource
        else { return nil }

        let sum = buffer[0..<length].reduce(0) { $0 + Int($1) }
        let checksum = Int(buffer[length]) << 8 | Int(buffer[length + 1])
        guard (sum + checksum) & 0xFFFF == 0 else { return nil }
        return Array(buffer[0..<(length + 2)])
    }

    /// True if the buffer is a plausible but still-incomplete SSI packet.
    private func couldBeStartOfPacket() -> Bool {
        let length = Int(buffer[0])
        // A CR/LF in the middle of raw text ends that scan; it isn't a packet length.
        if !rawText.isEmpty, length == 0x0D || length == 0x0A { return false }
        guard length >= 4, buffer.count < length + 2 else { return false }
        if buffer.count >= 2, SSI.Opcode(rawValue: buffer[1]) == nil { return false }
        if buffer.count >= 3, buffer[2] != SSI.decoderSource { return false }
        return true
    }

    private func handle(packet: [UInt8]) -> [Event] {
        let opcode = SSI.Opcode(rawValue: packet[1])
        let status = packet[3]
        let payload = Array(packet[4..<(packet.count - 2)])

        switch opcode {
        case .ack:
            return [.ack]
        case .nak:
            return [.nak]
        case .decodeData:
            sendAck()
            // payload[0] is the barcode type; the rest is the data.
            multipartBarcode += payload.dropFirst()
            let isContinued = status & 0x02 != 0
            guard !isContinued else { return [] }
            defer { multipartBarcode.removeAll() }
            return text(from: multipartBarcode).map { [.barcode($0)] } ?? []
        default:
            sendAck()
            return []
        }
    }

    // MARK: - Raw text

    private func flushRaw() -> String? {
        defer { rawText.removeAll() }
        return text(from: rawText)
    }

    private func text(from bytes: [UInt8]) -> String? {
        let string = (String(bytes: bytes, encoding: .utf8)
                      ?? String(bytes: bytes, encoding: .isoLatin1) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return string.isEmpty ? nil : string
    }
}
