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
enum LabelStyle: String, CaseIterable, Identifiable {
    case classic
    /// Bold name, category artwork and the ID on the left, upright PDF417 on the right.
    case tag
    /// Classic layout with a QR code the iPhone Camera can open.
    case camera

    var id: Self { self }
    var name: String {
        switch self {
        case .classic: return "Classic"
        case .tag: return "Bold Tag"
        case .camera: return "iPhone Camera"
        }
    }
    static var available: [LabelStyle] { allCases.filter { $0 != .camera || !ItemLink.hosts.isEmpty } }
    /// A style saved by another version, or no longer available, prints as Classic.
    init(saved: String?) {
        let style = LabelStyle(rawValue: saved ?? "") ?? .classic
        self = Self.available.contains(style) ? style : .classic
    }
}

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

    static func pdfData(for item: InventoryItem, dpi: CGFloat, style: LabelStyle = .classic) -> Data? {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { return nil }
        ctx.beginPDFPage(nil)
        draw(item, in: ctx, dpi: dpi, style: style)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// A bitmap at the printer's resolution (or a multiple of it, for previews).
    static func bitmap(for item: InventoryItem, dpi: CGFloat, scale: CGFloat = 1, style: LabelStyle = .classic) -> CGImage? {
        let pixelsPerPoint = dpi / 72 * scale
        let width = Int((size.width * pixelsPerPoint).rounded())
        let height = Int((size.height * pixelsPerPoint).rounded())
        guard let ctx = makeGrayContext(width: width, height: height) else { return nil }
        ctx.scaleBy(x: pixelsPerPoint, y: pixelsPerPoint)
        draw(item, in: ctx, dpi: dpi, style: style)
        return ctx.makeImage()
    }

    /// PNG at 4× the printer resolution: same dot-exact geometry, but sharp on
    /// screen. Its resolution metadata still makes it 1⅝ × 1³⁄₁₆ inch.
    static func pngData(for item: InventoryItem, dpi: CGFloat, style: LabelStyle = .classic) -> Data? {
        bitmap(for: item, dpi: dpi, scale: 4, style: style).flatMap { Inventory.pngData(from: $0, dpi: dpi * 4) }
    }

    // MARK: - Drawing

    /// Draws the label with its origin at the bottom-left of `ctx` (in points).
    @discardableResult
    static func draw(_ item: InventoryItem, in ctx: CGContext, dpi: CGFloat, style: LabelStyle = .classic) -> Result {
        if style == .tag, item.hasCode { return drawTag(item, in: ctx, dpi: dpi) }
        // The printed text stays the item's own code; only the symbol changes.
        let link = style == .camera ? ItemLink.url(for: item.id) : nil
        let dot = 72 / dpi
        let margin = mm(link == nil && item.codeKind == .pdf417 ? 1.5 : 3)
        let inner = CGRect(origin: .zero, size: size).insetBy(dx: margin, dy: margin)
        let code = item.barcode ?? ""
        var notes: [String] = []

        ctx.saveGState()
        ctx.setFillColor(PlatformColor.white.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.restoreGState()

        var kind = link == nil ? item.codeKind : .qr
        var grid = moduleGrid(code: link ?? code, kind: kind)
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

    // MARK: - Bold Tag

    /// Laid out in whole printer dots. The symbol is placed first and everything
    /// else has to fit around it, so the code is never shrunk or crowded.
    private static func drawTag(_ item: InventoryItem, in ctx: CGContext, dpi: CGFloat) -> Result {
        let dot = 72 / dpi
        let code = item.barcode ?? ""
        let width = (size.width / dot).rounded(.down), height = (size.height / dot).rounded(.down)
        let margin: CGFloat = 16, gap: CGFloat = 14
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: x * dot, y: y * dot, width: w * dot, height: h * dot)
        }
        ctx.saveGState()
        ctx.setFillColor(PlatformColor.white.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.restoreGState()

        var notes = ["This style prints PDF417. Use a camera or a scanner that reads 2D codes."]
        var kind = CodeKind.pdf417
        var symbol = CGRect.zero   // in dots
        let widest: CGFloat = 156
        if let grid = uprightPDF417(code), CGFloat(grid.columns) * 2 <= height - 2 * margin,
           CGFloat(grid.rows) * 6 <= widest {
            // Two dots per module. Taller rows when there's room scan more easily.
            let row: CGFloat = CGFloat(grid.rows) * 8 <= 120 ? 8 : 6
            symbol = CGRect(x: 0, y: 0, width: CGFloat(grid.rows) * row, height: CGFloat(grid.columns) * 2)
            symbol.origin = CGPoint(x: width - margin - symbol.width, y: ((height - symbol.height) / 2).rounded())
            ctx.saveGState()
            ctx.setShouldAntialias(false)
            ctx.setFillColor(PlatformColor.black.cgColor)
            for r in 0..<grid.rows {
                for c in 0..<grid.columns where grid.dark[r * grid.columns + c] {
                    ctx.fill(rect(symbol.minX + CGFloat(r) * row, symbol.minY + CGFloat(c) * 2, row, 2))
                }
            }
            ctx.restoreGState()
        } else if let grid = moduleGrid(code: code, kind: .qr) {
            let cell = (widest / CGFloat(grid.columns)).rounded(.down)
            guard cell >= 2 else {
                notes = ["This code is too long for Bold Tag, so this label uses the Classic style."]
                let classic = draw(item, in: ctx, dpi: dpi)
                return Result(kind: classic.kind, notes: notes + classic.notes)
            }
            kind = .qr
            notes = ["This code is too long for an upright PDF417, so this label uses a QR code. It holds the same value."]
            let side = cell * CGFloat(grid.columns)
            symbol = CGRect(x: width - margin - side, y: ((height - side) / 2).rounded(), width: side, height: side)
            fill(grid, in: ctx, origin: CGPoint(x: symbol.minX * dot, y: symbol.minY * dot), cellWidth: cell * dot, cellHeight: cell * dot)
        }

        // Left column, clear of the symbol's quiet zone.
        let left = margin, columnWidth = symbol.minX - gap - margin
        let top = height - margin
        withPlatformContext(ctx) {
            let name = item.displayName
            let nameArea = rect(left, margin, columnWidth, height * 0.42)
            let nameHeight = drawText(name, in: nameArea, maxSize: 15, minSize: 6, weight: .heavy, alignment: .left,
                                      maxLines: 3, measureOnly: true)
            let nameDots = (nameHeight / dot).rounded(.up)
            drawText(name, in: rect(left, top - nameDots, columnWidth, nameDots), maxSize: 15, minSize: 6,
                     weight: .heavy, alignment: .left, maxLines: 3)

            let free = top - nameDots - margin
            let idDots = drawIdentifier(code, left: left, bottom: margin, width: columnWidth, limit: free - 6, dot: dot)
            if idDots == 0 { notes.append("The ID is too long to print as text here. The symbol still holds all of it.") }
            let bottom = margin + idDots + (idDots == 0 ? 0 : 8)
            let art = CGRect(x: left, y: bottom, width: columnWidth, height: top - nameDots - 8 - bottom)
            if art.height >= 28 { drawArtwork(item.classificationGlyph, in: art, dot: dot, ctx) }
        }
        return Result(kind: kind, notes: notes)
    }

    /// PDF417 with one grid row per codeword row, so each can be drawn at any height.
    static func uprightPDF417(_ code: String) -> Grid? {
        guard let image = CodeRenderer.pdf417(code, columns: 2), let grid = trimmed(image, .pdf417) else { return nil }
        var rows = [ArraySlice<Bool>]()
        for r in 0..<grid.rows {
            let row = grid.dark[r * grid.columns..<(r + 1) * grid.columns]
            // Neighboring codeword rows always differ.
            if rows.last.map({ !$0.elementsEqual(row) }) ?? true { rows.append(row) }
        }
        return Grid(rows: rows.count, columns: grid.columns, dark: rows.flatMap { $0 }, kind: .pdf417)
    }

    /// Splits a long ID into lines. An all-digit line the length of a retail code
    /// could be misread as one by the camera's printed digit reader, so avoid those.
    static func identifierLines(_ code: String, limit: Int) -> [String] {
        func split(_ length: Int) -> [String] {
            let all = Array(code)
            return stride(from: 0, to: all.count, by: length).map { String(all[$0..<min($0 + length, all.count)]) }
        }
        guard code.count > limit else { return [code] }
        func safe(_ lines: [String]) -> Bool {
            !lines.contains { [8, 12, 13].contains($0.count) && $0.allSatisfy(\.isNumber) }
        }
        return (max(4, limit - 6)...max(4, limit)).reversed().lazy.map(split).first(where: safe) ?? split(max(1, limit))
    }

    /// The whole ID or nothing. Returns its height in dots.
    private static func drawIdentifier(_ code: String, left: CGFloat, bottom: CGFloat, width: CGFloat,
                                       limit: CGFloat, dot: CGFloat) -> CGFloat {
        for size in stride(from: CGFloat(8), through: 4.5, by: -0.25) {
            let font = PlatformFont.monospacedSystemFont(ofSize: size, weight: .semibold)
            let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
            let lines = identifierLines(code, limit: Int(width * dot / advance))
            let widest = lines.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            let lineHeight = ((font.ascender - font.descender + font.leading) / dot).rounded(.up)
            let height = lineHeight * CGFloat(lines.count)
            // Prefer two lines or fewer until the smallest size.
            guard widest <= width * dot, height <= limit, lines.count <= 2 || size == 4.5 || height <= limit * 0.4 else { continue }
            for (index, line) in lines.enumerated() {
                let y = bottom + height - lineHeight * CGFloat(index + 1)
                drawString(line, in: CGRect(x: left * dot, y: y * dot, width: width * dot + 2, height: lineHeight * dot),
                           attributes: [.font: font, .foregroundColor: PlatformColor.black])
            }
            return height
        }
        return 0
    }

    /// The category symbol over halftone dots that fade to the right. One-bit:
    /// every dot is a whole number of printer dots.
    private static func drawArtwork(_ glyph: Glyph?, in area: CGRect, dot: CGFloat, _ ctx: CGContext) {
        let side = min(area.height, 72, area.width)
        let icon = CGRect(x: area.minX, y: (area.midY - side / 2).rounded(), width: side, height: side)
        let pitch: CGFloat = 7
        ctx.saveGState()
        ctx.setShouldAntialias(false)
        ctx.setFillColor(PlatformColor.black.cgColor)
        var y = area.minY, odd = false
        while y + 5 <= area.maxY {
            var x = (glyph == nil ? area.minX : icon.maxX + 6) + (odd ? 3 : 0)
            while x + 5 <= area.maxX {
                let fade = (x - area.minX) / area.width
                let size = max(1, (5 - fade * 5).rounded())
                ctx.fill(CGRect(x: x * dot, y: y * dot, width: size * dot, height: size * dot))
                x += pitch
            }
            y += pitch
            odd.toggle()
        }
        ctx.restoreGState()
        if let glyph = glyph {
            drawGlyph(glyph, in: CGRect(x: icon.minX * dot, y: icon.minY * dot, width: side * dot, height: side * dot))
        }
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
        return trimmed(image, drawn)
    }

    private static func trimmed(_ cg: CGImage, _ drawn: CodeKind) -> Grid? {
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
    private let style: LabelStyle

    init(item: InventoryItem, dpi: CGFloat, style: LabelStyle = .classic) {
        self.item = item
        self.style = style
        self.dpi = dpi
        super.init(frame: CGRect(origin: .zero, size: LabelRenderer.size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        LabelRenderer.draw(item, in: ctx, dpi: dpi, style: style)
    }
}
#endif
