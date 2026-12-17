import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: InventoryStore
    @EnvironmentObject private var agents: AgentAccess
    @State private var editorWindow = UUID()
    @EnvironmentObject var scanner: ScannerManager
    @EnvironmentObject var sync: CloudSync
    @State private var editing: InventoryItem?
    @State private var editingIsNew = false
    /// True while the open item is being added or has unsaved changes.
    @State private var detailIsBusy = false
    /// Bumped by the toolbar's back button; the editor decides what Back means.
    @State private var backRequests = 0
    /// New Item Setup's code page handles scans itself.
    @State private var detailTakesScans = false
    /// The open editor has unsaved input; Back turns red and asks first.
    @State private var detailHasUnsaved = false
    @State private var sheet: ScannerSheet?

    enum ScannerSheet: Identifiable {
        case pairing, config, camera, printing
        case data(URL?)
        case label(InventoryItem)
        var id: String {
            switch self {
            case .data: return "data"
            case .printing: return "printing"
            case .pairing: return "pairing"
            case .config: return "config"
            case .camera: return "camera"
            case .label(let item): return "label-\(item.id)"
            }
        }
    }
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// iPhone (compact width): the panel is a sheet instead of a side column.
    private var panelAsSheet: Bool { sizeClass == .compact }
    #else
    private var panelAsSheet: Bool { false }
    #endif
    @State private var scanMessage: ScanMessage?
    /// The item shown in the side panel, and the unsaved item for an unknown code.
    @State private var panelItemID: UUID?
    @State private var panelNewItem: InventoryItem?

    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()

            if let item = editing {
                ItemDetailView(item: item, isNew: editingIsNew, isBusy: $detailIsBusy,
                               backRequests: backRequests, takesScans: $detailTakesScans,
                               hasUnsaved: $detailHasUnsaved,
                               onClose: { editing = nil; detailIsBusy = false })
                    .id(item.id)
            } else {
                ItemListView(trailingInset: panelContent == nil || panelAsSheet ? 0 : ScanPanel.width,
                             onOpen: { item, isNew in
                                 if isNew {
                                     editingIsNew = true
                                     editing = item
                                 } else {
                                     showInPanel(item.id, newItem: nil)
                                 }
                             },
                             onEdit: { item in
                                 editingIsNew = false
                                 editing = item
                             })
                    // The list makes room in one step instead of re-laying out
                    // its rows on every frame of the panel's slide.
                    .transaction { $0.animation = nil }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .trailing) {
                        if let panel = panelContent, !panelAsSheet {
                            panelView(panel)
                                .transition(.move(edge: .trailing))
                        }
                    }
                    .sheet(isPresented: Binding(get: { panelAsSheet && panelContent != nil },
                                                set: { if !$0 { closePanel() } })) {
                        if let panel = panelContent {
                            NavigationStackIfNeeded { panelView(panel, inSheet: true) }
                        }
                    }
                    #if os(macOS)
                    .backupDropTarget { result in
                        switch result {
                        case .success(let url): sheet = .data(url)
                        case .failure(let error): store.storageError = error.localizedDescription
                        }
                    }
                    #else
                    // A Bluetooth scanner in keyboard mode "types" into the app; catch
                    // that typing whenever no text field is being edited.
                    .background(KeyboardScanCatcher(isActive: editing == nil && sheet == nil) {
                        scanner.emit($0)
                    })
                    #endif
            }
        }
        .onChange(of: editing?.id) { id in
            if id == nil { agents.editors.remove(editorWindow) }
            else { agents.editors.insert(editorWindow) }
        }
        .onDisappear { agents.editors.remove(editorWindow) }
        .overlay(alignment: .top) {
            if let message = scanMessage {
                ScanBanner(message: message)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .toolbar {
            // macOS shows only one view's navigation items, so the editor's back
            // button lives here and replaces the capture tools while editing.
            ToolbarItem(placement: .navigation) {
                if editing != nil {
                    Button { backRequests += 1 } label: {
                        Label("Back", systemImage: "chevron.left")
                            .foregroundColor(detailHasUnsaved ? .red : .primary)
                    }
                    .labelStyle(.titleAndIcon)
                    .help(detailHasUnsaved ? "Back. Asks before discarding changes" : "Back")
                    .keyboardShortcut("[", modifiers: .command)
                }
            }
            // Capture and output tools sit with the title; data actions stay on the right.
            ToolbarItem(placement: .navigation) {
                if editing == nil {
                    Button { sheet = .printing } label: {
                        Image(systemName: "printer")
                    }
                    .accessibilityLabel("Print")
                    .help("Printer, queue and print history")
                }
            }
            ToolbarItem(placement: .navigation) {
                if editing == nil {
                    Button {
                        sheet = .camera
                    } label: {
                        Image(systemName: "camera.viewfinder")
                    }
                    .accessibilityLabel("Camera scan")
                    .help("Scan a code with the camera")
                }
            }
            ToolbarItem(placement: .navigation) {
                if editing == nil {
                    Button {
                        sheet = .pairing
                    } label: {
                        Image(systemName: "barcode.viewfinder")
                            .foregroundColor(scanner.isConnected ? .green : .primary)
                    }
                    .accessibilityLabel(scanner.isConnected ? "Scanner connected" : "Pair scanner")
                    .help(scanner.isConnected ? "Scanner connected" : "Pair scanner")
                }
            }
            ToolbarItem(placement: .navigation) {
                if editing == nil, let level = scanner.battery.level {
                    BatteryBadge(level: level)
                }
            }
            ToolbarItem(placement: .automatic) {
                Button { sheet = .data(nil) } label: {
                    Image(systemName: sync.status.symbol)
                        .foregroundColor(sync.status.color)
                }
                .accessibilityLabel("iCloud and Backups")
                .help("iCloud and Backups")
                .disabled(editing != nil)
            }
        }
        .sheet(item: $sheet) { which in
            switch which {
            case .printing: PrintSheet()
            case .data(let url): InventoryDataView(initialBackup: url)
            case .pairing:
                #if os(macOS)
                ScannerPairingView()
                #else
                ScannerHelpView()
                #endif
            case .config: ScannerConfigView()
            case .camera: CameraScanView { scanner.emit($0.value, kind: $0.kind) }
            case .label(let item): LabelSheet(item: item)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showScannerPairing)) { _ in sheet = .pairing }
        .onReceive(NotificationCenter.default.publisher(for: .showScannerConfig)) { _ in sheet = .config }
        .onReceive(NotificationCenter.default.publisher(for: .showCameraScanner)) { _ in sheet = .camera }
        .alert(item: $sync.invitation) { invitation in
            Alert(title: Text("Combine inventories?"), message: Text(invitation.message),
                  primaryButton: .default(Text("Join and Combine")) { sync.accept(invitation) },
                  secondaryButton: .cancel())
        }
        .alert("Inventory", isPresented: Binding(
            get: { sheet == nil && (sync.sharingError != nil || store.storageError != nil) },
            set: { if !$0 { sync.sharingError = nil; store.storageError = nil } }
        )) { Button("OK") {} } message: { Text(sync.sharingError ?? store.storageError ?? "") }
        .onReceive(scanner.scans) { handleScan($0) }
    }

    // MARK: - Scanning

    /// What the side panel shows: the saved item (looked up live, so edits and
    /// saves appear immediately), or the unsaved new item for an unknown code.
    private var panelContent: (item: InventoryItem, isNew: Bool)? {
        guard let id = panelItemID else { return nil }
        if let saved = store.items.first(where: { $0.id == id }) { return (saved, false) }
        if let new = panelNewItem, new.id == id { return (new, true) }
        return nil
    }

    private func panelView(_ panel: (item: InventoryItem, isNew: Bool), inSheet: Bool = false) -> some View {
        ScanPanel(item: panel.item, isNew: panel.isNew, inSheet: inSheet,
                  onEdit: {
                      editingIsNew = panel.isNew
                      editing = panel.item
                      if inSheet { panelItemID = nil }   // the editor replaces the sheet
                  },
                  onPrintLabel: {
                      let item = panel.item
                      guard !Taxonomy.isTest(item.classification) else { return }
                      if inSheet { closePanel() }
                      DispatchQueue.main.async { sheet = .label(item) }
                  },
                  onClose: closePanel)
    }

    private func closePanel() {
        withAnimation(Self.panelAnimation) { panelItemID = nil; panelNewItem = nil }
    }

    /// Opens the panel on an item. Only animates when the panel first appears;
    /// after that the contents just swap.
    private func showInPanel(_ id: UUID, newItem: InventoryItem?) {
        panelNewItem = newItem
        if panelItemID == nil {
            withAnimation(Self.panelAnimation) { panelItemID = id }
        } else {
            panelItemID = id
        }
    }

    private func handleScan(_ scan: ScannedCode) {
        let code = scan.value
        // New Item Setup is waiting for this code; it fills the field itself.
        if editing != nil && detailTakesScans { return }
        // Don't throw away an item that's being added or edited.
        if editing != nil && detailIsBusy {
            scanner.signalError()
            let hint = scanner.canSignalScanner ? "" : " Scanner is in keyboard mode, so it can't beep."
            show(.init(text: "Save or discard the current item before scanning another (\(code)).\(hint)",
                       isError: true))
            return
        }

        // A new scan replaces whatever was displayed, including an editor with no changes.
        editing = nil
        if let existing = store.item(withBarcode: code) {
            showInPanel(existing.id, newItem: nil)
        } else {
            var item = InventoryItem()
            item.barcode = code
            // The camera knows the symbology; the ring scanner leaves it to be guessed.
            item.codeType = scan.kind?.rawValue
            scanner.signalNewItem()
            showInPanel(item.id, newItem: item)
        }
    }

    static let panelAnimation = Animation.easeOut(duration: 0.22)

    private func show(_ message: ScanMessage) {
        withAnimation { scanMessage = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if scanMessage?.id == message.id {
                withAnimation { scanMessage = nil }
            }
        }
    }
}

struct ScanMessage: Equatable {
    let id = UUID()
    let text: String
    let isError: Bool
}

struct ScanBanner: View {
    let message: ScanMessage

    var body: some View {
        Label(message.text,
              systemImage: message.isError ? "exclamationmark.triangle.fill" : "barcode.viewfinder")
            .font(.system(size: 14, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule().fill(message.isError ? Color.red.opacity(0.9) : Color.white.opacity(0.18))
            )
            .shadow(radius: 6)
    }
}

/// All items as one list on Mac and iPhone. Tap opens the panel; long press
/// (or right-click on Mac) offers Edit and Delete.
struct ItemListView: View {
    @EnvironmentObject var store: InventoryStore
    /// Room left on the right for the scan panel.
    var trailingInset: CGFloat = 0
    let onOpen: (InventoryItem, Bool) -> Void
    let onEdit: (InventoryItem) -> Void

    @State private var search = ""
    @AppStorage("codeFilter") private var codeFilter: CodeFilter = .all

    enum CodeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case withCode = "With Code"
        case withoutCode = "Without Code"
        var id: Self { self }
    }

    private var filtered: [InventoryItem] {
        guard !search.isEmpty else { return store.items }
        return store.items.filter {
            $0.name.localizedCaseInsensitiveContains(search)
            || $0.manufacturer.localizedCaseInsensitiveContains(search)
            || $0.details.localizedCaseInsensitiveContains(search)
            || ($0.barcode ?? "").localizedCaseInsensitiveContains(search)
            || ($0.classificationNode?.pathName ?? "").localizedCaseInsensitiveContains(search)
            || $0.attributeSummary.contains { $0.value.localizedCaseInsensitiveContains(search) }
        }
    }

    // Missing and out-of-stock items sort to the top of each list.
    private var withCode: [InventoryItem] { InventoryItem.prioritized(filtered.filter(\.hasCode)) }
    private var withoutCode: [InventoryItem] { InventoryItem.prioritized(filtered.filter { !$0.hasCode }) }

    var body: some View {
        let hasUncodedItems = store.items.contains { !$0.hasCode }
        ScrollView {
            if hasUncodedItems {
                Picker("Show", selection: $codeFilter) {
                    ForEach(CodeFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                .padding(.top, 18)
                .padding(.horizontal, 16)
                .help("Show items with or without a barcode / QR code")
            }

            LazyVStack(spacing: 8) {
                switch hasUncodedItems ? codeFilter : .withCode {
                case .all:
                    section("With Barcode / QR", withCode)
                    section("Without Code", withoutCode)
                case .withCode:
                    rows(withCode)
                case .withoutCode:
                    rows(withoutCode)
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .padding(.trailing, trailingInset)
        .searchable(text: $search, prompt: "Search...")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    onOpen(InventoryItem(), true)
                } label: {
                    Image(systemName: "plus.square")
                }
                .accessibilityLabel("Add item")
                .help("Add item")
            }
        }
    }
}

extension ItemListView {
    @ViewBuilder
    func section(_ title: String, _ items: [InventoryItem]) -> some View {
        if !items.isEmpty {
            Section {
                rows(items)
            } header: {
                Text("\(title) (\(items.count))")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
                    .padding(.bottom, 2)
            }
        }
    }

    func rows(_ items: [InventoryItem]) -> some View {
        ForEach(items) { item in
            Button {
                onOpen(item, false)
            } label: {
                ItemRow(item: item, image: store.image(for: item))
                    .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .contextMenu {
                // Test objects can only be viewed and deleted.
                if !Taxonomy.isTest(item.classification) {
                    Button { onEdit(item) } label: { Label("Edit", systemImage: "pencil") }
                }
                // The submenu is the confirmation: no alert has to appear while
                // the context menu closes, which iOS can ignore.
                Menu {
                    Button(role: .destructive) { withAnimation { store.delete(item.id) } } label: {
                        Label("Delete \(item.name.isEmpty ? "Item" : "\u{201C}\(item.name)\u{201D}")", systemImage: "trash")
                    }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}

struct ItemRow: View {
    let item: InventoryItem
    let image: PlatformImage?
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// A narrow iPhone has no middle column; the code goes on a third line.
    private var codeBelowName: Bool { sizeClass == .compact }
    #else
    private let codeBelowName = false
    #endif

    var body: some View {
        HStack(spacing: 14) {
            ItemPhoto(image: image)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(item.itemStatus.map(Self.color) ?? Color.white, lineWidth: 2)
                )
                .overlay {
                    if let status = item.itemStatus {
                        // Hazard over the photo; the subtitle also names the status.
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 26, weight: .bold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(status == .missing ? Color.black : Color.white, Self.color(status))
                            .shadow(color: .black.opacity(0.6), radius: 3)
                            .accessibilityLabel(status.name)
                    }
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name.isEmpty ? "Untitled" : item.name)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(2)
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.7))
                    .lineLimit(1)
                if codeBelowName, let code = item.barcode, !code.isEmpty {
                    Text(Self.shortened(code))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !codeBelowName, let code = item.barcode, !code.isEmpty {
                HStack(spacing: 12) {
                    CodeThumbnail(code: code, kind: item.codeKind, size: .regular)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.codeKind.name.uppercased())
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white.opacity(0.55))
                        Text(Self.shortened(code))
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
                .frame(width: 270, alignment: .leading)
                .help(code)
            }

            // Narrow iPhone: the drawn code stands upright beside the badges.
            if codeBelowName, let code = item.barcode, !code.isEmpty {
                CodeThumbnail(code: code, kind: item.codeKind, size: .vertical)
            }

            // Classification, genre-style badge and barcode / QR type.
            // Symbols are set in TaxonomyCatalog.swift.
            HStack(spacing: 6) {
                if let glyph = item.classificationGlyph {
                    GlyphBadge(glyph: glyph, size: 12)
                        .help(item.classificationNode?.pathName ?? "")
                }
                if let option = item.badgeOption, let glyph = option.glyph {
                    GlyphBadge(glyph: glyph, tint: option.tint, size: 12)
                        .help(option.name)
                }
                if item.hasCode {
                    GlyphBadge(glyph: .sf(item.codeKind.symbolName), size: 11)
                        .help(item.codeKind.name)
                }
            }
            // Room for all three badges, so fewer never shift the code column.
            .frame(width: 86, alignment: .trailing)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .accessibilityElement(children: .combine)
    }

    /// Display only: at most 13 characters (an EAN-13), so every row lines up.
    /// The stored code is never changed.
    static func shortened(_ code: String, limit: Int = 13) -> String {
        code.count <= limit ? code : String(code.prefix(limit - 1)) + "…"
    }

    static func color(_ status: ItemStatus) -> Color { status == .missing ? .yellow : .red }

    private var subtitle: String {
        let date = item.loggingDate.formatted(date: .numeric, time: .omitted)
        let parts = [item.itemStatus?.name, item.manufacturer.isEmpty ? nil : item.manufacturer, date]
        return parts.compactMap { $0 }.joined(separator: " · ")
    }
}

/// A small redrawn barcode or QR code for list rows. Uses CodeRenderer's cache.
struct CodeThumbnail: View {
    enum Size {
        case regular
        /// A tall, narrow slot: barcodes are turned upright, and a barcode with
        /// more bars than the slot can draw at one pixel each is shown as a QR.
        case vertical
    }
    let code: String
    let kind: CodeKind
    let size: Size
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if size == .vertical { vertical } else { horizontal }
    }

    /// Display only. The stored code type is unchanged.
    private var vertical: some View {
        let slot = CGSize(width: 48, height: 64)
        let linear = CodeRenderer.image(for: code, kind: kind).flatMap { $0.kind.is2D ? nil : $0 }
        let fits = linear.map { CGFloat($0.image.width) <= (slot.height - 6) * displayScale } ?? false
        return ZStack {
            if let (image, drawn) = linear, fits, drawn != .pdf417 {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: slot.height - 6, height: slot.width - 6)
                    .rotationEffect(.degrees(90))
                    .frame(width: slot.width - 6, height: slot.height - 6)
                    .padding(3)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white))
            } else if let (image, _) = CodeRenderer.image(for: code, kind: linear == nil ? kind : .qr) {
                let side = slot.width - 6
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: side, height: side)
                    .padding(3)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white))
            }
        }
        .frame(width: slot.width, height: slot.height)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var horizontal: some View {
        // A fixed slot keeps the text beside it aligned across rows.
        let slot = CGSize(width: 116, height: 44)
        ZStack {
            if let (image, drawn) = CodeRenderer.image(for: code, kind: kind) {
                let side = slot.height - 6
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: drawn.is2D ? side : slot.width - 6,
                           height: drawn.is2D ? side : (drawn == .pdf417 ? side : slot.height - 6))
                    .padding(3)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white))
            }
        }
        .frame(width: slot.width, height: slot.height)
        .accessibilityHidden(true)
    }
}

/// The scanner's battery level, shown next to the pairing button.
struct BatteryBadge: View {
    let level: Int

    private var symbol: String {
        switch level {
        case 88...: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text("\(level)%")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
        }
        .foregroundColor(level <= 20 ? .red : .secondary)
        .help("Scanner battery: \(level)%")
    }
}
