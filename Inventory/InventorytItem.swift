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

    var itemStatus: ItemStatus? { status.flatMap(ItemStatus.init(rawValue:)) }

    var hasCode: Bool { !(barcode ?? "").isEmpty }

    /// The symbology to draw: the one chosen in the editor, or a guess from the value.
    var codeKind: CodeKind {
        CodeKind(rawValue: codeType ?? "") ?? CodeKind.guess(for: barcode ?? "")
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
            && averageWorth == nil && stockAmount == nil && !hasImage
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
