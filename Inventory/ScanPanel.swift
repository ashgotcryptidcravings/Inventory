import SwiftUI

/// Side panel showing the last scanned object: its details (or "New") and a
/// freshly drawn copy of its barcode / QR code. The pencil opens the editor.
struct ScanPanel: View {
    @EnvironmentObject var store: InventoryStore

    static let width: CGFloat = 340

    /// The saved item, or the unsaved new one for an unknown code.
    let item: InventoryItem
    let isNew: Bool
    /// Shown as a sheet (iPhone) rather than a side column.
    var inSheet = false
    let onEdit: () -> Void
    var onPrintLabel: () -> Void = {}
    var onLabel: () -> Void = {}
    let onStock: (StockRequest) -> Void
    let onClose: () -> Void

    /// The code shown large in the quick view card, if one is open.
    @State private var quickView: QuickCode?
    @State private var restoreError: String?

    struct QuickCode: Identifiable {
        let kind: CodeKind
        let code: String
        var id: String { kind.rawValue + "|" + code }
    }

    private var printable: Bool { item.hasCode && !Taxonomy.isTest(item.classification) && !item.isArchived }

    /// Code and details scroll under the header, so a short window can still
    /// reach everything.
    private var scrollingContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if item.isArchived { archivedNotice }
            // Tap a code for the quick view card.
            if Taxonomy.isTest(item.classification), let code = item.barcode {
                AllCodesGrid(code: code, columns: 2) { kind, value in
                    quickView = QuickCode(kind: kind, code: value)
                }
            } else if let code = item.barcode, !code.isEmpty {
                CodeView(code: code, kind: item.codeKind, explicitKind: item.codeType != nil)
                    .contentShape(Rectangle())
                    .onTapGesture { quickView = QuickCode(kind: item.codeKind, code: code) }
                    .help("Show this code larger")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Shows the code larger")
            }
            details
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    var body: some View {
        panel
            .sheet(item: $quickView) { quick in
                CodeQuickView(code: quick.code, kind: quick.kind,
                              onPrint: printable ? {
                                  quickView = nil
                                  // Let the card close before the label sheet opens.
                                  DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onPrintLabel() }
                              } : nil)
            }
    }

    @ViewBuilder private var panel: some View {
        if inSheet {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header.padding([.horizontal, .top], 20)
                    scrollingContent
                }
            }
            .background(Color.panelBackground.ignoresSafeArea())
        } else {
            // The header with Print and Edit stays pinned at the top.
            VStack(alignment: .leading, spacing: 16) {
                header.padding([.horizontal, .top], 20)
                ScrollView { scrollingContent }
            }
                .frame(width: Self.width)
                .frame(maxHeight: .infinity, alignment: .top)
                // Opaque, since it slides in over the grid.
                .background(Color.panelBackground)
                .overlay(Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1), alignment: .leading)
                .shadow(color: .black.opacity(0.35), radius: 8, x: -2)
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                statusBadge
                Text(isNew ? "Unknown item" : (item.name.isEmpty ? "Untitled" : item.name))
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(2)
                // Stock and label are separate facts with separate controls.
                if printable && !isNew {
                    Button(action: onLabel) { LabelBadge(item: item).fixedSize() }
                        .buttonStyle(.plain)
                        .help("Print, verify or report this item's label")
                        .accessibilityHint("Opens the label")
                }
            }
            Spacer()
            // Test objects can't be printed.
            if printable {
                Button(action: onPrintLabel) {
                    Image(systemName: "printer")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.15)))
                }
                .buttonStyle(.plain)
                .help("Print a 40 × 30 mm label")
            }
            // Test objects can only be viewed and deleted. Archived items are restored first.
            if !Taxonomy.isTest(item.classification) && !item.isArchived {
            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .help(isNew ? "Add details and save" : "Edit this item")
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Close")
        }
    }

    // MARK: Archive

    /// A scan or code that matches an archived item lands here, in the panel
    /// itself, because an alert could be dropped while the camera sheet closes.
    private var archivedNotice: some View {
        let conflict = store.restoreConflict(for: item)
        return VStack(alignment: .leading, spacing: 10) {
            Text("This item is in the Archive. Restore it with its photo, stock and details?")
                .fixedSize(horizontal: false, vertical: true)
            if item.stockLocked {
                Text("It was archived while Missing and stays Missing until you mark it found.")
                    .font(.callout).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = conflict.map({ ArchiveProblem.codeInUse($0.displayName).localizedDescription }) ?? restoreError {
                Text(problem).font(.callout).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Restore") {
                    restoreError = nil
                    if !store.unarchive(item.id) {
                        restoreError = store.storageError
                        store.storageError = nil
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(conflict != nil)
                Button("Cancel", action: onClose)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inventoryFieldBox()
    }

    // MARK: Status

    private var badge: (text: String, color: Color, textColor: Color) {
        if isNew { return ("NEW", .orange, .black) }
        if item.isArchived { return ("ARCHIVED", .gray, .white) }
        if Taxonomy.isTest(item.classification) { return ("TEST IDENTIFIER", .purple, .white) }
        switch item.itemStatus {
        case .missing: return ("MISSING", .yellow, .black)
        case .outOfStock: return ("OUT OF STOCK", .red, .white)
        case nil: return (item.stockStatusName.uppercased(), Color.green.opacity(0.8), .black)
        }
    }

    @ViewBuilder private var statusBadge: some View {
        let style = badge
        let capsule = Text(style.text)
            .font(.system(size: 11, weight: .bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(style.color))
            .foregroundColor(style.textColor)
        if isNew || item.isArchived || Taxonomy.isTest(item.classification) {
            capsule
        } else {
            Menu {
                StockStatusActions(item: item, onStock: onStock)
                Button { onStock(StockRequest(item: item, mode: .amount)) } label: {
                    Label("Stock Amount · \(item.stockDescription)", systemImage: "number")
                }
            } label: { capsule }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Review stock amount and status")
            .accessibilityLabel("Stock Status, \(item.stockStatusName)")
        }
    }

    @ViewBuilder
    private var details: some View {
        HStack(alignment: .top, spacing: 12) {
            ItemPhoto(image: isNew ? nil : store.image(for: item))
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            if isNew {
                Text("This code isn't in your inventory yet. Select the pencil to add its details.")
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    if !item.manufacturer.isEmpty { row("Brand", item.manufacturer) }
                    row(item.stockLocked ? "Last known" : "Stock", item.stockDescription)
                    if let worth = item.worthDescription() { row("Worth each", worth) }
                    if item.stockAmount != 1, !item.stockLocked, let total = item.stockWorth {
                        row("Stock value", Money.text(total, currency: item.currency))
                    }
                    row("Logged", item.loggingDate.formatted(date: .abbreviated, time: .omitted))
                    if item.hasGeneratedCode { row("Code", "Generated by Inventory") }
                    if item.isArchived, let status = item.itemStatus { row("Status", status.name) }
                    if let date = item.archivedAt { row("Archived", date.formatted(date: .abbreviated, time: .omitted)) }
                }
            }
        }
        if !isNew {
            if let node = item.classificationNode {
                HStack(spacing: 8) {
                    if let glyph = node.effectiveGlyph { GlyphBadge(glyph: glyph, size: 10) }
                    Text(node.pathName)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    if let option = item.badgeOption, let glyph = option.glyph {
                        GlyphBadge(glyph: glyph, tint: option.tint, size: 10)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(item.attributeSummary, id: \.label) { entry in
                        row(entry.label, entry.value)
                    }
                }
            }
            if !item.details.isEmpty {
                Text(item.details)
                    .foregroundColor(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundColor(.secondary)
            Text(value)
        }
        .font(.system(size: 13))
    }
}

/// Test objects: one value drawn in every symbology, in a grid. Each code
/// scales to its cell at whole screen pixels per module. Types that can't hold
/// the value say so instead of repeating a fallback.
struct AllCodesGrid: View {
    let code: String
    let columns: Int
    /// False in New Item Setup: spelled retail codes show only their bars.
    var showsSpelledDigits = true
    /// Called with the kind and drawn value when a code is tapped.
    var onSelect: ((CodeKind, String) -> Void)? = nil
    @State private var width: CGFloat = 0
    private let spacing: CGFloat = 12

    private struct Entry {
        let kind: CodeKind
        let code: String
        /// The letters a digits-only code spells, when it stands in for the value.
        let spells: String?
        var drawable: Bool { CodeRenderer.canDraw(code, as: kind) }
    }

    /// QR, Code 128 and PDF417, then the spelled retail codes, with Aztec last
    /// so it sits centered on its own row. Anything undrawable follows as a note.
    private var entries: [Entry] {
        let order: [CodeKind] = [.qr, .code128, .pdf417, .ean13, .upcA, .ean8, .aztec]
        let all = (order + CodeKind.allCases.filter { !order.contains($0) }).map { kind -> Entry in
            if CodeRenderer.canDraw(code, as: kind) { return Entry(kind: kind, code: code, spells: nil) }
            if let spelled = RetailCode.spelled(code, for: kind) {
                return Entry(kind: kind, code: spelled.code, spells: spelled.letters)
            }
            return Entry(kind: kind, code: code, spells: nil)
        }
        return all.filter(\.drawable) + all.filter { !$0.drawable }
    }

    var body: some View {
        let cell = max(80, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        // Square codes share one size, so every cell is the same height.
        let side = min(cell - 28, 150)
        let items = entries
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        VStack(spacing: spacing) {
            ForEach(rows.indices, id: \.self) { index in
                // A short last row is centered.
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(rows[index], id: \.kind) { entry in
                        if let onSelect = onSelect, entry.drawable {
                            cellView(entry, cell: cell, side: side).frame(width: cell)
                                .contentShape(Rectangle())
                                .onTapGesture { onSelect(entry.kind, entry.code) }
                                .help("Show this code larger")
                                .accessibilityAddTraits(.isButton)
                        } else {
                            cellView(entry, cell: cell, side: side).frame(width: cell)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { width = proxy.size.width }
                .onChange(of: proxy.size.width) { width = $0 }
        })
    }

    private func cellView(_ entry: Entry, cell: CGFloat, side: CGFloat) -> some View {
        Group {
            if entry.drawable {
                VStack(spacing: 4) {
                    CodeView(code: entry.code, kind: entry.kind, maxWidth: cell - 16,
                             max2D: side - 16, barHeight: side * 0.55, slotHeight: side + 12,
                             showsValue: entry.spells == nil || showsSpelledDigits)
                    if let letters = entry.spells {
                        Text("Spells \u{201C}\(letters)\u{201D}")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .help("Each letter as its alphabet position, A = 1 to Z = 26")
                    }
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "nosign").font(.system(size: 22))
                    Text(entry.kind.name).font(.caption.weight(.semibold))
                    Text("Can't encode this value").font(.caption2)
                }
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, minHeight: 90)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: entry.drawable ? side + 12 + 86 : 0)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.05)))
    }
}

/// The quick view card: one code drawn large with its string beneath, a print
/// button in the top-left corner and Close in the top-right.
struct CodeQuickView: View {
    let code: String
    let kind: CodeKind
    /// Nil hides the print button (test objects, items without a code).
    let onPrint: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let onPrint = onPrint {
                    Button(action: onPrint) {
                        Image(systemName: "printer")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.white.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .help("Print a 40 × 30 mm label")
                    .accessibilityLabel("Print label")
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.secondary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
            }
            Spacer(minLength: 12)
            CodeView(code: code, kind: kind, maxWidth: 380, max2D: 260, barHeight: 150, showsKind: false)
            Spacer(minLength: 12)
        }
        .padding(18)
        .foregroundColor(.white)
        #if os(macOS)
        .frame(width: 440, height: 420)
        #else
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        #endif
        .background(Color.panelBackground.ignoresSafeArea())
    }
}

/// A redrawn barcode / QR code with its value and symbology underneath.
struct CodeView: View {
    let code: String
    let kind: CodeKind
    /// False when the kind was guessed from the value.
    var explicitKind = true
    var maxWidth: CGFloat = 300
    /// Largest side for QR and Aztec codes.
    var max2D: CGFloat = 220
    /// Height of linear barcodes.
    var barHeight: CGFloat = 100
    /// A fixed height for the drawn code, so codes line up across a grid row.
    var slotHeight: CGFloat? = nil
    /// False to draw the code without its value written underneath.
    var showsValue = true
    /// False to leave out the symbology line.
    var showsKind = true
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(spacing: 8) {
            if let (image, drawn) = CodeRenderer.image(for: code, kind: kind) {
                let size = displaySize(image, drawn)
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                    .padding(14)
                    .background(Color.white)
                    .cornerRadius(10)
                    .frame(height: slotHeight)
                if showsValue {
                    Text(code)
                        .font(.system(size: 13, design: .monospaced))
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                if showsKind {
                    Text(drawn.name + (drawn != kind ? " (couldn't draw as \(kind.name))" : explicitKind ? "" : " · detected"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Whole screen pixels per module so the bars stay crisp.
    private func displaySize(_ image: CGImage, _ kind: CodeKind) -> CGSize {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let pixel = 1 / max(displayScale, 1)
        let available = maxWidth - 28
        let crisp = ((available / w) / pixel).rounded(.down) * pixel
        // Below one pixel per module, shrink to fit rather than overflow.
        let module = crisp >= pixel ? crisp : available / w
        if kind.is2D {
            let side = min(module * w, max2D)
            let snapped = (side / w / pixel).rounded(.down) * pixel * w
            let final = snapped > 0 ? snapped : side
            return CGSize(width: final, height: final)
        }
        let height: CGFloat = kind == .pdf417 ? module * h : barHeight
        return CGSize(width: module * w, height: height)
    }

}

struct StockRequest: Identifiable {
    enum Mode { case amount, restock, found }
    let id = UUID()
    let item: InventoryItem
    let mode: Mode
}

/// The list and the live detail panel expose the same legal transitions.
struct StockStatusActions: View {
    @EnvironmentObject private var store: InventoryStore
    let item: InventoryItem
    let onStock: (StockRequest) -> Void

    var body: some View {
        if item.stockLocked {
            Button { onStock(StockRequest(item: item, mode: .found)) } label: {
                Label("Mark Found", systemImage: "checkmark.circle")
            }
        } else {
            if item.itemStatus == .outOfStock || item.stockAmount == 0 {
                Button { onStock(StockRequest(item: item, mode: .restock)) } label: {
                    Label("Restock", systemImage: "plus.circle")
                }
            }
            Button { store.updateStock(.missing, for: item) } label: {
                Label("Mark Missing", systemImage: "questionmark.circle")
            }
            Button { store.updateStock(.outOfStock, for: item) } label: {
                Label("Mark Out of Stock", systemImage: "exclamationmark.triangle")
            }
            .disabled(item.itemStatus == .outOfStock && item.stockAmount == 0)
        }
    }
}

struct StockSheet: View {
    @EnvironmentObject private var store: InventoryStore
    @Environment(\.dismiss) private var dismiss
    let request: StockRequest
    @State private var text: String
    @State private var found: InventoryItem?

    init(request: StockRequest) {
        self.request = request
        _text = State(initialValue: request.mode == .restock ? "" : request.item.stockText)
    }

    private var original: InventoryItem { found ?? request.item }
    private var current: InventoryItem? { store.items.first { $0.id == original.id } }
    private var restocking: Bool { request.mode == .restock }
    private var title: String {
        if found != nil { return "Review Stock" }
        if request.mode == .found { return "Mark Found" }
        return restocking ? "Restock" : "Stock Amount"
    }
    private var action: StockAction? {
        if original.stockLocked { return .found }
        guard let action = try? StockAction.parse(text, restocking: restocking),
              (try? original.applyingStock(action)) != nil else { return nil }
        return action
    }

    var body: some View {
        #if os(macOS)
        content.padding(24).frame(width: 420)
        #else
        ScrollView { content.padding(20) }
            .background(Color.appBackground.ignoresSafeArea())
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.title2.bold())
            Text(original.name.isEmpty ? "Untitled" : original.name).font(.headline)
            if current != original {
                Text(StockProblem.stale.rawValue).foregroundColor(.orange)
            } else {
                if found != nil {
                    Text("Marked Found. Keep the saved amount or adjust it below.")
                } else if !original.stockLocked {
                    Text("Current amount · \(original.stockDescription)").foregroundColor(.secondary)
                }
                StockAmountField(item: original, text: $text, restocking: restocking)
                if original.stockLocked, let result = try? original.applyingStock(.found) {
                    Text("Mark Found keeps the last amount and sets the status to \(result.stockStatusName).")
                }
            }
            HStack {
                Button(found != nil && text == original.stockText ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(original.stockLocked ? "Mark Found" : "Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(current != original || action == nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert("Stock", isPresented: Binding(get: { store.storageError != nil },
                                             set: { if !$0 { store.storageError = nil } })) {
            Button("OK") {}
        } message: { Text(store.storageError ?? "") }
    }

    private func save() {
        guard let action = action, store.updateStock(action, for: original) else { return }
        if action == .found {
            // Found is committed separately. Cancelling reconciliation cannot
            // change the frozen count or accidentally mark the item missing again.
            found = current
        } else {
            dismiss()
        }
    }
}
