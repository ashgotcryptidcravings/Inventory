import CoreGraphics
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Draws a 1⅝ × 1³⁄₁₆ inch sticker: item name, its barcode / QR code, and the code as text.
///
/// Everything is drawn as vector graphics, and each bar/module is a whole number
/// of printer dots wide (at the chosen printer resolution) so thermal printers
/// reproduce the code exactly.
enum LabelRenderer {
    static let widthMM: CGFloat = 25.4 * 13 / 8
    static let heightMM: CGFloat = 25.4 * 19 / 16
    static let size = CGSize(width: widthMM / 25.4 * 72, height: heightMM / 25.4 * 72)   // points

    struct Result {
        /// The symbology actually printed (may differ from the item's, see notes).
        let kind: CodeKind
        /// Things the user should know, e.g. a fallback or very thin bars.
        let notes: [String]
    }

    // MARK: - Output

    static func pdfData(for item: InventoryItem, dpi: CGFloat) -> Data? {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { return nil }
        ctx.beginPDFPage(nil)
        draw(item, in: ctx, dpi: dpi)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// A bitmap at the printer's resolution (or a multiple of it, for previews).
    static func bitmap(for item: InventoryItem, dpi: CGFloat, scale: CGFloat = 1) -> CGImage? {
        let pixelsPerPoint = dpi / 72 * scale
        let width = Int((size.width * pixelsPerPoint).rounded())
        let height = Int((size.height * pixelsPerPoint).rounded())
        guard let ctx = makeGrayContext(width: width, height: height) else { return nil }
        ctx.scaleBy(x: pixelsPerPoint, y: pixelsPerPoint)
        draw(item, in: ctx, dpi: dpi)
        return ctx.makeImage()
    }

    /// PNG at 4× the printer resolution: same dot-exact geometry, but sharp on
    /// screen. Its resolution metadata still makes it 1⅝ × 1³⁄₁₆ inch.
    static func pngData(for item: InventoryItem, dpi: CGFloat) -> Data? {
        bitmap(for: item, dpi: dpi, scale: 4).flatMap { Inventory.pngData(from: $0, dpi: dpi * 4) }
    }

    // MARK: - Drawing

    /// Draws the label with its origin at the bottom-left of `ctx` (in points).
    @discardableResult
    static func draw(_ item: InventoryItem, in ctx: CGContext, dpi: CGFloat) -> Result {
        let dot = 72 / dpi
        let margin = mm(item.codeKind == .pdf417 ? 1.5 : 3)
        let inner = CGRect(origin: .zero, size: size).insetBy(dx: margin, dy: margin)
        let code = item.barcode ?? ""
        var notes: [String] = []

        ctx.saveGState()
        ctx.setFillColor(PlatformColor.white.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.restoreGState()

        var kind = item.codeKind
        var grid = moduleGrid(code: code, kind: kind)
        if let drawn = grid?.kind, drawn != kind { kind = drawn }

        // A 1D code needs ~10 empty modules on each side; if even 1 dot per module
        // doesn't fit, the label uses a QR code instead.
        if let g = grid, !kind.is2D, kind != .pdf417 {
            let modules = CGFloat(g.columns + 20)
            if floor(inner.width / modules / dot) < 1 {
                notes.append("\(kind.name) is too long for this label, so this label uses a QR code. It holds the same value.")
                kind = .qr
                grid = moduleGrid(code: code, kind: .qr)
            }
        }

        let name = item.name.isEmpty ? "Untitled" : item.name
        // Extra lines from the classification, e.g. strain, genre, weight, brand.
        // (Skips values that just repeat the name, e.g. strain == name.)
        let details = item.labelDetails.filter { $0.caseInsensitiveCompare(name) != .orderedSame }
        // Corner symbols (set in TaxonomyCatalog.swift): classification top-right,
        // genre-style badge bottom-right.
        let topRight = item.classificationGlyph
        let bottomRight = item.badgeOption?.glyph
        let corner = mm(4.2)
        let cornerGap = mm(0.8)

        withPlatformContext(ctx) {
            if let glyph = topRight {
                drawGlyph(glyph, in: CGRect(x: inner.maxX - corner, y: inner.maxY - corner, width: corner, height: corner))
            }
            if let glyph = bottomRight {
                drawGlyph(glyph, in: CGRect(x: inner.maxX - corner, y: inner.minY, width: corner, height: corner))
            }
            // Top text stays clear of the top-right symbol (inset both sides to stay centred).
            let topInset = topRight == nil ? 0 : corner + cornerGap
            let topArea = inner.insetBy(dx: topInset, dy: 0)

            guard let g = grid else {
                drawText(([name] + details).joined(separator: "\n"), in: topArea, maxSize: 11, minSize: 6,
                         weight: .bold, alignment: .center, maxLines: 6)
                return
            }
            if kind.is2D {
                // Code bottom-left, filling the height below the name; details and the
                // code's text beside it (aligned to the code's top and bottom); the name
                // centred in the space above.
                let nameHeight = drawText(name, in: topArea, maxSize: 9, minSize: 5.5, weight: .bold,
                                          alignment: .center, maxLines: 2, measureOnly: true)
                let reservedTop = max(nameHeight, topRight == nil ? 0 : corner) + mm(1.2)
                let available = inner.height - reservedTop
                let maxSide = min(available, inner.width * 0.55)
                let cell = max(dot, floor(maxSide / CGFloat(max(g.rows, g.columns)) / dot) * dot)
                let codeWidth = cell * CGFloat(g.columns), codeHeight = cell * CGFloat(g.rows)
                let gap = mm(2)

                // Without details, centre the code + its text as one group.
                var codeX = inner.minX
                if details.isEmpty {
                    let textWidth = min(inner.width - codeWidth - gap, monoWidth(code, size: 8))
                    codeX = inner.minX + max(0, (inner.width - codeWidth - gap - textWidth) / 2)
                }
                let codeRect = CGRect(x: snap(codeX, dot), y: snap(inner.minY + max(0, available - codeHeight) / 2, dot),
                                      width: codeWidth, height: codeHeight)
                fill(g, in: ctx, origin: codeRect.origin, cellWidth: cell, cellHeight: cell)

                drawText(name, in: CGRect(x: topArea.minX, y: codeRect.maxY + mm(0.6),
                                          width: topArea.width, height: inner.maxY - codeRect.maxY - mm(0.6)),
                         maxSize: 9, minSize: 5.5, weight: .bold, alignment: .center, maxLines: 2,
                         verticalCenter: true)

                let columnX = codeRect.maxX + gap
                let column = CGRect(x: columnX, y: codeRect.minY, width: inner.maxX - columnX, height: codeRect.height)
                if details.isEmpty && bottomRight == nil {
                    drawText(code, in: column, maxSize: 8, minSize: 4.5, weight: .medium, monospaced: true,
                             alignment: .left, maxLines: 6, verticalCenter: true)
                } else {
                    // Code text at the bottom, beside the bottom-right symbol.
                    let codeArea = CGRect(x: column.minX, y: column.minY,
                                          width: column.width - (bottomRight == nil ? 0 : corner + cornerGap),
                                          height: column.height)
                    let codeTextHeight = drawText(code, in: codeArea, maxSize: 6, minSize: 4,
                                                  weight: .medium, monospaced: true, alignment: .left,
                                                  maxLines: code.count <= 30 ? 2 : 3, fromBottom: true)
                    let bottomRow = max(codeTextHeight, bottomRight == nil ? 0 : corner)
                    if !details.isEmpty {
                        // Details from the code's top edge, with a little air between lines.
                        drawText(details.joined(separator: "\n"),
                                 in: CGRect(x: column.minX, y: column.minY + bottomRow + mm(1),
                                            width: column.width, height: column.height - bottomRow - mm(1)),
                                 maxSize: 7, minSize: 4.5, weight: .semibold, alignment: .left, maxLines: 7,
                                 lineSpacing: 1.2)
                    }
                }
            } else {
                // Name and details on top, bars in the middle, number at the bottom.
                let bottomInset = bottomRight == nil ? 0 : corner + cornerGap
                let numberArea = inner.insetBy(dx: bottomInset, dy: 0)
                let numberHeight = drawText(code, in: numberArea, maxSize: 7.5, minSize: 5, weight: .regular,
                                            monospaced: true, alignment: .center, maxLines: 1, fromBottom: true)
                // With details, the name gets one line so the bars keep their height.
                let nameLines = details.isEmpty ? 2 : 1
                let nameHeight = drawText(name, in: topArea, maxSize: 9, minSize: 5.5, weight: .bold,
                                          alignment: .center, maxLines: nameLines, measureOnly: true)
                drawText(name, in: CGRect(x: topArea.minX, y: topArea.maxY - nameHeight,
                                          width: topArea.width, height: nameHeight),
                         maxSize: 9, minSize: 5.5, weight: .bold, alignment: .center, maxLines: nameLines)
                var top = inner.maxY - nameHeight
                if !details.isEmpty {
                    let line = details.joined(separator: " · ")
                    // Below the corner symbol the details can use the full width again.
                    let detailsArea = top - inner.maxY + corner > 0 ? topArea : inner
                    let detailsRect = CGRect(x: detailsArea.minX, y: inner.minY,
                                             width: detailsArea.width, height: top - inner.minY)
                    let detailsHeight = drawText(line, in: detailsRect, maxSize: 6.5, minSize: 4.5, weight: .semibold,
                                                 alignment: .center, maxLines: 2, measureOnly: true)
                    drawText(line, in: CGRect(x: detailsArea.minX, y: top - detailsHeight,
                                              width: detailsArea.width, height: detailsHeight),
                             maxSize: 6.5, minSize: 4.5, weight: .semibold, alignment: .center, maxLines: 2)
                    top -= detailsHeight
                }
                top = min(top, inner.maxY - (topRight == nil ? 0 : corner))

                let barsBottom = inner.minY + max(numberHeight, bottomRight == nil ? 0 : corner) + mm(0.6)
                let barsTop = top - mm(0.8)
                let module = floor((kind == .pdf417 ? size.width : inner.width) / CGFloat(g.columns + 20) / dot) * dot
                let maxModule = floor(mm(0.5) / dot) * dot   // keep bars from getting comically wide
                let m = max(dot, min(module, maxModule))
                if m < dot * 2 {
                    notes.append("Bars are only 1 printer dot wide at \(Int(dpi)) dpi, which some scanners struggle with. Choosing QR Code as this item's code type gives a more reliable label.")
                }
                let width = m * CGFloat(g.columns)
                let space = max(dot, barsTop - barsBottom)
                let height = kind == .pdf417 ? space : min(space, mm(12))
                let origin = CGPoint(x: snap((size.width - width) / 2, dot), y: snap(barsBottom + (space - height) / 2, dot))
                if kind == .pdf417 {
                    let cellHeight = min(height / CGFloat(g.rows), m * 3)
                    fill(g, in: ctx, origin: origin, cellWidth: m, cellHeight: cellHeight)
                } else {
                    fill(g, in: ctx, origin: origin, cellWidth: m, cellHeight: height)
                }
            }
        }
        return Result(kind: kind, notes: notes)
    }

    // MARK: - Modules

    struct Grid {
        let rows: Int, columns: Int
        let dark: [Bool]          // row-major, row 0 = top
        let kind: CodeKind
    }

    /// The code's modules, trimmed of any built-in white border.
    static func moduleGrid(code: String, kind: CodeKind) -> Grid? {
        guard let (image, drawn) = CodeRenderer.image(for: code, kind: kind) else { return nil }
        let cg = image
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 255, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h { for x in 0..<w where px[y * w + x] < 128 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= minX, maxY >= minY else { return nil }
        var dark: [Bool] = []
        for y in minY...maxY { for x in minX...maxX { dark.append(px[y * w + x] < 128) } }
        return Grid(rows: maxY - minY + 1, columns: maxX - minX + 1, dark: dark, kind: drawn)
    }

    private static func fill(_ g: Grid, in ctx: CGContext, origin: CGPoint, cellWidth: CGFloat, cellHeight: CGFloat) {
        ctx.saveGState()
        ctx.setShouldAntialias(false)
        ctx.setFillColor(PlatformColor.black.cgColor)
        for row in 0..<g.rows {
            // Merge runs of dark cells into single rectangles.
            var col = 0
            while col < g.columns {
                guard g.dark[row * g.columns + col] else { col += 1; continue }
                let start = col
                while col < g.columns && g.dark[row * g.columns + col] { col += 1 }
                let y = origin.y + CGFloat(g.rows - 1 - row) * cellHeight
                ctx.fill(CGRect(x: origin.x + CGFloat(start) * cellWidth, y: y,
                                width: CGFloat(col - start) * cellWidth, height: cellHeight))
            }
        }
        ctx.restoreGState()
    }

    // MARK: - Text

    /// Draws text, shrinking it until it fits, and returns the height used.
    ///
    /// Names wrap only between words: the size drops until the longest word fits
    /// on a line. Codes (`monospaced`) stay on one line when that's still readable,
    /// and only wrap (anywhere) when they're too long.
    @discardableResult
    private static func drawText(_ text: String, in rect: CGRect, maxSize: CGFloat, minSize: CGFloat,
                                 weight: PlatformFont.Weight, monospaced: Bool = false,
                                 alignment: NSTextAlignment, maxLines: Int,
                                 fromBottom: Bool = false, verticalCenter: Bool = false,
                                 lineSpacing: CGFloat = 0, measureOnly: Bool = false) -> CGFloat {
        guard !text.isEmpty, rect.width > 4 else { return 0 }

        func font(_ size: CGFloat) -> PlatformFont {
            monospaced ? PlatformFont.monospacedSystemFont(ofSize: size, weight: weight)
                       : PlatformFont.systemFont(ofSize: size, weight: weight)
        }
        func attributes(_ size: CGFloat, _ mode: NSLineBreakMode) -> [NSAttributedString.Key: Any] {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = alignment
            paragraph.lineBreakMode = mode
            paragraph.lineSpacing = lineSpacing
            return [.font: font(size), .foregroundColor: PlatformColor.black, .paragraphStyle: paragraph]
        }
        func measure(_ size: CGFloat, _ mode: NSLineBreakMode) -> (height: CGFloat, lines: Int) {
            let bounds = (text as NSString).boundingRect(
                with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin], attributes: attributes(size, mode), context: nil)
            let f = font(size)
            let lineHeight = f.ascender - f.descender + f.leading
            return (ceil(bounds.height), max(1, Int((bounds.height / lineHeight).rounded())))
        }
        func widest(_ size: CGFloat) -> CGFloat {
            text.split(whereSeparator: \.isWhitespace)
                .map { (String($0) as NSString).size(withAttributes: [.font: font(size)]).width }
                .max() ?? 0
        }
        let sizes = Array(stride(from: maxSize, through: minSize, by: -0.25))

        var size = minSize
        var mode: NSLineBreakMode = .byWordWrapping
        var lines = maxLines
        var measured: CGFloat?
        var chosen = false
        if monospaced {
            // One line if it stays readable (≥ 5.5 pt)…
            let singleWidth = { (s: CGFloat) in (text as NSString).size(withAttributes: [.font: font(s)]).width }
            if let s = sizes.first(where: { $0 >= max(minSize, 5.5) && singleWidth($0) <= rect.width }) {
                size = s; mode = .byClipping; lines = 1; chosen = true
            }
            if !chosen { mode = .byCharWrapping }
        }
        if !chosen {
            // …otherwise the largest size where it fits the lines and height (and, for
            // names, where no single word has to be split).
            for s in sizes {
                let m = measure(s, mode)
                // 2 pt of slack: drawing needs slightly more than the measurement.
                if m.lines <= maxLines && m.height + 2 <= rect.height && (monospaced || widest(s) <= rect.width) {
                    size = s; lines = m.lines; measured = m.height; chosen = true
                    break
                }
            }
            if !chosen { mode = monospaced ? .byCharWrapping : .byWordWrapping }
        }

        let f = font(size)
        let lineHeight = f.ascender - f.descender + f.leading
        // A little extra height: drawing needs a fraction more than the measurement,
        // and without it the last line gets dropped.
        let height = min((measured ?? ceil(lineHeight * CGFloat(min(lines, maxLines)))) + 1, rect.height)
            + 0   // (line spacing is included in the measurement)
        if !measureOnly {
            let y = verticalCenter ? rect.midY - height / 2 : fromBottom ? rect.minY : rect.maxY - height
            drawString(text, in: CGRect(x: rect.minX, y: y, width: rect.width, height: height),
                       attributes: attributes(size, mode))
        }
        return height
    }

    // MARK: - Helpers

    private static func mm(_ value: CGFloat) -> CGFloat { value / 25.4 * 72 }

    /// Rounds a position to the printer's dot grid so bars land on whole dots.
    private static func snap(_ value: CGFloat, _ dot: CGFloat) -> CGFloat { (value / dot).rounded() * dot }

    /// Width of `text` on one line in the monospaced label font.
    private static func monoWidth(_ text: String, size: CGFloat) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: PlatformFont.monospacedSystemFont(ofSize: size, weight: .medium)]).width
    }

    /// The context being drawn into (needed to flip UIKit drawing on iOS).
    private static var currentContext: CGContext?

    /// Runs drawing code with `ctx` as the platform's current graphics context.
    private static func withPlatformContext(_ ctx: CGContext, _ body: () -> Void) {
        currentContext = ctx
        defer { currentContext = nil }
        #if os(macOS)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        body()
        NSGraphicsContext.restoreGraphicsState()
        #else
        UIGraphicsPushContext(ctx)
        body()
        UIGraphicsPopContext()
        #endif
    }

    /// UIKit draws top-down; the label is laid out bottom-up. Flipping around the
    /// target rect makes UIKit draw right-way-up inside that same rect.
    private static func flipped(_ rect: CGRect, _ body: () -> Void) {
        #if os(iOS)
        guard let ctx = currentContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        body()
        ctx.restoreGState()
        #else
        body()
        #endif
    }

    private static func drawString(_ text: String, in rect: CGRect, attributes: [NSAttributedString.Key: Any]) {
        flipped(rect) {
            (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: attributes, context: nil)
        }
    }

    /// Draws an SF Symbol in black, fitted into `rect` (vector in PDFs).
    private static func drawGlyph(_ glyph: Glyph, in rect: CGRect) {
        #if os(macOS)
        let config = NSImage.SymbolConfiguration(pointSize: rect.height, weight: .semibold)
        guard let image = NSImage(systemSymbolName: glyph.symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return }
        #else
        let config = UIImage.SymbolConfiguration(pointSize: rect.height, weight: .semibold)
        guard let image = UIImage(systemName: glyph.symbolName, withConfiguration: config)?
                .withTintColor(.black, renderingMode: .alwaysOriginal) else { return }
        #endif
        let scale = min(rect.width / image.size.width, rect.height / image.size.height)
        let fitted = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let target = CGRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2,
                            width: fitted.width, height: fitted.height)
        flipped(target) { image.draw(in: target) }
    }
}

#if os(macOS)
/// An NSView that draws the label, for printing through the macOS print system.
final class LabelPrintView: NSView {
    private let item: InventoryItem
    private let dpi: CGFloat

    init(item: InventoryItem, dpi: CGFloat) {
        self.item = item
        self.dpi = dpi
        super.init(frame: CGRect(origin: .zero, size: LabelRenderer.size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        LabelRenderer.draw(item, in: ctx, dpi: dpi)
    }
}
#endif
