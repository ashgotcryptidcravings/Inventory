import Foundation

/// Suggests a brand and a type while an item is being added. Works offline from
/// the built-in taxonomy and this collection's own items, so a corrected type is
/// learned by saving it and stays in the collection that taught it. Nothing is
/// filled in until the user picks a suggestion.
struct ObjectCatalog {
    /// Facts about a product. Never ownership: no serial, location, dates,
    /// condition, worth, stock, notes or photo.
    struct Product {
        var code: String? = nil
        var brand = ""
        var model = ""
        var name = ""
        let classification: String
        var facts = [String: String]()
        /// From this collection rather than the built-in list.
        var learned = true
    }

    /// Strongest first.
    enum Reason: Int, Comparable {
        case code, brandModel, brandName, keywords, brand
        static func < (a: Reason, b: Reason) -> Bool { a.rawValue < b.rawValue }
        var text: String {
            switch self {
            case .code: return "Same code"
            case .brandModel: return "Same brand and model"
            case .brandName: return "Same brand, similar name"
            case .keywords: return "Matches the name"
            case .brand: return "Same brand"
            }
        }
    }

    struct Suggestion: Identifiable, Equatable {
        let classification: String
        let reason: Reason
        let learned: Bool
        /// Product facts every match agrees on.
        let facts: [String: String]
        fileprivate let score: Int
        var id: String { classification }
    }

    struct Query: Equatable {
        var name = ""
        var brand = ""
        var model = ""
        var code: String? = nil
        var classification: String? = nil
    }

    private struct Entry {
        let product: Product
        let brand: String, model: String
        let words: Set<String>
    }

    private var entries = [Entry]()
    private var phrases = [(words: Set<String>, classification: String)]()
    private var brandNames = [String]()

    /// Facts worth copying for the same code, and the subset that holds for a
    /// whole model. Anything not listed is treated as personal or per-batch.
    static let codeFacts: Set<String> = modelFacts.union([
        "amount", "flavor", "scent", "diet", "allergens", "calories", "caffeine", "abv", "active", "strength",
        "weight", "oil", "hardware", "infusion", "genre", "strain", "mg-piece", "mg-serving", "pieces", "count",
        "nicotine", "puffs", "style", "varietal", "roast", "wine-type", "shade", "size", "color", "material",
        "isbn", "author", "year", "format", "music-format", "set", "set-no", "card-no", "ages", "puzzle-pieces",
        "part-no", "fits", "pet", "species", "variety", "bulb", "qty-box", "length", "filament-weight",
    ])
    static let modelFacts: Set<String> = [
        "model", "cpu", "battery-capacity", "battery-size", "chemistry", "rechargeable", "connector", "voltage",
    ]

    init(items: [InventoryItem], products: [Product] = [], builtIn: Bool = true) {
        for item in items where !Taxonomy.isTest(item.classification) {
            guard let type = item.classification, let node = item.classificationNode else { continue }
            let fields = Set(node.allFields.map(\.id))
            let facts = (item.attributes ?? [:]).filter { Self.codeFacts.contains($0.key) && fields.contains($0.key) && !$0.value.isEmpty }
            add(Product(code: item.barcode, brand: item.manufacturer, model: facts["model"] ?? "", name: item.name,
                        classification: type, facts: facts))
        }
        products.forEach { add($0) }
        guard builtIn else { return }
        for (brand, types) in CatalogData.brands {
            for type in types { add(Product(brand: brand, classification: type, learned: false)) }
        }
        phrases = Self.builtInPhrases
    }

    private mutating func add(_ product: Product) {
        guard Taxonomy.node(id: product.classification) != nil else { return }
        let brand = Self.brandKey(product.brand)
        if !brand.isEmpty, !brandNames.contains(where: { Self.brandKey($0) == brand }) {
            brandNames.append(product.brand.trimmingCharacters(in: .whitespaces))
        }
        // The brand often repeats in the name. It already counts on its own.
        let words = Self.words(product.name).subtracting(Self.words(product.brand))
        entries.append(Entry(product: product, brand: brand, model: Self.squash(product.model), words: words))
    }

    // MARK: Suggestions

    /// Known brands for what's been typed, aliases included ("hewlett" finds HP).
    func brands(matching text: String, limit: Int = 3) -> [String] {
        let typed = Self.fold(text).trimmingCharacters(in: .whitespaces)
        guard typed.count >= 2 else { return [] }
        let aliases = CatalogData.aliases.filter { $0.key.hasPrefix(typed) }.map(\.value)
        let known = brandNames.filter { Self.fold($0).hasPrefix(typed) }.sorted()
        var seen = Set<String>()
        return (aliases.sorted() + known).filter { $0 != text && seen.insert($0).inserted }.prefix(limit).map { $0 }
    }

    /// Up to four types, best first. Equal matches are all returned; the caller
    /// shows them side by side instead of choosing one.
    func suggestions(for query: Query, limit: Int = 4) -> [Suggestion] {
        let code = (query.code ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let brand = Self.brandKey(query.brand), model = Self.squash(query.model), name = Self.squash(query.name)
        let words = Self.words(query.name).subtracting(Self.words(query.brand))

        struct Match { var reason: Reason; var learned: Bool; var score: Int; var facts: [[String: String]] }
        var best = [String: Match]()
        func offer(_ type: String, _ reason: Reason, learned: Bool, score: Int, facts: [String: String]? = nil) {
            if var match = best[type], match.reason <= reason {
                guard match.reason == reason else { return }
                match.learned = match.learned || learned
                match.score = reason == .keywords ? max(match.score, score) : match.score + score
                if let facts = facts { match.facts.append(facts) }
                best[type] = match
            } else {
                best[type] = Match(reason: reason, learned: learned, score: score, facts: facts.map { [$0] } ?? [])
            }
        }

        for entry in entries {
            let product = entry.product
            let sameBrand = !brand.isEmpty && entry.brand == brand
            let shared = entry.words.intersection(words)
            if !code.isEmpty && product.code == code {
                offer(product.classification, .code, learned: product.learned, score: 1, facts: product.facts)
            } else if sameBrand && !entry.model.isEmpty
                        && (entry.model == model || (entry.model.count >= 4 && name.contains(entry.model))) {
                offer(product.classification, .brandModel, learned: product.learned, score: 1,
                      facts: product.facts.filter { Self.modelFacts.contains($0.key) })
            } else if sameBrand && !shared.isEmpty {
                offer(product.classification, .brandName, learned: product.learned, score: shared.count)
            } else if !shared.isEmpty && (shared.count >= 2 || shared == entry.words || shared == words) {
                offer(product.classification, .keywords, learned: product.learned, score: shared.count)
            } else if sameBrand {
                offer(product.classification, .brand, learned: product.learned, score: 1)
            }
        }
        for phrase in phrases where !phrase.words.isEmpty && phrase.words.isSubset(of: words) {
            offer(phrase.classification, .keywords, learned: false, score: phrase.words.count)
        }

        let current = query.classification
        let ranked = best.filter { type, _ in
            // Once a type is chosen, only offer to narrow it down.
            guard let current = current else { return true }
            return type.hasPrefix(current + "/")
        }.filter { type, match in
            // "Cable" also matches its parent category. Keep the specific one.
            !best.contains { $0.key.hasPrefix(type + "/") && $0.value.reason <= match.reason }
        }.map { type, match -> Suggestion in
            var agreed = match.facts.first ?? [:]
            for facts in match.facts.dropFirst() { agreed = agreed.filter { facts[$0.key] == $0.value } }
            return Suggestion(classification: type, reason: match.reason, learned: match.learned,
                              facts: agreed, score: match.score)
        }.sorted {
            if $0.reason != $1.reason { return $0.reason < $1.reason }
            if $0.learned != $1.learned { return $0.learned }   // what this collection confirmed
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.classification < $1.classification
        }
        return Array(ranked.prefix(limit))
    }

    /// Nothing separates the first two, so neither should look preferred.
    static func isTie(_ list: [Suggestion]) -> Bool {
        guard list.count > 1 else { return false }
        return list[0].reason == list[1].reason && list[0].learned == list[1].learned && list[0].score == list[1].score
    }

    /// Adds a picked suggestion's facts without replacing anything entered.
    static func apply(_ suggestion: Suggestion, to attributes: [String: String]?) -> [String: String]? {
        let fields = Set(Taxonomy.node(id: suggestion.classification)?.allFields.map(\.id) ?? [])
        var updated = attributes ?? [:]
        for (key, value) in suggestion.facts where fields.contains(key) && (updated[key] ?? "").isEmpty {
            updated[key] = value
        }
        return updated.isEmpty ? nil : updated
    }

    // MARK: Text

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func squash(_ text: String) -> String { fold(text).filter { $0.isLetter || $0.isNumber } }

    static func brandKey(_ brand: String) -> String {
        let folded = fold(brand).trimmingCharacters(in: .whitespaces)
        return squash(CatalogData.aliases[folded] ?? brand)
    }

    /// Meaningful words, singular, without fillers that fit many types.
    static func words(_ text: String) -> Set<String> {
        Set(fold(text).components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map(singular).filter { $0.count > 1 && !CatalogData.fillers.contains($0) })
    }

    private static func singular(_ word: String) -> String {
        guard word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") else { return word }
        if word.hasSuffix("ies"), word.count > 4 { return word.dropLast(3) + "y" }
        if ["xes", "ches", "shes", "sses"].contains(where: word.hasSuffix) { return String(word.dropLast(2)) }
        return String(word.dropLast())
    }

    /// Each type's own name, split where it lists alternatives, plus synonyms.
    private static let builtInPhrases: [(words: Set<String>, classification: String)] = {
        var result = [(words: Set<String>, classification: String)]()
        func visit(_ node: TaxonomyNode) {
            for part in node.name.components(separatedBy: CharacterSet(charactersIn: "/&")) {
                result.append((words(part), node.id))
            }
            node.children.forEach(visit)
        }
        // Top levels are too broad to suggest.
        for root in Taxonomy.roots where !Taxonomy.isTest(root.id) { root.children.forEach(visit) }
        for (phrase, type) in CatalogData.synonyms { result.append((words(phrase), type)) }
        return result.filter { !$0.words.isEmpty }
    }()
}

/// General knowledge only. Types are taxonomy ids; tests check that they exist.
enum CatalogData {
    static let fillers: Set<String> = [
        "the", "and", "for", "with", "of", "in", "new", "other", "pack", "set", "pro", "mini", "max", "plus",
        "accessory", "part", "supply", "storage", "gear", "general", "type", "item", "product", "alternative",
        "black", "white", "red", "blue", "green", "gray", "grey", "silver", "gold", "pink", "purple", "orange",
        "small", "medium", "large", "oz", "ml", "mg", "kg", "ft", "cm", "mm",
    ]

    /// Other spellings of a brand, folded to lowercase.
    static let aliases: [String: String] = [
        "hewlett packard": "HP", "hewlett-packard": "HP", "lg electronics": "LG", "p&g": "Procter & Gamble",
        "western digital": "WD", "black and decker": "BLACK+DECKER", "black & decker": "BLACK+DECKER",
        "j&j": "Johnson & Johnson", "johnson and johnson": "Johnson & Johnson", "de walt": "DeWalt",
        "coke": "Coca-Cola", "coca cola": "Coca-Cola", "tp link": "TP-Link",
    ]

    /// Only types a brand is mainly known for. Several types means no single guess.
    static let brands: [(String, [String])] = [
        ("Apple", ["electronics/phones", "electronics/computers"]), ("Samsung", ["electronics/phones", "electronics/tv-video"]),
        ("Sony", ["electronics/audio", "electronics/gaming"]), ("Bose", ["electronics/audio"]),
        ("Sennheiser", ["electronics/audio"]), ("HP", ["electronics/computers", "electronics/peripherals/printer-scanner"]),
        ("Dell", ["electronics/computers"]), ("Lenovo", ["electronics/computers"]), ("Intel", ["electronics/components/cpu"]),
        ("AMD", ["electronics/components"]), ("NVIDIA", ["electronics/components/gpu"]), ("Logitech", ["electronics/peripherals"]),
        ("Anker", ["electronics/cables-chargers"]), ("LG", ["electronics/tv-video"]), ("WD", ["electronics/components/storage-drive"]),
        ("Zebra", ["electronics/peripherals"]), ("TP-Link", ["electronics/networking"]), ("Nintendo", ["electronics/gaming"]),
        ("Canon", ["electronics/cameras"]), ("Duracell", ["electronics/batteries"]), ("Energizer", ["electronics/batteries"]),
        ("DeWalt", ["tools-hardware/power-tools"]), ("Makita", ["tools-hardware/power-tools"]),
        ("Milwaukee", ["tools-hardware/power-tools"]), ("BLACK+DECKER", ["tools-hardware/power-tools"]),
        ("Stanley", ["tools-hardware/hand-tools"]), ("LEGO", ["toys-games/building-sets"]),
        ("Coca-Cola", ["food-drink/beverages/soda"]), ("Pepsi", ["food-drink/beverages/soda"]),
        ("Red Bull", ["food-drink/beverages/energy-drink"]), ("Colgate", ["personal-care-beauty/oral-care"]),
        ("Crest", ["personal-care-beauty/oral-care"]), ("Gillette", ["personal-care-beauty/shaving"]),
        ("Tide", ["household/laundry"]), ("Johnson & Johnson", ["drugs-medicine/first-aid"]),
        ("Fender", ["musical-instruments/guitars-bass"]), ("Yamaha", ["musical-instruments"]),
        ("Nike", ["clothing-accessories"]), ("Adidas", ["clothing-accessories"]), ("Procter & Gamble", ["household", "personal-care-beauty"]),
    ]

    static let synonyms: [(String, String)] = [
        ("smartphone", "electronics/phones"), ("iphone", "electronics/phones"), ("notebook computer", "electronics/computers/laptop"),
        ("macbook", "electronics/computers/laptop"), ("ipad", "electronics/computers/tablet"),
        ("earphone", "electronics/audio/earbuds"), ("headset", "electronics/audio/headphones"),
        ("television", "electronics/tv-video/tv"), ("ssd", "electronics/components/storage-drive"),
        ("hard drive", "electronics/components/storage-drive"), ("graphics card", "electronics/components/gpu"),
        ("processor", "electronics/components/cpu"), ("ram", "electronics/components/memory"),
        ("charging cable", "electronics/cables-chargers/cable"), ("usb cable", "electronics/cables-chargers/cable"),
        ("portable charger", "electronics/cables-chargers/power-bank"), ("label printer", "electronics/peripherals/printer-scanner"),
        ("vape battery", "drugs-medicine/cannabis/accessory/battery"), ("510 battery", "drugs-medicine/cannabis/accessory/battery"),
        ("rolling paper", "drugs-medicine/cannabis/accessory/papers-cones"), ("vape cart", "drugs-medicine/cannabis/cartridge"),
        ("preroll", "drugs-medicine/cannabis/pre-roll"), ("ibuprofen", "drugs-medicine/over-the-counter/pain-relief"),
        ("acetaminophen", "drugs-medicine/over-the-counter/pain-relief"), ("antihistamine", "drugs-medicine/over-the-counter/allergy"),
        ("body spray", "personal-care-beauty/fragrance"), ("antiperspirant", "personal-care-beauty/deodorant"),
        ("perfume", "personal-care-beauty/fragrance"), ("cologne", "personal-care-beauty/fragrance"),
        ("detergent", "household/laundry"), ("light bulb", "household/lighting"), ("lamp", "household/lighting"),
        ("cordless drill", "tools-hardware/power-tools"), ("drill", "tools-hardware/power-tools"),
        ("screwdriver", "tools-hardware/hand-tools"), ("hammer", "tools-hardware/hand-tools"),
        ("wrench", "tools-hardware/hand-tools"), ("tape measure", "tools-hardware/measuring"),
        ("screw", "tools-hardware/fasteners"), ("nail", "tools-hardware/fasteners"), ("duct tape", "tools-hardware/adhesives-tape"),
        ("shoe", "clothing-accessories/footwear"), ("sneaker", "clothing-accessories/footwear"),
        ("jacket", "clothing-accessories/outerwear"), ("t shirt", "clothing-accessories/tops"),
        ("jean", "clothing-accessories/bottoms"), ("backpack", "clothing-accessories/bags-wallets"),
        ("guitar", "musical-instruments/guitars-bass"), ("vinyl record", "books-media/music"),
        ("paperback", "books-media/books"), ("printer ink", "office-school/ink-toner"), ("toner", "office-school/ink-toner"),
        ("passport", "documents-ids/identification"), ("jigsaw", "toys-games/puzzles"),
    ]
}
