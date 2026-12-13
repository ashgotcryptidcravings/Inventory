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

    var hasCode: Bool { !(barcode ?? "").isEmpty }

    /// The symbology to draw: the one chosen in the editor, or a guess from the value.
    var codeKind: CodeKind {
        CodeKind(rawValue: codeType ?? "") ?? CodeKind.guess(for: barcode ?? "")
    }

    var isBlank: Bool {
        name.isEmpty && manufacturer.isEmpty && details.isEmpty
            && averageWorth == nil && stockAmount == nil && !hasImage
    }
}
