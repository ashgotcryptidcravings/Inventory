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
    let onClose: () -> Void

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            CodeView(code: item.barcode ?? "", kind: item.codeKind, explicitKind: item.codeType != nil)
            details
            Spacer(minLength: 0)
        }
        .padding(20)
    }

    var body: some View {
        if inSheet {
            ScrollView { content }
                .background(Color.panelBackground.ignoresSafeArea())
        } else {
            content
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
                Text(isNew ? "NEW" : "IN INVENTORY")
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(isNew ? Color.orange : Color.green.opacity(0.8)))
                    .foregroundColor(.black)
                Text(isNew ? "Unknown item" : (item.name.isEmpty ? "Untitled" : item.name))
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(2)
            }
            Spacer()
            if item.hasCode {
                Button(action: onPrintLabel) {
                    Image(systemName: "printer")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.15)))
                }
                .buttonStyle(.plain)
                .help("Print a 40 × 30 mm label")
            }
            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .help(isNew ? "Add details and save" : "Edit this item")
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

    @ViewBuilder
    private var details: some View {
        if isNew {
            Text("This code isn't in your inventory yet. Click the pencil to add its details.")
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .top, spacing: 12) {
                if let image = store.image(for: item) {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    if !item.manufacturer.isEmpty { row("Brand", item.manufacturer) }
                    if let stock = item.stockAmount { row("Stock", "\(stock) units") }
                    if let worth = item.averageWorth { row("Worth", String(format: "$%.2f", worth)) }
                    row("Logged", item.loggingDate.formatted(date: .abbreviated, time: .omitted))
                }
            }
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
                    .lineLimit(6)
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

/// A redrawn barcode / QR code with its value and symbology underneath.
struct CodeView: View {
    let code: String
    let kind: CodeKind
    /// False when the kind was guessed from the value.
    var explicitKind = true
    var maxWidth: CGFloat = 300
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
                Text(code)
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                Text(drawn.name + (drawn != kind ? " (couldn't draw as \(kind.name))" : explicitKind ? "" : " · detected"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Whole screen pixels per module so the bars stay crisp.
    private func displaySize(_ image: CGImage, _ kind: CodeKind) -> CGSize {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let pixel = 1 / max(displayScale, 1)
        let available = maxWidth - 28
        let module = max(pixel, ((available / w) / pixel).rounded(.down) * pixel)
        if kind.is2D {
            let side = min(module * w, 220)
            let snapped = (side / w / pixel).rounded(.down) * pixel * w
            return CGSize(width: snapped, height: snapped)
        }
        let height: CGFloat = kind == .pdf417 ? module * h : 100
        return CGSize(width: module * w, height: height)
    }

}
