import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

struct ItemDetailView: View {
    @EnvironmentObject var store: InventoryStore

    private let original: InventoryItem
    private let isNew: Bool
    private let onClose: () -> Void
    @Binding private var isBusy: Bool

    @State private var draft: InventoryItem
    @State private var pendingImage: PlatformImage?
    @State private var scanningCode = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var photoPickerItem: PhotosPickerItem?
    @State private var showPhotoLibrary = false
    @State private var showCamera = false
    #endif

    /// iPhone: photo on top, fields below; otherwise side by side.
    private var stacked: Bool {
        #if os(iOS)
        return sizeClass == .compact
        #else
        return false
        #endif
    }
    private var photoSide: CGFloat { stacked ? 240 : 380 }
    @State private var worthText: String
    @State private var stockText: String
    @State private var showSaveDialog = false
    @State private var barcodeText: String
    @State private var duplicate: InventoryItem?

    init(item: InventoryItem, isNew: Bool, isBusy: Binding<Bool> = .constant(false),
         onClose: @escaping () -> Void) {
        original = item
        self.isNew = isNew
        self.onClose = onClose
        _isBusy = isBusy
        _barcodeText = State(initialValue: item.barcode ?? "")
        _draft = State(initialValue: item)
        _worthText = State(initialValue: item.averageWorth.map { String(format: "%.2f", $0) } ?? "")
        _stockText = State(initialValue: item.stockAmount.map { String($0) } ?? "")
    }

    private var hasChanges: Bool {
        draft != original || pendingImage != nil
    }

    var body: some View {
        Group {
            if stacked {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        photo.frame(maxWidth: .infinity)
                        fields
                    }
                    .padding(16)
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 32) {
                        photo
                        ScrollView {
                            fields.padding(.trailing, 6)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(28)
            }
        }
        .sheet(isPresented: $scanningCode) {
            CameraScanView { scan in
                barcodeText = scan.value
                if let kind = scan.kind { draft.codeType = kind.rawValue }
            }
        }
        #if os(iOS)
        .photosPicker(isPresented: $showPhotoLibrary, selection: $photoPickerItem, matching: .images)
        .onChange(of: photoPickerItem) { item in
            Task {
                if let data = try? await item?.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run { pendingImage = image }
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPhotoPicker { pendingImage = $0 }
                .ignoresSafeArea()
        }
        #endif
        .onAppear { isBusy = isNew || hasChanges }
        .onChange(of: isNew || hasChanges) { isBusy = $0 }
        .alert(item: $duplicate) { other in
            Alert(title: Text("Barcode already in use"),
                  message: Text("\(other.name.isEmpty ? "Another item" : other.name) already has the barcode \(other.barcode ?? "")."),
                  dismissButton: .default(Text("OK")))
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: requestBack) {
                    Image(systemName: "chevron.left")
                }
                .help("Back")
                .keyboardShortcut("[", modifiers: .command)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Save", action: save)
                    .disabled(!hasChanges)
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
        .confirmationDialog("Save changes to this item?",
                            isPresented: $showSaveDialog,
                            titleVisibility: .visible) {
            Button("Save") { save() }
            Button("Discard Changes", role: .destructive) { onClose() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Actions

    private func requestBack() {
        if hasChanges {
            showSaveDialog = true
        } else {
            onClose()
        }
    }

    private func save() {
        if let code = draft.barcode,
           let other = store.item(withBarcode: code), other.id != draft.id {
            duplicate = other
            return
        }
        if let image = pendingImage {
            store.saveImage(image, for: draft.id)
            draft.hasImage = true
        }
        store.upsert(draft)
        onClose()
    }

    #if os(macOS)
    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK,
           let url = panel.url,
           let image = NSImage(contentsOf: url) {
            pendingImage = image
        }
    }
    #endif

    // MARK: - Photo

    private var photo: some View {
        ZStack {
            ZStack {
                if let image = pendingImage ?? store.image(for: draft) {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color.placeholderBlue
                }
            }
            .frame(width: photoSide, height: photoSide)
            .clipShape(RoundedRectangle(cornerRadius: 40, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 40, style: .continuous)
                    .stroke(Color.white, lineWidth: 4)
            )
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "plus.square")
                    .font(.system(size: 44, weight: .regular))
                    .foregroundColor(.white)
                    .shadow(radius: 2)
                    .padding(20)
            }
            #if os(macOS)
            // Clicking shows "Choose from Mac…" and Continuity Camera's
            // "Take Photo / Scan Documents" for a nearby iPhone or iPad.
            PhotoSourceMenu(onChooseFile: chooseImage, onImage: { pendingImage = $0 })
            #else
            Menu {
                Button { showPhotoLibrary = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button { showCamera = true } label: { Label("Take Photo", systemImage: "camera") }
                }
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            #endif
        }
        .frame(width: photoSide, height: photoSide)
        .help("Add a photo from this Mac or your iPhone")
    }

    // MARK: - Fields

    private var fields: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Input Item Name Here", text: $draft.name)
                .textFieldStyle(.plain)
                .font(.system(size: 30))
                .inventoryFieldBox()

            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    labeled("Logging Date") {
                        DatePicker("", selection: $draft.loggingDate,
                                   displayedComponents: .date)
                            .platformFieldDatePickerStyle()
                            .labelsHidden()
                            .inventoryFieldBox()
                    }
                    labeled("Average Worth") {
                        TextField("$X.XX", text: $worthText)
                            .textFieldStyle(.plain)
                            .inventoryFieldBox()
                            .onChange(of: worthText) { newValue in
                                let cleaned = newValue.filter { "0123456789.".contains($0) }
                                if cleaned != newValue { worthText = cleaned }
                                draft.averageWorth = Double(cleaned)
                            }
                    }
                }

                VStack(alignment: .leading, spacing: 14) {
                    labeled("Brand / Manufacturer") {
                        TextField("i.e. Intel, Apple...", text: $draft.manufacturer)
                            .textFieldStyle(.plain)
                            .inventoryFieldBox()
                    }
                    labeled("Stock Amount") {
                        TextField("XXXX Units", text: $stockText)
                            .textFieldStyle(.plain)
                            .inventoryFieldBox()
                            .onChange(of: stockText) { newValue in
                                let cleaned = newValue.filter { $0.isNumber }
                                if cleaned != newValue { stockText = cleaned }
                                draft.stockAmount = Int(cleaned)
                            }
                    }
                }
            }

            labeled("Barcode / QR") {
                HStack(spacing: 10) {
                    TextField("Scan or type a barcode", text: $barcodeText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 16, design: .monospaced))
                        .inventoryFieldBox()
                        .onChange(of: barcodeText) { newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            draft.barcode = trimmed.isEmpty ? nil : trimmed
                        }
                    Button { scanningCode = true } label: {
                        Image(systemName: "camera.viewfinder").font(.system(size: 18))
                    }
                    .buttonStyle(.plain)
                    .help("Scan with the camera")
                    Picker("Type", selection: $draft.codeType) {
                        Text("Auto (\(CodeKind.guess(for: draft.barcode ?? "").name))").tag(String?.none)
                        Divider()
                        ForEach(CodeKind.allCases) { Text($0.name).tag(String?.some($0.rawValue)) }
                    }
                    .labelsHidden()
                    .frame(width: stacked ? 130 : 170)
                    .help("The kind of code to draw. Auto works it out from the value.")
                }
            }

            labeled("Classification") {
                ClassificationEditor(classification: $draft.classification,
                                     attributes: $draft.attributes)
            }

            labeled("Description") {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $draft.details)
                        .font(.system(size: 16))
                        .frame(minHeight: 110)
                    if draft.details.isEmpty {
                        Text("Describe this object's purpose...")
                            .font(.system(size: 16))
                            .foregroundColor(.white.opacity(0.4))
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .inventoryFieldBox()
            }
        }
    }

    private func labeled<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.white)
            content()
        }
    }
}
