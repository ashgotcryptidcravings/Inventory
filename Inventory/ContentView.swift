import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: InventoryStore
    @EnvironmentObject var scanner: ScannerManager
    @EnvironmentObject var sync: CloudSync
    @State private var editing: InventoryItem?
    @State private var editingIsNew = false
    /// True while the open item is being added or has unsaved changes.
    @State private var detailIsBusy = false
    @State private var sheet: ScannerSheet?

    enum ScannerSheet: Identifiable {
        case pairing, config, camera
        case data(URL?)
        case label(InventoryItem)
        var id: String {
            switch self {
            case .data: return "data"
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
                               onClose: { editing = nil; detailIsBusy = false })
                    .id(item.id)
            } else {
                ItemGridView(trailingInset: panelContent == nil || panelAsSheet ? 0 : ScanPanel.width,
                             onOpen: { item, isNew in
                                 if isNew {
                                     editingIsNew = true
                                     editing = item
                                 } else {
                                     showInPanel(item.id, newItem: nil)
                                 }
                             })
                    // The grid makes room in one step instead of re-laying out
                    // its columns on every frame of the panel's slide.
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
        .overlay(alignment: .top) {
            if let message = scanMessage {
                ScanBanner(message: message)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                if let level = scanner.battery.level {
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
            ToolbarItem(placement: .automatic) {
                Button {
                    sheet = .camera
                } label: {
                    Image(systemName: "camera.viewfinder")
                }
                .help("Scan a code with the camera")
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    sheet = .pairing
                } label: {
                    Image(systemName: "barcode.viewfinder")
                        .foregroundColor(scanner.isConnected ? .green : .primary)
                }
                .help(scanner.isConnected ? "Scanner connected" : "Pair scanner")
            }
        }
        .sheet(item: $sheet) { which in
            switch which {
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

struct ItemGridView: View {
    @EnvironmentObject var store: InventoryStore
    /// Room left on the right for the scan panel.
    var trailingInset: CGFloat = 0
    let onOpen: (InventoryItem, Bool) -> Void

    @State private var search = ""
    @State private var deleteMode = false
    @State private var pendingDelete: InventoryItem?
    @AppStorage("codeFilter") private var codeFilter: CodeFilter = .all

    enum CodeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case withCode = "With Code"
        case withoutCode = "Without Code"
        var id: Self { self }
    }

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 170), spacing: 28)]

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

    private var withCode: [InventoryItem] { filtered.filter(\.hasCode) }
    private var withoutCode: [InventoryItem] { filtered.filter { !$0.hasCode } }

    var body: some View {
        ScrollView {
            Picker("Show", selection: $codeFilter) {
                ForEach(CodeFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 320)
            .padding(.top, 18)
            .help("Show items with or without a barcode / QR code")

            LazyVGrid(columns: columns, spacing: 28) {
                switch codeFilter {
                case .all:
                    section("With Barcode / QR", withCode)
                    section("Without Code", withoutCode)
                case .withCode:
                    tiles(withCode)
                case .withoutCode:
                    tiles(withoutCode)
                }
            }
            .padding(28)
        }
        .padding(.trailing, trailingInset)
        .searchable(text: $search, prompt: "Search...")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    deleteMode = false
                    onOpen(InventoryItem(), true)
                } label: {
                    Image(systemName: "plus.square")
                }
                .help("Add item")

                Button {
                    deleteMode.toggle()
                } label: {
                    Image(systemName: deleteMode ? "trash.fill" : "trash")
                        .foregroundColor(deleteMode ? .red : .primary)
                }
                .help(deleteMode ? "Tap an item to delete it" : "Delete items")
            }
        }
        .alert(item: $pendingDelete) { item in
            Alert(
                title: Text("Delete \(item.name.isEmpty ? "this item" : item.name)?"),
                message: Text("This can't be undone."),
                primaryButton: .destructive(Text("Delete")) {
                    store.delete(item.id)
                },
                secondaryButton: .cancel()
            )
        }
    }
}

extension ItemGridView {
    @ViewBuilder
    func section(_ title: String, _ items: [InventoryItem]) -> some View {
        if !items.isEmpty {
            Section {
                tiles(items)
            } header: {
                Text("\(title) (\(items.count))")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
        }
    }

    func tiles(_ items: [InventoryItem]) -> some View {
        ForEach(items) { item in
            Button {
                if deleteMode {
                    pendingDelete = item
                } else {
                    onOpen(item, false)
                }
            } label: {
                ItemTile(item: item, image: store.image(for: item), deleteMode: deleteMode)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

struct ItemTile: View {
    let item: InventoryItem
    let image: PlatformImage?
    let deleteMode: Bool

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if let image = image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color.placeholderBlue
                }
            }
            .frame(width: 150, height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .stroke(Color.white, lineWidth: 3)
            )
            // Classification symbol (top-right), genre-style badge (bottom-left),
            // barcode / QR type (bottom-right). Symbols are set in TaxonomyCatalog.swift.
            .overlay(alignment: .topTrailing) {
                if let glyph = item.classificationGlyph {
                    GlyphBadge(glyph: glyph)
                        .padding(8)
                        .help(item.classificationNode?.pathName ?? "")
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let option = item.badgeOption, let glyph = option.glyph {
                    GlyphBadge(glyph: glyph, tint: option.tint)
                        .padding(8)
                        .help(option.name)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.hasCode {
                    GlyphBadge(glyph: .sf(item.codeKind.symbolName), size: 11)
                        .padding(8)
                        .help(item.codeKind.name)
                }
            }
            .overlay(alignment: .topLeading) {
                if deleteMode {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 26))
                        .foregroundColor(.red)
                        .background(Circle().fill(Color.white).padding(4))
                        .offset(x: -8, y: -8)
                }
            }

            VStack(spacing: 0) {
                Text(item.name.isEmpty ? "Untitled" : item.name)
                    .font(.system(size: 18))
                    .lineLimit(1)
                Text(item.loggingDate.formatted(date: .numeric, time: .omitted))
                    .font(.system(size: 14))
                    .foregroundColor(.white.opacity(0.8))
            }
            .foregroundColor(.white)
        }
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
