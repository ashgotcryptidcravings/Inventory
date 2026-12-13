import SwiftUI

/// Pick an item's classification (Category › Subcategory › Type…) and fill in
/// the fields that classification brings (e.g. Strain and Genre for a Cartridge).
struct ClassificationEditor: View {
    @Binding var classification: String?
    @Binding var attributes: [String: String]?

    private var node: TaxonomyNode? { Taxonomy.node(id: classification) }

    /// One picker per level: the options at that level and what's selected there.
    private var levels: [(options: [TaxonomyNode], selected: TaxonomyNode?)] {
        let path = node?.path ?? []
        var result: [(options: [TaxonomyNode], selected: TaxonomyNode?)] = []
        var options = Taxonomy.roots
        var depth = 0
        while !options.isEmpty {
            let selected = depth < path.count ? path[depth] : nil
            result.append((options, selected))
            guard let chosen = selected else { break }
            options = chosen.children
            depth += 1
        }
        return result
    }

    private let fieldColumns = [GridItem(.adaptive(minimum: 200), spacing: 14, alignment: .topLeading)]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Cascading pickers
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10, alignment: .leading)],
                      alignment: .leading, spacing: 10) {
                ForEach(Array(levels.enumerated()), id: \.offset) { depth, level in
                    levelPicker(depth: depth, options: level.options, selected: level.selected)
                }
            }

            // Fields of the chosen classification
            if let node = node, !node.allFields.isEmpty {
                LazyVGrid(columns: fieldColumns, alignment: .leading, spacing: 12) {
                    ForEach(node.allFields) { field in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(.white.opacity(0.85))
                            editor(for: field)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Classification pickers

    private func levelPicker(depth: Int, options: [TaxonomyNode], selected: TaxonomyNode?) -> some View {
        let binding = Binding<String>(
            get: { selected?.id ?? "" },
            set: { id in
                if id.isEmpty {
                    // Clearing a level keeps the level above it.
                    classification = depth == 0 ? nil : node?.path[depth - 1].id
                } else {
                    classification = id
                }
            })
        return Picker(selection: binding) {
            Text(depth == 0 ? "Unclassified" : "Any").tag("")
            Divider()
            ForEach(options) { option in
                Label(option.name, systemImage: (option.glyph ?? option.effectiveGlyph)?.symbolName ?? "circle")
                    .tag(option.id)
            }
        } label: {
            EmptyView()
        }
        .labelsHidden()
        .inventoryFieldBox()
    }

    // MARK: - Field editors

    private func value(_ id: String) -> Binding<String> {
        Binding(
            get: { attributes?[id] ?? "" },
            set: { newValue in
                var updated = attributes ?? [:]
                let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { updated.removeValue(forKey: id) } else { updated[id] = newValue }
                attributes = updated.isEmpty ? nil : updated
            })
    }

    @ViewBuilder
    private func editor(for field: FieldSpec) -> some View {
        switch field.kind {
        case .text(let placeholder):
            TextField(placeholder, text: value(field.id))
                .textFieldStyle(.plain)
                .inventoryFieldBox()

        case .number(let unit):
            HStack(spacing: 6) {
                TextField("0", text: numeric(field.id))
                    .textFieldStyle(.plain)
                if !unit.isEmpty { Text(unit).foregroundColor(.secondary) }
            }
            .inventoryFieldBox()

        case .date:
            DateField(value: value(field.id))

        case .multiChoice(let options):
            MultiChoiceMenu(options: options, value: value(field.id))

        case .choice(let options):
            Picker(selection: value(field.id)) {
                Text("—").tag("")
                ForEach(options) { option in
                    if let glyph = option.glyph {
                        Label(option.name, systemImage: glyph.symbolName).tag(option.id)
                    } else {
                        Text(option.name).tag(option.id)
                    }
                }
            } label: { EmptyView() }
            .labelsHidden()
            .inventoryFieldBox()
        }
    }

    /// Text binding that only keeps digits and one decimal point.
    private func numeric(_ id: String) -> Binding<String> {
        let base = value(id)
        return Binding(
            get: { base.wrappedValue },
            set: { newValue in
                var seenDot = false
                base.wrappedValue = newValue.filter { ch in
                    if ch == "." { defer { seenDot = true }; return !seenDot }
                    return ch.isNumber
                }
            })
    }
}

/// An optional date stored as "yyyy-MM-dd".
private struct DateField: View {
    @Binding var value: String

    private static let format: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    var body: some View {
        HStack(spacing: 6) {
            if let date = Self.format.date(from: value) {
                DatePicker("", selection: Binding(get: { date },
                                                  set: { value = Self.format.string(from: $0) }),
                           displayedComponents: .date)
                    .platformFieldDatePickerStyle()
                    .labelsHidden()
                Button { value = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .help("Clear")
            } else {
                Button("Set date") { value = Self.format.string(from: Date()) }
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                Spacer(minLength: 0)
            }
        }
        .inventoryFieldBox()
    }
}

/// A small round badge with an SF Symbol, used on tiles and in the panel.
struct GlyphBadge: View {
    let glyph: Glyph
    var tint: Color? = nil
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: glyph.symbolName)
            .font(.system(size: size, weight: .semibold))
            .foregroundColor(tint == nil ? .black : .white)
            .frame(width: size * 2, height: size * 2)
            .background(Circle().fill(tint ?? Color.white))
            .overlay(Circle().stroke(Color.white.opacity(tint == nil ? 0 : 0.9), lineWidth: 1.5))
            .shadow(color: .black.opacity(0.3), radius: 2)
    }
}

/// A menu of options where any number can be ticked (stored comma-separated).
private struct MultiChoiceMenu: View {
    let options: [ChoiceOption]
    @Binding var value: String

    private var selected: [String] { value.split(separator: ",").map(String.init) }

    var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    toggle(option.id)
                } label: {
                    if selected.contains(option.id) {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
            if !selected.isEmpty {
                Divider()
                Button("Clear All") { value = "" }
            }
        } label: {
            Text(selected.isEmpty ? "Select…"
                 : selected.compactMap { id in options.first { $0.id == id }?.name }.joined(separator: ", "))
                .lineLimit(2)
        }
        .menuStyle(.borderlessButton)
        .inventoryFieldBox()
    }

    private func toggle(_ id: String) {
        var ids = selected
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) } else { ids.append(id) }
        // Keep the catalog's order.
        value = options.map(\.id).filter(ids.contains).joined(separator: ",")
    }
}
