import Foundation

/// Identifiers for items without a manufacturer code, made from brand and name.
/// Every code is a string of two-digit tokens and can be read back.
///
///     00       space                37       brand ends, name begins
///     01–26    A–Z                  38       copy number, then 4 digits
///     27–36    0–9                  39       any other character, then its
///     40–71    ASCII punctuation             Unicode scalar as 8 digits
///     99 02    starts format 2
///
/// Format 1 is a name alone using only tokens 00–36: AB is 0102, L is 12.
/// Format 2 adds brand, punctuation, accents and copy numbers: 99 02, brand,
/// 37, name, then an optional copy number. Never renumber a token or change how
/// text is normalized. Printed labels depend on it. Add a new format instead.
struct GeneratedCode: Equatable {
    /// Digits only. Leading zeros matter, so never treat it as a number.
    let code: String
    let format: Int
    /// As encoded: uppercase, single spaces.
    let brand: String
    let name: String
    /// 1 for the first item with this brand and name.
    let copy: Int

    static let maximumLength = 160

    enum Problem: LocalizedError, Equatable {
        case empty
        case unsupported(String)
        case tooLong
        case malformed
        case unknownFormat(Int)
        /// Holds a report without the text itself.
        case mismatch(String)

        var errorDescription: String? {
            switch self {
            case .empty: return "Enter a name to generate an identifier."
            case .unsupported(let what): return "\(what) can't be used in an identifier. Remove it to continue."
            case .tooLong: return "This is too long for a label. Shorten the brand or name used for the identifier."
            case .malformed: return "This isn't an identifier made by Inventory."
            case .unknownFormat(let format): return "This identifier uses format \(format), which needs a newer version of Inventory."
            case .mismatch: return "The identifier didn't read back correctly, so it can't be used. Nothing was changed."
            }
        }
    }

    private static let punctuation: [Character] = (33...126).compactMap { UnicodeScalar($0) }.map(Character.init)
        .filter { !$0.isLetter && !$0.isNumber }

    // MARK: Making

    /// The same text always gives the same code. The result has been decoded and
    /// compared with the input. `encoder` exists so tests can break it.
    static func make(brand: String, name: String, copy: Int = 1,
                     encoder: (String, String, Int) -> String = encode) throws -> GeneratedCode {
        let brand = try normalized(brand), name = try normalized(name)
        guard !name.isEmpty else { throw Problem.empty }
        guard (1...9999).contains(copy) else { throw Problem.tooLong }
        let code = encoder(brand, name, copy)
        guard code.utf8.count <= maximumLength else { throw Problem.tooLong }
        let read = try? decode(code)
        guard let result = read, result.brand == brand, result.name == name, result.copy == copy else {
            throw Problem.mismatch(report(brand, name, copy, code, read))
        }
        return result
    }

    /// Uppercase, composed accents, single spaces. Invisible characters are
    /// refused rather than dropped, since they would change the code unseen.
    static func normalized(_ text: String) throws -> String {
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar.properties.isWhitespace: continue
            case .control, .format, .surrogate, .privateUse, .unassigned:
                throw Problem.unsupported("An invisible or unsupported character")
            default: continue
            }
        }
        func pass(_ text: String) -> String {
            text.precomposedStringWithCanonicalMapping.uppercased().precomposedStringWithCanonicalMapping
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let result = pass(text)
        // Text that keeps changing could never be reproduced from the label.
        guard pass(result) == result else { throw Problem.unsupported("One of these characters") }
        return result
    }

    static func encode(brand: String, name: String, copy: Int) -> String {
        if brand.isEmpty, copy == 1, name.unicodeScalars.allSatisfy({ compact($0) != nil }) { return tokens(name) }
        return "9902" + tokens(brand) + "37" + tokens(name) + (copy > 1 ? "38" + String(format: "%04d", copy) : "")
    }

    private static func compact(_ scalar: UnicodeScalar) -> Int? {
        switch scalar.value {
        case 32: return 0
        case 65...90: return Int(scalar.value) - 64
        case 48...57: return Int(scalar.value) - 21
        default: return nil
        }
    }

    private static func tokens(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            if let value = compact(scalar) { return String(format: "%02d", value) }
            if let index = punctuation.firstIndex(of: Character(scalar)) { return String(40 + index) }
            return "39" + String(format: "%08d", scalar.value)
        }.joined()
    }

    // MARK: Reading

    /// Strict: anything this version would not have written itself is refused.
    static func decode(_ code: String) throws -> GeneratedCode {
        let digits = Array(code.utf8)
        guard !digits.isEmpty, digits.count % 2 == 0, digits.count <= maximumLength,
              digits.allSatisfy({ (48...57).contains($0) }) else { throw Problem.malformed }
        var pairs = stride(from: 0, to: digits.count, by: 2).map { Int(digits[$0] - 48) * 10 + Int(digits[$0 + 1] - 48) }[...]
        func number(_ count: Int) throws -> Int {
            guard pairs.count >= count else { throw Problem.malformed }
            defer { pairs = pairs.dropFirst(count) }
            return pairs.prefix(count).reduce(0) { $0 * 100 + $1 }
        }

        var format = 1
        if pairs.first == 99 {
            _ = try number(1)
            format = try number(1)
            guard format == 2 else { throw Problem.unknownFormat(format) }
        }
        var brand: String?, text = "", copy = 1
        while let token = pairs.first {
            pairs = pairs.dropFirst()
            switch token {
            case 0: text += " "
            case 1...26: text.unicodeScalars.append(UnicodeScalar(UInt8(64 + token)))
            case 27...36: text.unicodeScalars.append(UnicodeScalar(UInt8(21 + token)))
            case 37 where format == 2 && brand == nil:
                brand = text
                text = ""
            case 38 where format == 2:
                copy = try number(2)
                guard pairs.isEmpty, copy > 1 else { throw Problem.malformed }
            case 39 where format == 2:
                guard let scalar = UnicodeScalar(UInt32(try number(4))) else { throw Problem.malformed }
                text.unicodeScalars.append(scalar)
            case 40...71 where format == 2: text.append(punctuation[token - 40])
            default: throw Problem.malformed
            }
        }
        guard format == 1 || brand != nil else { throw Problem.malformed }
        let result = GeneratedCode(code: code, format: format, brand: brand ?? "", name: text, copy: copy)
        // One spelling per identifier, so equal text can never have two codes.
        guard !text.isEmpty, (try? normalized(result.brand)) == result.brand, (try? normalized(text)) == text,
              encode(brand: result.brand, name: text, copy: copy) == code else { throw Problem.malformed }
        return result
    }

    /// Enough to debug a failure: lengths and character classes, never the text.
    private static func report(_ brand: String, _ name: String, _ copy: Int, _ code: String, _ read: GeneratedCode?) -> String {
        func shape(_ text: String) -> String {
            let all = text.unicodeScalars
            let compactCount = all.filter { compact($0) != nil }.count
            let marks = all.filter { punctuation.contains(Character($0)) }.count
            return "\(all.count) characters (\(compactCount) basic, \(marks) punctuation, \(all.count - compactCount - marks) other)"
        }
        return """
        Inventory identifier check failed
        Brand: \(shape(brand))
        Name: \(shape(name))
        Copy: \(copy)
        Code length: \(code.utf8.count), even: \(code.utf8.count % 2 == 0), starts format 2: \(code.hasPrefix("9902"))
        Read back: \(read == nil ? "failed" : "brand \(read!.brand == brand), name \(read!.name == name), copy \(read!.copy == copy)")
        """
    }
}

extension InventoryItem {
    static let typedOrigin = "typed"
    static func generatedOrigin(_ format: Int) -> String { "generated/\(format)" }

    /// Made by Inventory and still the item's code. An older app version can
    /// change the code without updating its origin, so check both.
    var hasGeneratedCode: Bool {
        guard let origin = codeOrigin, origin.hasPrefix("generated/"), let code = barcode else { return false }
        return (try? GeneratedCode.decode(code)) != nil
    }
}

/// A web address that opens an item from the iPhone Camera. It holds only the
/// item's random ID. Off until a host is listed under InventoryLinkHosts in the
/// Info.plist; SERVER.md covers the domain, association file and entitlement.
enum ItemLink {
    static let hosts = Bundle.main.object(forInfoDictionaryKey: "InventoryLinkHosts") as? [String] ?? []

    static func url(for id: UUID, hosts: [String] = hosts) -> String? {
        hosts.first.map { "https://\($0)/i/\(token(id))" }
    }

    /// The item ID, only for an exact address on an approved host.
    static func id(in text: String, hosts: [String] = hosts) -> UUID? {
        guard !hosts.isEmpty, let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), hosts.contains(host),
              parts.port == nil, parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.hasPrefix("/i/") else { return nil }
        let value = String(parts.percentEncodedPath.dropFirst(3))
        guard value.count == 22,
              let data = Data(base64Encoded: value.replacingOccurrences(of: "-", with: "+")
                                  .replacingOccurrences(of: "_", with: "/") + "=="), data.count == 16 else { return nil }
        let b = [UInt8](data)
        let id = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        return token(id) == value ? id : nil
    }

    private static func token(_ id: UUID) -> String {
        withUnsafeBytes(of: id.uuid) { Data($0) }.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
