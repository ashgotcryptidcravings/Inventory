import SwiftUI

// MARK: - Symbols

/// An SF Symbol for a classification or a choice.
///
/// * `.sf("leaf.fill")`   – a symbol you've chosen.
/// * `.todo("leaf")`      – a placeholder; the string is only a suggestion.
///   Replace `.todo(...)` with `.sf(...)` once you've picked your own.
enum Glyph: Hashable {
    case sf(String)
    case todo(String)

    /// Placeholders show their suggested symbol when true. Set this to false to
    /// see every placeholder you haven't replaced yet (they show as a dashed "?").
    static var showSuggestionsForPlaceholders = true

    static let placeholderSymbol = "questionmark.square.dashed"

    /// The symbol to draw. Falls back to the placeholder symbol if a name doesn't exist.
    var symbolName: String {
        let name: String
        switch self {
        case .sf(let chosen): name = chosen
        case .todo(let suggestion):
            name = Self.showSuggestionsForPlaceholders ? suggestion : Self.placeholderSymbol
        }
        return PlatformImage.symbolExists(name) ? name : Self.placeholderSymbol
    }

    var isPlaceholder: Bool {
        if case .todo = self { return true }
        return false
    }
}

// MARK: - Fields

/// One option of a choice field, e.g. "Indica".
struct ChoiceOption: Identifiable, Hashable {
    let id: String
    let name: String
    let glyph: Glyph?
    /// Badge colour; nil uses the default.
    let tint: Color?
}

enum FieldKind: Hashable {
    case text(placeholder: String)
    case number(unit: String)
    case date
    case choice([ChoiceOption])
    /// Several options at once (stored comma-separated), e.g. terpenes.
    case multiChoice([ChoiceOption])
}

/// An extra property an item gets from its classification (e.g. Strain, THC %).
struct FieldSpec: Identifiable, Hashable {
    /// Key in `InventoryItem.attributes`. Keep it stable once items use it.
    let id: String
    let label: String
    let kind: FieldKind
    /// For choice fields: show the chosen option's symbol bottom-left on the item's tile.
    let showsBadge: Bool
}

// MARK: - Tree

/// A classification, e.g. Drugs & Medicine › Cannabis › Cartridge.
final class TaxonomyNode: Identifiable {
    let name: String
    let glyph: Glyph?
    /// Fields added at this level; children inherit them.
    let fields: [FieldSpec]
    /// Field ids printed on this classification's labels (inherited), e.g.
    /// ["strain", "genre", "weight", "brand"]. "brand" = the item's Brand / Manufacturer.
    let labelFields: [String]
    /// Field ids allowed in from the levels above, or nil for all of them. Stops
    /// a Battery under Cannabis from asking for Strain. Saved values are kept.
    let inherits: [String]?
    let children: [TaxonomyNode]
    private(set) weak var parent: TaxonomyNode?
    /// Stable path id, e.g. "drugs-medicine/cannabis/cartridge" (built from the names).
    private(set) var id: String = ""

    init(_ name: String, _ glyph: Glyph?, fields: [FieldSpec], labelFields: [String] = [],
         inherits: [String]? = nil, children: [TaxonomyNode]) {
        self.name = name
        self.glyph = glyph
        self.fields = fields
        self.labelFields = labelFields
        self.inherits = inherits
        self.children = children
        for child in children { child.parent = self }
    }

    fileprivate func assignIDs(prefix: String) {
        id = prefix.isEmpty ? Self.slug(name) : prefix + "/" + Self.slug(name)
        children.forEach { $0.assignIDs(prefix: id) }
    }

    private static func slug(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: "&", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
    }

    /// Root first, this node last.
    var path: [TaxonomyNode] {
        var nodes: [TaxonomyNode] = []
        var node: TaxonomyNode? = self
        while let current = node { nodes.insert(current, at: 0); node = current.parent }
        return nodes
    }

    /// Every field that applies here: inherited ones first.
    var allFields: [FieldSpec] {
        path.reduce(into: [FieldSpec]()) { fields, node in
            if let allowed = node.inherits { fields.removeAll { !allowed.contains($0.id) } }
            fields += node.fields.filter { new in !fields.contains { $0.id == new.id } }
        }
    }

    /// The label fields of the most specific level that sets any.
    var effectiveLabelFields: [String] {
        // A boundary also ends inherited label lines.
        for node in path.reversed() {
            if !node.labelFields.isEmpty { return node.labelFields }
            if node.inherits != nil { return [] }
        }
        return []
    }

    /// The nearest symbol on the way up (this node's, else its parent's…).
    var effectiveGlyph: Glyph? {
        path.reversed().lazy.compactMap(\.glyph).first
    }

    var pathName: String { path.map(\.name).joined(separator: " › ") }
}

enum Taxonomy {
    /// Top-level classifications (see TaxonomyCatalog.swift).
    static let roots: [TaxonomyNode] = {
        var roots = TaxonomyCatalog.roots
        roots.append(testNode(covering: roots))
        roots.forEach { $0.assignIDs(prefix: "") }
        return roots
    }()

    // MARK: Test type

    /// Slug of the Test type. Pickers only offer it to an item the Test preset
    /// made (see ItemDetailView's codeword); it exists in every build.
    static let testID = "test"

    /// One type that carries every field in the catalog, for checking how a fully
    /// filled item renders in the list, panel and label.
    private static func testNode(covering roots: [TaxonomyNode]) -> TaxonomyNode {
        var fieldIDs = Set<String>(), labelIDs = Set<String>()
        var fields: [FieldSpec] = [], labels: [String] = []
        func visit(_ node: TaxonomyNode) {
            fields += node.fields.filter { fieldIDs.insert($0.id).inserted }
            labels += node.labelFields.filter { labelIDs.insert($0).inserted }
            node.children.forEach(visit)
        }
        roots.forEach(visit)
        return TaxonomyNode("Test", .sf("testtube.2"), fields: fields, labelFields: labels, children: [])
    }

    /// The Test preset: every field of the Test type holds "test", whatever its
    /// kind, numbers and choices included.
    static func testAttributes() -> [String: String] {
        Dictionary((node(id: testID)?.allFields ?? []).map { ($0.id, "test") },
                   uniquingKeysWith: { first, _ in first })
    }

    private static let index: [String: TaxonomyNode] = {
        var map: [String: TaxonomyNode] = [:]
        func add(_ node: TaxonomyNode) { map[node.id] = node; node.children.forEach(add) }
        roots.forEach(add)
        return map
    }()

    static func node(id: String?) -> TaxonomyNode? {
        id.flatMap { index[$0] }
    }

    /// Whether this classification is the Test type.
    static func isTest(_ id: String?) -> Bool { id == testID }

    /// Top-level choices for a picker. Test is only offered to an item that is
    /// already a test object (set by the Test preset in New Item Setup).
    static func pickableRoots(current: String?) -> [TaxonomyNode] {
        isTest(current) ? roots : roots.filter { !isTest($0.id) }
    }
}

// MARK: - Item helpers

extension InventoryItem {
    var classificationNode: TaxonomyNode? { Taxonomy.node(id: classification) }

    /// Symbol for the tile's top-right corner.
    var classificationGlyph: Glyph? { classificationNode?.effectiveGlyph }

    /// Symbol (and tint) for the tile's bottom-left corner: the first badge field
    /// with a value, most specific classification first.
    var badgeOption: ChoiceOption? {
        guard let node = classificationNode else { return nil }
        for field in node.allFields.reversed() where field.showsBadge {
            guard case .choice(let options) = field.kind,
                  let value = attributes?[field.id],
                  let option = options.first(where: { $0.id == value }) else { continue }
            if option.glyph != nil { return option }
        }
        return nil
    }

    /// "Strain: Blue Dream", … for display and search, in field order.
    var attributeSummary: [(label: String, value: String)] {
        guard let node = classificationNode, let attributes = attributes else { return [] }
        return node.allFields.compactMap { field in
            guard let raw = attributes[field.id], !raw.isEmpty else { return nil }
            return (field.label, Self.display(raw, field))
        }
    }

    /// Saved values the current classification doesn't use, usually from an
    /// earlier category. Never shown, printed or searched, and never removed.
    var hiddenAttributeCount: Int {
        let used = Set(classificationNode?.allFields.map(\.id) ?? [])
        return (attributes ?? [:]).filter { !used.contains($0.key) && !$0.value.isEmpty }.count
    }

    /// Lines printed on the item's label, from its classification's label fields.
    var labelDetails: [String] {
        guard let node = classificationNode else { return [] }
        let fields = Dictionary(node.allFields.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return node.effectiveLabelFields.compactMap { id in
            if id == "brand" { return manufacturer.isEmpty ? nil : manufacturer }
            guard let field = fields[id], let raw = attributes?[id], !raw.isEmpty else { return nil }
            return Self.display(raw, field)
        }
    }

    static func display(_ raw: String, _ field: FieldSpec) -> String {
        switch field.kind {
        case .choice(let options):
            return options.first { $0.id == raw }?.name ?? raw
        case .multiChoice(let options):
            return raw.split(separator: ",").map { id in
                options.first { $0.id == id }?.name ?? String(id)
            }.joined(separator: ", ")
        case .number(let unit):
            return unit.isEmpty ? raw : "\(raw) \(unit)"
        case .text, .date:
            return raw
        }
    }
}

// MARK: - Catalog building helpers

/// Short helpers so TaxonomyCatalog.swift reads like an outline.
enum T {
    static func node(_ name: String, _ glyph: Glyph? = nil, fields: [FieldSpec] = [],
                     label: [String] = [], inherits: [String]? = nil, _ children: [TaxonomyNode] = []) -> TaxonomyNode {
        TaxonomyNode(name, glyph, fields: fields, labelFields: label, inherits: inherits, children: children)
    }

    static func multi(_ id: String, _ label: String, _ options: [ChoiceOption]) -> FieldSpec {
        FieldSpec(id: id, label: label, kind: .multiChoice(options), showsBadge: false)
    }

    static func text(_ id: String, _ label: String, _ placeholder: String = "") -> FieldSpec {
        FieldSpec(id: id, label: label, kind: .text(placeholder: placeholder), showsBadge: false)
    }

    static func number(_ id: String, _ label: String, unit: String = "") -> FieldSpec {
        FieldSpec(id: id, label: label, kind: .number(unit: unit), showsBadge: false)
    }

    static func date(_ id: String, _ label: String) -> FieldSpec {
        FieldSpec(id: id, label: label, kind: .date, showsBadge: false)
    }

    static func choice(_ id: String, _ label: String, badge: Bool = false, _ options: [ChoiceOption]) -> FieldSpec {
        FieldSpec(id: id, label: label, kind: .choice(options), showsBadge: badge)
    }

    static func option(_ id: String, _ name: String, _ glyph: Glyph? = nil, tint: Color? = nil) -> ChoiceOption {
        ChoiceOption(id: id, name: name, glyph: glyph, tint: tint)
    }
}
