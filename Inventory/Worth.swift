import Foundation

/// What is known about one unit's value. Zero is a real amount.
enum Worth: Equatable {
    case amount(Double, currency: String?)
    /// Wanted but not known.
    case unknown
    /// Never valued or researched.
    case notApplicable
    case blank

    /// Saved alongside a missing amount. `unset` is written out when a choice is
    /// cleared, because a removed CloudKit field and one never set look the same.
    static let unknownKey = "unknown", notApplicableKey = "notApplicable", unsetKey = "unset"
}

extension InventoryItem {
    /// An amount always wins, so an older app version that saves one is respected.
    var worth: Worth {
        if let amount = averageWorth { return .amount(amount, currency: currency) }
        switch worthState {
        case Worth.unknownKey: return .unknown
        case Worth.notApplicableKey: return .notApplicable
        default: return .blank
        }
    }

    /// Short text for rows and details, or nil when blank. Amounts saved before
    /// currencies existed say so instead of guessing one.
    func worthDescription(locale: Locale = .current) -> String? {
        switch worth {
        case .amount(let amount, let currency):
            return Money.text(Decimal(amount: amount), currency: currency, locale: locale)
                + (currency == nil ? " (no currency)" : "")
        case .unknown: return "Unknown"
        case .notApplicable: return "N/A"
        case .blank: return nil
        }
    }

    /// Quantity × unit worth, when both are known.
    var stockWorth: Decimal? {
        guard let amount = averageWorth, let count = stockAmount else { return nil }
        return Decimal(amount: amount) * Decimal(count)
    }
}

extension Decimal {
    /// The shortest decimal that reads back as `amount`, so sums don't drift.
    init(amount: Double) { self = Decimal(string: "\(amount)", locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(amount) }
}

enum Money {
    /// The region's currency, used until a preference is chosen.
    static var regional: String { Locale.current.currencyCode ?? "USD" }

    static func preferred(_ saved: String) -> String { saved.isEmpty ? regional : saved }

    static func digits(_ currency: String?) -> Int {
        guard let currency = currency else { return 2 }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        return formatter.maximumFractionDigits
    }

    /// The number, then the ISO code. "$" alone could be USD, MXN and others.
    static func text(_ amount: Decimal, currency: String?, locale: Locale = .current, grouping: Bool = true) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = grouping
        formatter.minimumFractionDigits = digits(currency)
        // Show extra precision that was saved instead of rounding it away.
        formatter.maximumFractionDigits = max(digits(currency), 6)
        let number = formatter.string(from: amount as NSDecimalNumber) ?? "\(amount)"
        return currency.map { "\(number) \($0)" } ?? number
    }

    static func name(_ code: String, locale: Locale = .current) -> String {
        locale.localizedString(forCurrencyCode: code) ?? code
    }

    private static let common = ["USD", "MXN", "CAD", "EUR", "GBP", "JPY", "CNY", "AUD", "BRL", "INR", "KRW", "CHF"]

    /// Matches code or localized name. The preferred, regional and common ones come first.
    static func search(_ text: String, preferred: String, locale: Locale = .current) -> [String] {
        let known = Set(Locale.commonISOCurrencyCodes)
        var seen = Set<String>()
        let rest = known.sorted { name($0, locale: locale).localizedCompare(name($1, locale: locale)) == .orderedAscending }
        let all = ([preferred, regional] + common + rest).filter { seen.insert($0).inserted }
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.range(of: query, options: [.caseInsensitive, .anchored]) != nil
                || name($0, locale: locale).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

enum WorthProblem: String, LocalizedError {
    case invalid = "Enter an amount such as 12.50, or leave it blank."
    case grouping = "Check the punctuation. This could mean two different amounts."
    case precision = "That has too many decimal places for this currency."
    case range = "Enter an amount from 0 to 999,999,999,999."

    var errorDescription: String? { rawValue }
}

/// The worth fields as typed. Shared by New Item Setup and the full editor.
struct WorthInput: Equatable {
    enum Mode: String, CaseIterable {
        case amount = "Amount", unknown = "Unknown", notApplicable = "N/A"
    }
    var mode = Mode.amount
    var text = ""
    /// nil only for an amount saved before currencies existed.
    var currency: String?

    init(_ item: InventoryItem, preferred: String, locale: Locale = .current) {
        currency = item.currency ?? (item.averageWorth == nil ? preferred : nil)
        switch item.worth {
        case .amount(let amount, let code):
            let shown = Money.text(Decimal(amount: amount), currency: code, locale: locale, grouping: false)
            text = code.map { String(shown.dropLast($0.count + 1)) } ?? shown
        case .unknown: mode = .unknown
        case .notApplicable: mode = .notApplicable
        case .blank: break
        }
    }

    /// The item with this worth. Untouched input returns the item exactly as saved.
    func applied(to item: InventoryItem, original: WorthInput, locale: Locale = .current) throws -> InventoryItem {
        guard self != original else { return item }
        var updated = item
        if mode != .amount {
            updated.averageWorth = nil
            updated.worthState = mode == .unknown ? Worth.unknownKey : Worth.notApplicableKey
            return updated
        }
        if item.worthState != nil { updated.worthState = Worth.unsetKey }
        if original.mode == .amount, text == original.text {
            updated.averageWorth = item.averageWorth   // only the currency changed
        } else {
            updated.averageWorth = try Self.parse(text, currency: currency, locale: locale)
                .map { NSDecimalNumber(decimal: $0).doubleValue }
        }
        // A blank worth has no currency to remember yet.
        if updated.averageWorth != nil { updated.currency = currency }
        return updated
    }

    /// Accepts either decimal mark. Punctuation that could be read as two
    /// different amounts is refused, never dropped: "12,50" is not 1250.
    static func parse(_ raw: String, currency: String?, locale: Locale = .current) throws -> Decimal? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        for symbol in [currency, currency.flatMap { symbol(for: $0, locale) }, "$"].compactMap({ $0 }) where !symbol.isEmpty {
            if text.hasPrefix(symbol) { text = String(text.dropFirst(symbol.count)); break }
            if text.hasSuffix(symbol) { text = String(text.dropLast(symbol.count)); break }
        }
        var digits = [Character]()
        // Digits of any script, with separators reduced to ".", "," and " ".
        for character in text.trimmingCharacters(in: .whitespaces) {
            if character.unicodeScalars.count == 1, character.unicodeScalars.first?.properties.numericType == .decimal,
               let value = character.wholeNumberValue { digits.append(Character(String(value))) }
            else if character == "." || character == "\u{066B}" { digits.append(".") }
            else if character == "," { digits.append(",") }
            else if " \u{00A0}\u{202F}'\u{2019}\u{066C}".contains(character) { digits.append(" ") }
            else { throw WorthProblem.invalid }
        }
        let marks = digits.filter { !$0.isNumber }
        guard digits.contains(where: \.isNumber) else { throw WorthProblem.invalid }

        // Which mark, if any, is the decimal one?
        var decimal: Character?
        if let last = marks.last, last != " " {
            let count = marks.filter { $0 == last }.count
            let tail = digits.count - 1 - digits.lastIndex(of: last)!
            if marks.contains(where: { $0 != last }) {
                // "1.234,56": the last of two kinds. "1,234,567" style repeats can't be decimal.
                decimal = count == 1 ? last : nil
            } else if count == 1 {
                let head = digits.firstIndex(of: last)!
                let mark = locale.decimalSeparator.flatMap(\.first) ?? "."
                // Three digits after a lone mark is a thousands group or three
                // decimals. Only the device's own region can settle that.
                let looksGrouped = tail == 3 && (1...3).contains(head) && digits[0] != "0"
                decimal = looksGrouped && last != mark ? nil : last
            }
        }
        let split = decimal.flatMap { digits.lastIndex(of: $0) } ?? digits.count
        let whole = digits[..<split], fraction = digits[split...].dropFirst()
        guard fraction.allSatisfy(\.isNumber) else { throw WorthProblem.grouping }
        let groups = whole.split(omittingEmptySubsequences: false) { !$0.isNumber }
        if groups.count > 1 {
            guard Set(whole.filter { !$0.isNumber }).count == 1, (1...3).contains(groups[0].count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { throw WorthProblem.grouping }
        }
        // "12.500" may be a thousands group from another region, so three digits
        // only count as decimals for currencies that have three.
        let allowed = Money.digits(currency)
        guard fraction.count != 3 || allowed == 3 else { throw WorthProblem.grouping }
        let places = String(fraction).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        guard places.count <= allowed else { throw WorthProblem.precision }
        let plain = String(groups.joined()).isEmpty ? "0" : String(groups.joined())
        guard plain.count <= 12 || plain.allSatisfy({ $0 == "0" }),
              let value = Decimal(string: places.isEmpty ? plain : plain + "." + places,
                                  locale: Locale(identifier: "en_US_POSIX")) else { throw WorthProblem.range }
        return value
    }

    private static func symbol(for currency: String, _ locale: Locale) -> String? {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        return formatter.currencySymbol
    }
}

/// Totals by currency. Nothing is converted: there are no exchange rates here.
struct WorthSummary: Equatable {
    struct Group: Equatable, Identifiable {
        let currency: String?
        /// Quantity × unit worth for items on hand.
        var stock: Decimal = 0
        /// The same for items marked Missing, kept apart from what's on hand.
        var missing: Decimal = 0
        /// One of each item, whatever the quantity.
        var units: Decimal = 0
        var items = 0
        /// Items with a worth but no stock amount. They are in `units` only.
        var uncounted = 0
        var id: String { currency ?? "" }
    }
    var groups = [Group]()
    var unknown = 0
    var notApplicable = 0
    var blank = 0

    init(_ items: [InventoryItem], preferred: String) {
        var byCode = [String?: Group]()
        for item in items where !item.isArchived && !Taxonomy.isTest(item.classification) {
            switch item.worth {
            case .unknown: unknown += 1
            case .notApplicable: notApplicable += 1
            case .blank: blank += 1
            case .amount(let amount, let currency):
                var group = byCode[currency] ?? Group(currency: currency)
                group.items += 1
                group.units += Decimal(amount: amount)
                if let total = item.stockWorth {
                    if item.stockLocked { group.missing += total } else { group.stock += total }
                } else { group.uncounted += 1 }
                byCode[currency] = group
            }
        }
        // The preferred currency first, amounts without one last.
        func rank(_ code: String?) -> (Int, String) { (code == preferred ? 0 : code == nil ? 2 : 1, code ?? "") }
        groups = byCode.values.sorted { rank($0.currency) < rank($1.currency) }
    }
}
