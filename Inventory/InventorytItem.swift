import Foundation

struct InventoryItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var loggingDate = Date()
    var manufacturer = ""
    var averageWorth: Double? = nil
    var stockAmount: Int? = nil
    var details = ""
    var hasImage = false
    /// Barcode / QR value scanned for this item, if any.
    var barcode: String? = nil
    /// The code's symbology (a `CodeKind` raw value), or nil to detect it from the value.
    /// Stored as text so unknown values never stop the inventory from loading.
    var codeType: String? = nil

    /// Where the item sits in the taxonomy, e.g. "drugs-medicine/cannabis/cartridge"
    /// (see Taxonomy.swift). nil = unclassified.
    var classification: String? = nil
    /// Values of the classification's fields, keyed by field id (e.g. "strain": "Blue Dream").
    var attributes: [String: String]? = nil
    /// When this item was last saved on any device (used to resolve sync conflicts).
    var modifiedAt: Date? = nil
    /// An `ItemStatus` raw value, or nil while the item is in inventory. Stored as
    /// text so an unknown value from a newer version never stops loading.
    var status: String? = nil
    /// Increment only for Missing and Found. An offline amount edit cannot
    /// unlock a newer Missing record, even if its modifiedAt is later.
    var stockRevision: Int? = nil
    /// When the item was moved to the Archive, or nil while it is active.
    var archivedAt: Date? = nil
    /// Advances on archive (odd) and restore (even), like `stockRevision`, so an
    /// older offline edit can neither archive nor restore an item by accident.
    var archiveRevision: Int? = nil
    /// What happened to this item's printed label. nil = saved before this was
    /// tracked, so its condition is unknown. Separate from stock and print jobs.
    var label: LabelRecord? = nil
    /// ISO code of `averageWorth`. nil = saved before currencies were recorded.
    var currency: String? = nil
    /// Why there is no amount (see Worth). Text, so newer values still load.
    var worthState: String? = nil
    /// "generated/<format>" if Inventory made the code, "typed" if one was replaced
    /// by hand. nil = an ordinary or older code.
    var codeOrigin: String? = nil

    var itemStatus: ItemStatus? { status.flatMap(ItemStatus.init(rawValue:)) }

    var hasCode: Bool { !(barcode ?? "").isEmpty }

    /// The symbology to draw: the one chosen in the editor, or a guess from the value.
    var codeKind: CodeKind {
        if let kind = CodeKind(rawValue: codeType ?? "") { return kind }
        let guess = CodeKind.guess(for: barcode ?? "")
        // A generated number can have a retail length and check digit by chance.
        return guess.isRetail && hasGeneratedCode ? .qr : guess
    }

    /// Flagged items first (out of stock, then missing); otherwise the order is kept.
    static func prioritized(_ items: [InventoryItem]) -> [InventoryItem] {
        items.enumerated().sorted { a, b in
            let ra = a.element.itemStatus?.priority ?? 2, rb = b.element.itemStatus?.priority ?? 2
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    var isBlank: Bool {
        name.isEmpty && manufacturer.isEmpty && details.isEmpty
            && worth == .blank && stockAmount == nil && !hasImage
    }
}

/// Marked from the item panel's status badge. Both sort to the top of the list
/// and alert other devices.
enum ItemStatus: String, CaseIterable {
    case missing
    case outOfStock

    var name: String { self == .missing ? "Missing" : "Out of Stock" }
    var priority: Int { self == .outOfStock ? 0 : 1 }
}

enum StockProblem: String, LocalizedError {
    case invalid = "Enter a whole number from 0 to 999,999,999 or leave it blank."
    case locked = "This item is missing. Choose Mark Found before changing the stock amount."
    case restock = "Enter a positive whole number to restock."
    case stale = "The item changed or was removed. Reopen it to review the latest details."
    case unsupported = "This stock status cannot be edited in this version."
    case conflict = "The stock amount and status disagree. Review the stock change."

    var errorDescription: String? { rawValue }
}

enum ArchiveProblem: LocalizedError, Equatable {
    case archived
    case active
    case codeInUse(String)
    case invalid

    var errorDescription: String? {
        switch self {
        case .archived: return "This item is in the Archive. Restore it before making changes."
        case .active: return "Move the item to the Archive before deleting it permanently."
        case .codeInUse(let name): return "\(name) already uses this code. Change its code or archive it, then restore this item."
        case .invalid: return "The archive date and state disagree."
        }
    }
}

enum StockAction: Equatable {
    case amount(Int?)
    case outOfStock
    case restock(Int)
    case missing
    case found

    static let range = 0...999_999_999

    static func parse(_ text: String, restocking: Bool = false) throws -> StockAction {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if digits.isEmpty {
            guard !restocking else { throw StockProblem.restock }
            return .amount(nil)
        }
        var count = 0
        for character in digits {
            guard character.unicodeScalars.count == 1,
                  character.unicodeScalars.first?.properties.numericType == .decimal,
                  let digit = character.wholeNumberValue else { throw StockProblem.invalid }
            // Each previous result is bounded, including on long pasted input.
            count = count * 10 + digit
            guard range.contains(count) else { throw StockProblem.invalid }
        }
        if restocking {
            guard count > 0 else { throw StockProblem.restock }
            return .restock(count)
        }
        return .amount(count)
    }
}

// MARK: - Archive

extension InventoryItem {
    var isArchived: Bool { archivedAt != nil }
    var archiveLevel: Int { archiveRevision ?? (isArchived ? 1 : 0) }
    /// The name, or a stand-in for messages.
    var displayName: String { name.isEmpty ? "Untitled" : name }

    /// Archive and restore change nothing else: identity, code, photo, stock,
    /// the Missing lock and attributes all stay as they were.
    func archiving(_ archive: Bool, at date: Date = Date()) throws -> InventoryItem {
        guard archive != isArchived, archiveLevel < Int.max else {
            throw archive ? ArchiveProblem.archived : ArchiveProblem.active
        }
        var updated = self
        updated.archivedAt = archive ? date : nil
        updated.archiveRevision = archiveLevel + 1
        return updated
    }

    mutating func copyArchive(from source: InventoryItem) {
        archivedAt = source.archivedAt
        archiveRevision = source.archiveRevision
    }

    /// Items saved before the Archive existed have neither field.
    func validateSnapshot() throws {
        try validateStockSnapshot()
        guard (label?.replacements ?? 0) >= 0 else { throw LabelProblem.invalid }
        guard let revision = archiveRevision else {
            guard archivedAt == nil else { throw ArchiveProblem.invalid }
            return
        }
        guard revision > 0, (revision % 2 == 1) == isArchived else { throw ArchiveProblem.invalid }
    }
}

// MARK: - Label

enum LabelCondition: String, CaseIterable {
    case unprinted, printed, verified, unlabeled, damaged

    var name: String {
        switch self {
        case .unprinted: return "Unprinted"
        case .printed: return "Awaiting Verification"
        case .verified: return "Verified"
        case .unlabeled: return "Unlabeled"
        case .damaged: return "Damaged"
        }
    }
}

enum LabelAction: Equatable {
    /// `confirmed` when the label printer reported completion, false when a
    /// system print service only accepted the job.
    case printed(confirmed: Bool)
    /// A scan of the applied label matched, and the user confirmed its placement.
    case verified
    /// The user declined a replacement. Nothing else may set this.
    case unlabeled
    case damaged
}

enum LabelProblem: String, LocalizedError {
    case noCode = "Add a barcode or QR code before labeling this item."
    case mismatch = "That code belongs to something else. Check the label and scan again."
    case placement = "Confirm the label is on this item first."
    case stale = "This item's code changed or it was removed. Reopen it to check the label."
    case unsupported = "This item's label can't be changed."
    case invalid = "The label history is not valid."

    var errorDescription: String? { rawValue }
}

/// A short event log. The latest event decides the condition, and two logs merge
/// by combining their events, so devices that were offline end up the same.
struct LabelRecord: Codable, Equatable {
    struct Event: Codable, Hashable {
        let date: Date
        /// Text, so an event from a newer version still loads.
        let action: String
        /// The item's code at the time.
        let code: String?
    }
    static let limit = 50

    var events = [Event]()
    var lastPrinted: Date? = nil
    var lastVerified: Date? = nil
    var replacements = 0

    var condition: LabelCondition? {
        guard let last = events.last else { return .unprinted }
        return last.action == "systemPrinted" ? .printed : LabelCondition(rawValue: last.action)
    }

    /// An Unlabeled warning lasts until a verification. Printing never clears it.
    var warning: Bool {
        events.last { $0.action == "unlabeled" || $0.action == "verified" }?.action == "unlabeled"
    }

    mutating func record(_ action: LabelAction, code: String?, at now: Date) {
        // Events stay in order even if the clock was set back.
        let date = events.last.map { max(now, $0.date.addingTimeInterval(0.001)) } ?? now
        let name: String
        switch action {
        case .printed(let confirmed):
            if lastPrinted != nil || condition == .unlabeled || condition == .damaged { replacements += 1 }
            lastPrinted = date
            name = confirmed ? "printed" : "systemPrinted"
        case .verified:
            lastVerified = date
            name = "verified"
        case .unlabeled: name = "unlabeled"
        case .damaged: name = "damaged"
        }
        events = Array((events + [Event(date: date, action: name, code: code)]).suffix(Self.limit))
    }

    static func merged(_ a: LabelRecord?, _ b: LabelRecord?) -> LabelRecord? {
        guard let a = a, let b = b else { return a ?? b }
        func latest(_ x: Date?, _ y: Date?) -> Date? { [x, y].compactMap { $0 }.max() }
        let all = Set(a.events).union(b.events).sorted {
            ($0.date, $0.action, $0.code ?? "") < ($1.date, $1.action, $1.code ?? "")
        }
        let prints = all.filter { $0.action == "printed" || $0.action == "systemPrinted" }.count
        return LabelRecord(events: Array(all.suffix(limit)),
                           lastPrinted: latest(a.lastPrinted, b.lastPrinted),
                           lastVerified: latest(a.lastVerified, b.lastVerified),
                           replacements: max(a.replacements, b.replacements, prints - 1))
    }
}

extension InventoryItem {
    /// nil when unknown, including when the code changed after printing.
    var labelCondition: LabelCondition? {
        guard let label = label, let condition = label.condition else { return nil }
        if condition == .printed || condition == .verified, label.events.last?.code != barcode { return nil }
        return condition
    }
    var labelConditionName: String { labelCondition?.name ?? "Unverified" }
    var labelWarning: Bool { label?.warning == true }
    var labelNeedsAttention: Bool { labelWarning || labelCondition == .damaged }

    /// Stock, Missing and the frozen count are never touched.
    func applyingLabel(_ action: LabelAction, at date: Date = Date()) throws -> InventoryItem {
        guard !Taxonomy.isTest(classification), !isArchived else { throw LabelProblem.unsupported }
        guard hasCode else { throw LabelProblem.noCode }
        // Repeating a report changes nothing, so it can't warn twice.
        if action == .unlabeled && labelCondition == .unlabeled { return self }
        if action == .damaged && labelCondition == .damaged { return self }
        var updated = self
        var record = label ?? LabelRecord()
        record.record(action, code: barcode, at: date)
        updated.label = record
        return updated
    }

    /// Compares a scan with this item's code. A leading zero only separates
    /// EAN-13 from UPC-A, as in the camera scanner. Other zeros are significant.
    func labelMatches(_ scanned: String) -> Bool {
        func normalized(_ text: String) -> String {
            let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return code.count == 13 && code.hasPrefix("0") && RetailCode.hasValidCheckDigit(code)
                ? String(code.dropFirst()) : code
        }
        guard let code = barcode else { return false }
        let value = normalized(scanned)
        return !value.isEmpty && value == normalized(code)
    }
}

// MARK: - Stock

extension InventoryItem {
    var stockText: String { stockAmount.map(String.init) ?? "" }
    var stockDescription: String {
        guard let amount = stockAmount else { return "Unspecified" }
        return amount == 1 ? "1 unit" : "\(amount) units"
    }
    var stockStatusName: String { itemStatus?.name ?? (status == nil ? "In Stock" : "Unknown") }
    var stockLocked: Bool { itemStatus == .missing }
    var lockRevision: Int { stockRevision ?? (stockLocked ? 1 : 0) }

    /// Pure transition for previews and commits. Never infer an unlock from a count.
    func applyingStock(_ action: StockAction) throws -> InventoryItem {
        guard !Taxonomy.isTest(classification), status == nil || itemStatus != nil else {
            throw StockProblem.unsupported
        }
        if stockLocked && action != .found { throw StockProblem.locked }
        var updated = self
        switch action {
        case .missing, .found:
            guard stockLocked == (action == .found), lockRevision < Int.max else { throw StockProblem.conflict }
            updated.stockRevision = lockRevision + 1
            updated.status = action == .missing ? ItemStatus.missing.rawValue : (stockAmount == 0 ? ItemStatus.outOfStock.rawValue : nil)
            return updated
        case .outOfStock:
            updated.stockAmount = 0
        case .restock(let count):
            guard count > 0 else { throw StockProblem.restock }
            updated.stockAmount = count
        case .amount(let amount):
            updated.stockAmount = amount
        }
        if let amount = updated.stockAmount, !StockAction.range.contains(amount) { throw StockProblem.invalid }
        updated.status = updated.stockAmount == 0 ? ItemStatus.outOfStock.rawValue : nil
        return updated
    }

    /// The wire action "found" is explicit. A stale "inStock" patch must
    /// never unlock an item, even when accompanied by a positive count.
    func agentStockAction(amount: Int?, status requested: String?) throws -> StockAction? {
        if amount == nil && requested == nil { return nil }
        if stockLocked && (requested != "found" || amount != nil) { throw StockProblem.locked }
        switch requested {
        case nil: return .amount(amount)
        case "missing" where amount == nil: return .missing
        case "found" where amount == nil: return .found
        case "outOfStock" where amount == nil || amount == 0: return .outOfStock
        case "inStock":
            guard let count = amount, count > 0 else { throw StockProblem.restock }
            return .restock(count)
        default: throw StockProblem.conflict
        }
    }

    /// A newer stock lock can arrive alongside older metadata and vice versa.
    mutating func copyStock(from source: InventoryItem) {
        stockAmount = source.stockAmount
        status = source.status
        stockRevision = source.stockRevision
    }

    /// Two devices can mark the same item missing with different counts before
    /// either sees the other. The lower known count is kept on every device.
    static func frozenAmount(_ a: Int?, _ b: Int?) -> Int? { [a, b].compactMap { $0 }.min() }

    /// An older app version edits status and stock but leaves the revision as it
    /// was, which would look invalid and stop the whole sync. Read the edit the way
    /// it was meant, except that only Mark Found may unlock a missing item.
    func reconcilingOlderEdit(with saved: InventoryItem?) -> InventoryItem {
        guard let revision = stockRevision, revision > 0, revision < Int.max, status == nil || itemStatus != nil else { return self }
        var item = self
        if revision % 2 == 1 {
            item.status = ItemStatus.missing.rawValue
        } else if stockLocked {
            item.stockRevision = revision + 1
        } else if status == nil {
            if stockAmount == 0 { item.status = ItemStatus.outOfStock.rawValue }
        } else if stockAmount != 0 {
            // Marked out of stock, or restocked? Whichever of the two changed.
            if stockAmount == nil || stockAmount == saved?.stockAmount { item.stockAmount = 0 } else { item.status = nil }
        }
        return item
    }

    /// Versioned snapshots reflect an explicit action. Keep legacy combinations
    /// unchanged until the user reconciles them, including Missing with no count.
    func checkedRemoteStock() throws -> InventoryItem {
        try validateStockSnapshot()
        guard !stockLocked, !Taxonomy.isTest(classification), status == nil || itemStatus != nil else { return self }
        let resolved = try applyingStock(.amount(stockAmount))
        return status == nil ? resolved : self
    }

    /// A snapshot may skip intermediate transitions. Old records have no revision.
    func validateStockSnapshot() throws {
        if let amount = stockAmount, !StockAction.range.contains(amount) { throw StockProblem.invalid }
        if let revision = stockRevision {
            guard revision > 0, (revision % 2 == 1) == stockLocked else { throw StockProblem.conflict }
            if !stockLocked && (status == nil || itemStatus != nil),
               (stockAmount == 0) != (itemStatus == .outOfStock) { throw StockProblem.conflict }
        }
    }
}
