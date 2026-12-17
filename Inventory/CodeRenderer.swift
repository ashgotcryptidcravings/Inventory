import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins

/// Barcode / 2D code symbologies the app can redraw.
enum CodeKind: String, CaseIterable, Identifiable {
    case qr, code128, ean13, upcA, ean8, pdf417, aztec

    var id: String { rawValue }

    var name: String {
        switch self {
        case .qr: return "QR Code"
        case .code128: return "Code 128"
        case .ean13: return "EAN-13"
        case .upcA: return "UPC-A"
        case .ean8: return "EAN-8"
        case .pdf417: return "PDF417"
        case .aztec: return "Aztec"
        }
    }

    var is2D: Bool { self == .qr || self == .aztec }
    var isRetail: Bool { self == .ean13 || self == .upcA || self == .ean8 }

    var symbolName: String { is2D ? "qrcode" : "barcode" }

    /// Best guess from the value alone: retail digits with a valid check digit
    /// are EAN/UPC, links and long or non-ASCII text are QR, the rest Code 128.
    static func guess(for code: String) -> CodeKind {
        let digits = code.allSatisfy(\.isASCII) && code.allSatisfy(\.isNumber)
        if digits && RetailCode.hasValidCheckDigit(code) {
            switch code.count {
            case 13: return .ean13
            case 12: return .upcA
            case 8: return .ean8
            default: break
            }
        }
        let printableASCII = code.unicodeScalars.allSatisfy { (32...126).contains($0.value) }
        if code.contains("://") || code.count > 40 || !printableASCII || code.contains("\n") {
            return .qr
        }
        return .code128
    }
}

enum CodeRenderer {
    private final class Entry {
        let image: CGImage, kind: CodeKind
        init(_ image: CGImage, _ kind: CodeKind) { self.image = image; self.kind = kind }
    }
    private static let cache = NSCache<NSString, Entry>()
    private static let context = CIContext()

    /// Draws `code` at one pixel per module; show it with `.interpolation(.none)`.
    /// Falls back to Code 128 or QR if the value doesn't fit the chosen symbology.
    /// Results are cached, since views ask for them on every redraw.
    static func image(for code: String, kind: CodeKind) -> (image: CGImage, kind: CodeKind)? {
        let key = "\(kind.rawValue)|\(code)" as NSString
        if let hit = cache.object(forKey: key) { return (hit.image, hit.kind) }
        guard let result = draw(code, kind) else { return nil }
        cache.setObject(Entry(result.image, result.kind), forKey: key)
        return result
    }

    /// Whether `code` can be drawn as `kind` itself, without a fallback.
    static func canDraw(_ code: String, as kind: CodeKind) -> Bool {
        image(for: code, kind: kind)?.kind == kind
    }

    /// The types worth offering for `code`, all of them while it is empty. Cheap
    /// enough to run per keystroke: 2D types only need drawing for long values.
    static func kinds(for code: String) -> [CodeKind] {
        guard !code.isEmpty else { return CodeKind.allCases }
        return CodeKind.allCases.filter { kind in
            switch kind {
            case .ean13: return RetailCode.ean13Modules(code) != nil
            case .upcA: return RetailCode.ean13Modules("0" + code) != nil
            case .ean8: return RetailCode.ean8Modules(code) != nil
            case .code128: return Code128.modules(for: code) != nil
            case .qr, .pdf417, .aztec: return code.utf8.count <= 500 || canDraw(code, as: kind)
            }
        }
    }

    private static func draw(_ code: String, _ kind: CodeKind) -> (image: CGImage, kind: CodeKind)? {
        guard !code.isEmpty else { return nil }
        if let image = render(code, kind) { return (image, kind) }
        let fallback: CodeKind = CodeKind.guess(for: code) == .qr ? .qr : .code128
        if fallback != kind, let image = render(code, fallback) { return (image, fallback) }
        return render(code, .qr).map { ($0, .qr) }
    }

    private static func render(_ code: String, _ kind: CodeKind) -> CGImage? {
        switch kind {
        case .code128:
            return Code128.modules(for: code).flatMap { linear($0) }
        case .ean13:
            return RetailCode.ean13Modules(code).flatMap { linear($0) }
        case .upcA:
            return RetailCode.ean13Modules("0" + code).flatMap { linear($0) }
        case .ean8:
            return RetailCode.ean8Modules(code).flatMap { linear($0) }
        case .qr:
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(code.utf8)
            filter.correctionLevel = "M"
            return image(from: filter.outputImage)
        case .aztec:
            let filter = CIFilter.aztecCodeGenerator()
            filter.message = Data(code.utf8)
            return image(from: filter.outputImage)
        case .pdf417:
            let filter = CIFilter.pdf417BarcodeGenerator()
            filter.message = Data(code.utf8)
            return image(from: filter.outputImage)
        }
    }

    /// PDF417 with a fixed number of data columns, for labels that turn it upright.
    static func pdf417(_ code: String, columns: Int) -> CGImage? {
        let filter = CIFilter.pdf417BarcodeGenerator()
        filter.message = Data(code.utf8)
        filter.dataColumns = Float(columns)
        filter.correctionLevel = 2
        return image(from: filter.outputImage)
    }

    private static func linear(_ modules: [Bool]) -> CGImage? {
        PairingCode.render(modules: modules, moduleWidth: 1, height: 1, quietZone: 10)
    }

    private static func image(from output: CIImage?) -> CGImage? {
        guard let output = output else { return nil }
        return context.createCGImage(output, from: output.extent)
    }
}

/// EAN-13 / UPC-A / EAN-8 encoders.
enum RetailCode {
    private static let left = ["0001101", "0011001", "0010011", "0111101", "0100011",
                               "0110001", "0101111", "0111011", "0110111", "0001011"]
    private static let leftEven = ["0100111", "0110011", "0011011", "0100001", "0011101",
                                   "0111001", "0000101", "0010001", "0001001", "0010111"]
    private static let right = ["1110010", "1100110", "1101100", "1000010", "1011100",
                                "1001110", "1010000", "1000100", "1001000", "1110100"]
    /// Parity of the six left digits, chosen by the first digit (L = odd, G = even).
    private static let parity = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG",
                                 "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"]

    static func hasValidCheckDigit(_ code: String) -> Bool {
        let digits = code.compactMap(\.wholeNumberValue)
        guard digits.count == code.count, digits.count >= 2 else { return false }
        return checkDigit(for: Array(digits.dropLast())) == digits.last
    }

    /// Weights 3,1,3,… from the rightmost data digit.
    static func checkDigit(for data: [Int]) -> Int {
        let sum = data.reversed().enumerated().reduce(0) { $0 + $1.element * ($1.offset % 2 == 0 ? 3 : 1) }
        return (10 - sum % 10) % 10
    }

    /// Spells letters as their alphabet positions (A = 1 … Z = 26) for a digits-only
    /// symbology: as many whole letters as fit its data digits, left-padded with
    /// zeros, then the check digit. TESTIDENTIFIER becomes 205192094514… for
    /// EAN-13 (TESTIDEN), 02051920945… for UPC-A (TESTIDE) and 2051920… for
    /// EAN-8 (TEST). Display only: used to draw test objects' codes.
    static func spelled(_ text: String, for kind: CodeKind) -> (code: String, letters: String)? {
        let capacity: Int
        switch kind {
        case .ean13: capacity = 12
        case .upcA: capacity = 11
        case .ean8: capacity = 7
        default: return nil
        }
        var digits = "", letters = ""
        for ch in text.uppercased() {
            guard let ascii = ch.asciiValue, (65...90).contains(ascii) else { continue }
            let value = String(Int(ascii) - 64)
            guard digits.count + value.count <= capacity else { break }
            digits += value
            letters.append(ch)
        }
        guard !letters.isEmpty else { return nil }
        let data = String(repeating: "0", count: capacity - digits.count) + digits
        let check = checkDigit(for: data.compactMap(\.wholeNumberValue))
        return (data + String(check), letters)
    }

    static func ean13Modules(_ code: String) -> [Bool]? {
        let d = code.compactMap(\.wholeNumberValue)
        guard d.count == 13, code.count == 13, hasValidCheckDigit(code) else { return nil }
        var bits = "101"
        for (i, ch) in parity[d[0]].enumerated() {
            bits += ch == "L" ? left[d[i + 1]] : leftEven[d[i + 1]]
        }
        bits += "01010"
        for i in 7...12 { bits += right[d[i]] }
        bits += "101"
        return bits.map { $0 == "1" }
    }

    static func ean8Modules(_ code: String) -> [Bool]? {
        let d = code.compactMap(\.wholeNumberValue)
        guard d.count == 8, code.count == 8, hasValidCheckDigit(code) else { return nil }
        var bits = "101"
        for i in 0...3 { bits += left[d[i]] }
        bits += "01010"
        for i in 4...7 { bits += right[d[i]] }
        bits += "101"
        return bits.map { $0 == "1" }
    }
}
