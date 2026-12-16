import SwiftUI

/// Pick an item's classification (Category › Subcategory › Type…) and fill in
/// the fields that classification brings (e.g. Strain and Genre for a Cartridge).
struct ClassificationEditor: View {
    enum Style {
        /// Compact system menus, one per level (the full edit form).
        case menus
        /// Tappable tiles that drill down a level at a time (New Item Setup).
        case tiles
    }

    @Binding var classification: String?
    @Binding var attributes: [String: String]?
    var style: Style = .menus
    /// Tile and breadcrumb color, so New Item Setup can theme it.
    var accent: Color = .accentColor

    private var node: TaxonomyNode? { Taxonomy.node(id: classification) }

    /// One picker per level: the options at that level and what's selected there.
    private var levels: [(options: [TaxonomyNode], selected: TaxonomyNode?)] {
        let path = node?.path ?? []
        var result: [(options: [TaxonomyNode], selected: TaxonomyNode?)] = []
        var options = Taxonomy.pickableRoots(current: classification)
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
            switch style {
            case .menus:
                // Cascading pickers
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10, alignment: .leading)],
                          alignment: .leading, spacing: 10) {
                    ForEach(Array(levels.enumerated()), id: \.offset) { depth, level in
                        levelPicker(depth: depth, options: level.options, selected: level.selected)
                    }
                }
            case .tiles:
                tileBrowser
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

    /// Every classification change goes through here.
    private func choose(_ id: String?) {
        classification = id
    }

    private func levelPicker(depth: Int, options: [TaxonomyNode], selected: TaxonomyNode?) -> some View {
        let binding = Binding<String>(
            get: { selected?.id ?? "" },
            set: { id in
                if id.isEmpty {
                    // Clearing a level keeps the level above it.
                    choose(depth == 0 ? nil : node?.path[depth - 1].id)
                } else {
                    choose(id)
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
        .pickerStyle(.menu)
        .fixedSize()
    }

    // MARK: - Tiles

    /// Chosen levels as a breadcrumb of capsules (tap one to choose again from
    /// there), then tiles for the next level down.
    @ViewBuilder private var tileBrowser: some View {
        let path = node?.path ?? []
        if !path.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(path.enumerated()), id: \.offset) { depth, step in
                    if depth > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white.opacity(0.4))
                    }
                    Button { withAnimation(.easeOut(duration: 0.2)) { choose(depth == 0 ? nil : path[depth - 1].id) } } label: {
                        Label(step.name, systemImage: step.effectiveGlyph?.symbolName ?? "circle")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(accent.opacity(depth == path.count - 1 ? 1 : 0.35)))
                            .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                    .help("Choose a different \(depth == 0 ? "category" : "type")")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        let options = node?.children ?? Taxonomy.pickableRoots(current: classification)
        if !options.isEmpty {
            Text(path.isEmpty ? "Category" : "Narrow it down (optional)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white.opacity(0.6))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 10)], spacing: 10) {
                ForEach(options) { option in
                    Button { withAnimation(.easeOut(duration: 0.2)) { choose(option.id) } } label: {
                        VStack(spacing: 8) {
                            Image(systemName: (option.glyph ?? option.effectiveGlyph)?.symbolName ?? "circle")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 42, height: 42)
                                .background(Circle().fill(accent.opacity(0.85)))
                            Text(option.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.white)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 92)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.fieldBackground))
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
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
        if Taxonomy.isTest(classification) {
            // Test objects take free text in every field, numbers and choices included.
            TextField(field.label, text: value(field.id))
                .textFieldStyle(.plain)
                .inventoryFieldBox()
        } else {
            typedEditor(for: field)
        }
    }

    @ViewBuilder
    private func typedEditor(for field: FieldSpec) -> some View {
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
            .pickerStyle(.menu)
            .fixedSize()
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
