import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

struct ItemDetailView: View {
    @EnvironmentObject var store: InventoryStore
    @EnvironmentObject var scanner: ScannerManager

    private let original: InventoryItem
    private let isNew: Bool
    private let onClose: () -> Void
    @Binding private var isBusy: Bool
    /// Increments when the window's back button is pressed.
    private let backRequests: Int
    /// True while New Item Setup's code page takes scanner input itself.
    @Binding private var takesScans: Bool
    /// True once anything has been typed or chosen; the toolbar's Back turns red.
    @Binding private var hasUnsaved: Bool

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
    /// New items go through New Item Setup page by page; existing items open the full form.
    @State private var step = Step.name
    /// Which way the last page change went, for the slide direction.
    @State private var forward = true
    @FocusState private var codeFocused: Bool

    enum Step: Int, CaseIterable {
        case name, photo, code, kind, details
    }

    /// The Test preset (Debug builds): offered when the name is "test", it fills
    /// every field and locks the setup pages. `presetBackup` restores the draft.
    @State private var testPreset = false
    /// Follows testPreset, but on its own animation so only the colors fade.
    @State private var purpleTheme = false
    @State private var presetBackup: (draft: InventoryItem, code: String, worth: String, stock: String, image: PlatformImage?)?

    /// The Test preset's photo, bundled in every build.
    private static let testImage = Bundle.main.url(forResource: "TestData", withExtension: "jpg")
        .flatMap { PlatformImage.load(contentsOf: $0) }

    /// Typed as the name, this offers the Test preset. The only difference
    /// between builds: a short word while developing, a deliberate one in Release.
    #if DEBUG
    static let testCodeword = "test"
    #else
    static let testCodeword = "DEBUGTESTSTRING"
    #endif

    /// The code every test object gets. Viewing one draws it in every symbology.
    static let testCode = "TESTIDENTIFIER"

    init(item: InventoryItem, isNew: Bool, isBusy: Binding<Bool> = .constant(false),
         backRequests: Int = 0, takesScans: Binding<Bool> = .constant(false),
         hasUnsaved: Binding<Bool> = .constant(false), onClose: @escaping () -> Void) {
        original = item
        self.isNew = isNew
        self.onClose = onClose
        self.backRequests = backRequests
        _isBusy = isBusy
        _takesScans = takesScans
        _hasUnsaved = hasUnsaved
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
            if isNew {
                guidedFlow
            } else if stacked {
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
        .onChange(of: backRequests) { _ in goBack() }
        .onChange(of: isNew && step == .code) { takesScans = $0 }
        .onDisappear { takesScans = false; hasUnsaved = false }
        .onReceive(scanner.scans) { scan in
            guard isNew && step == .code else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                barcodeText = scan.value
                if let kind = scan.kind { draft.codeType = kind.rawValue }
            }
            Platform.successFeedback()
        }
        .onAppear { isBusy = isNew || hasChanges; hasUnsaved = hasChanges }
        .onChange(of: isNew || hasChanges) { isBusy = $0 }
        .onChange(of: hasChanges) { hasUnsaved = $0 }
        .alert(item: $duplicate) { other in
            Alert(title: Text("Barcode already in use"),
                  message: Text("\(other.name.isEmpty ? "Another item" : other.name) already has the barcode \(other.barcode ?? "")."),
                  dismissButton: .default(Text("OK")))
        }
        // ContentView owns the back button so it shows beside the window title.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Save", action: save)
                    .disabled(!hasChanges)
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
        // One dialog for both cases; chained dialogs can fail to appear on iOS.
        .confirmationDialog(isNew ? "Discard this new item?" : "Save changes to this item?",
                            isPresented: $showSaveDialog,
                            titleVisibility: .visible) {
            if !isNew { Button("Save") { save() } }
            Button(isNew ? "Discard Item" : "Discard Changes", role: .destructive) { onClose() }
            Button(isNew ? "Keep Editing" : "Cancel", role: .cancel) {}
        } message: {
            Text(isNew ? "What you've entered so far will be lost." : "Unsaved changes will be lost if you discard them.")
        }
    }

    // MARK: - Actions

    /// The toolbar's Back leaves the editor or setup, asking first if anything
    /// would be lost. Setup pages have their own Back in the footer.
    private func goBack() {
        requestBack()
    }

    private func previousPage() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        forward = false
        codeFocused = false
        withAnimation(.easeInOut(duration: 0.25)) { step = previous }
    }

    private func requestBack() {
        if hasChanges {
            showSaveDialog = true
        } else {
            onClose()
        }
    }

    private func save() {
        if let code = draft.barcode,
           let other = store.item(withBarcode: code), other.id != draft.id,
           !(Taxonomy.isTest(draft.classification) && Taxonomy.isTest(other.classification)) {
            duplicate = other
            return
        }
        if store.upsert(draft, image: pendingImage) { onClose() }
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
            ItemPhoto(image: pendingImage ?? store.image(for: draft))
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
            nameField

            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    labeled("Logging Date") { loggingDateField }
                    labeled("Average Worth") { worthField }
                }

                VStack(alignment: .leading, spacing: 14) {
                    labeled("Brand / Manufacturer") { brandField }
                    labeled("Stock Amount") { stockField }
                }
            }

            labeled("Barcode / QR") { codeField }
            labeled("Classification") { classificationField }
            labeled("Description") { descriptionField }
        }
    }

    private var nameField: some View {
        TextField("Input Item Name Here", text: $draft.name)
            .textFieldStyle(.plain)
            .font(.system(size: 30))
            .inventoryFieldBox()
    }

    private var brandField: some View { brandInput.inventoryFieldBox() }
    private var loggingDateField: some View { loggingDateInput.inventoryFieldBox() }
    private var worthField: some View { worthInput.inventoryFieldBox() }
    private var stockField: some View { stockInput.inventoryFieldBox() }

    private var brandInput: some View {
        TextField("i.e. Intel, Apple...", text: $draft.manufacturer)
            .textFieldStyle(.plain)
    }

    private var loggingDateInput: some View {
        DatePicker("", selection: $draft.loggingDate, displayedComponents: .date)
            .platformFieldDatePickerStyle()
            .labelsHidden()
    }

    private var worthInput: some View {
        TextField("$X.XX", text: $worthText)
            .textFieldStyle(.plain)
            .onChange(of: worthText) { newValue in
                let cleaned = newValue.filter { "0123456789.".contains($0) }
                if cleaned != newValue { worthText = cleaned }
                draft.averageWorth = Double(cleaned)
            }
    }

    private var stockInput: some View {
        TextField("XXXX Units", text: $stockText)
            .textFieldStyle(.plain)
            .onChange(of: stockText) { newValue in
                let cleaned = newValue.filter { $0.isNumber }
                if cleaned != newValue { stockText = cleaned }
                draft.stockAmount = Int(cleaned)
            }
    }

    private var codeField: some View {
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
            .accessibilityLabel("Scan with the camera")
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

    private var classificationField: some View {
        ClassificationEditor(classification: $draft.classification,
                             attributes: $draft.attributes)
    }

    private var descriptionField: some View {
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

    // MARK: - New Item Setup

    /// One question per page, like Apple's setup assistants. Continue unlocks once
    /// the page has something in it; until then Skip moves on.
    private var guidedFlow: some View {
        VStack(spacing: 0) {
            ZStack {
                ScrollView {
                    VStack(spacing: 26) {
                        stepHeader
                        stepContent
                    }
                    // The preset's code grid gets room for three codes across.
                    .frame(maxWidth: testPreset && step == .code ? 860 : 580)
                    .padding(.horizontal, stacked ? 16 : 28)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
                }
                .id(step)
                .transition(.asymmetric(
                    insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                    removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)))
            }
            .clipped()

            stepFooter
        }
        // Blue normally; purple while the Test preset holds the setup.
        .tint(theme)
    }

    private var theme: Color { purpleTheme ? .purple : .blue }

    /// The fields fill or restore at once; only the blue/purple theme fades.
    private func setTestPreset(_ on: Bool) {
        guard on != testPreset else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            if on { applyTestPreset() } else { removeTestPreset() }
        }
        withAnimation(.easeInOut(duration: 0.4)) { purpleTheme = on }
    }

    private var stepHeader: some View {
        VStack(spacing: 10) {
            Image(systemName: stepSymbol)
                .font(.system(size: stacked ? 40 : 48, weight: .semibold))
                .foregroundStyle(theme)
                .frame(height: 60)
            Text(stepTitle)
                .font(.system(size: stacked ? 28 : 34, weight: .bold))
                .multilineTextAlignment(.center)
            Text(stepSubtitle)
                .font(.system(size: 15))
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(.white)
        .padding(.top, stacked ? 16 : 36)
    }

    private var stepFooter: some View {
        VStack(spacing: 12) {
            // Progress: one segment per page.
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { page in
                    Capsule()
                        .fill(page.rawValue <= step.rawValue ? theme : Color.white.opacity(0.18))
                        .frame(width: page == step ? 26 : 14, height: 6)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: step)
            .accessibilityElement()
            .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")

            Button(action: advance) {
                Text(isLastStep ? "Add Item" : "Continue")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: 320)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(isLastStep ? (!hasChanges && draft.barcode == nil) : stepIsEmpty)

            // Always laid out, so the buttons don't jump while typing.
            HStack(spacing: 32) {
                Button(action: previousPage) {
                    Label("Back", systemImage: "chevron.left")
                }
                .opacity(step != .name ? 1 : 0)
                .disabled(step == .name)
                .accessibilityHidden(step == .name)
                Button("Skip", action: skip)
                    .opacity(!isLastStep && stepIsEmpty ? 1 : 0)
                    .disabled(isLastStep || !stepIsEmpty)
                    .accessibilityHidden(isLastStep || !stepIsEmpty)
            }
            .buttonStyle(.plain)
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(theme)
        }
        .padding(.top, 14)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background(Color.appBackground.opacity(0.96))
    }

    @ViewBuilder private var stepContent: some View {
        switch step {
        case .photo:
            photo.presetLocked(testPreset)
        case .name:
            VStack(spacing: 14) {
                FieldGroup {
                    FieldRow(label: "Name") {
                        TextField("e.g. Gel Deodorant", text: $draft.name).textFieldStyle(.plain)
                    }
                    FieldRow(label: "Brand", divider: false) { brandInput }
                }
                .presetLocked(testPreset)
                testPresetCard
            }
            // Typing doesn't animate on its own; fade the card in and out.
            .animation(.easeInOut(duration: 0.35), value: offersTestPreset || testPreset)
        case .code:
            codeStep
        case .kind:
            ClassificationEditor(classification: $draft.classification,
                                 attributes: $draft.attributes, style: .tiles, accent: theme)
                .presetLocked(testPreset)
        case .details:
            detailsStep.presetLocked(testPreset)
        }
    }

    // MARK: Test preset

    private var offersTestPreset: Bool {
        !testPreset && draft.name.trimmingCharacters(in: .whitespaces)
            .caseInsensitiveCompare(Self.testCodeword) == .orderedSame
    }

    @ViewBuilder private var testPresetCard: some View {
        if offersTestPreset || testPreset {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "testtube.2")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.purple))
                // The text never changes; the switch shows on or off.
                VStack(alignment: .leading, spacing: 4) {
                    Text("Test Preset")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Fills every field with \u{201C}test\u{201D}, numbers and choices included, adds the test photo and locks the pages so you can check how everything renders.")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.7))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("Test Preset", isOn: Binding(get: { testPreset }, set: setTestPreset))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(.purple)
            }
            .foregroundColor(.white)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.fieldBackground))
            .transition(.opacity.combined(with: .offset(y: -8)))
        }
    }

    private func applyTestPreset() {
        presetBackup = (draft, barcodeText, worthText, stockText, pendingImage)
        pendingImage = Self.testImage
        draft.name = "Test"
        draft.manufacturer = "Test"
        draft.details = "test"
        draft.classification = Taxonomy.testID
        draft.attributes = Taxonomy.testAttributes()
        draft.codeType = nil
        // Worth and stock are stored as numbers, so they stay empty.
        worthText = ""
        stockText = ""
        // Every test object shares this code; save allows that between test objects.
        // Set the draft too: the code field only syncs while it's on screen.
        barcodeText = Self.testCode
        draft.barcode = Self.testCode
        testPreset = true
    }

    private func removeTestPreset() {
        guard let backup = presetBackup else { return }
        draft = backup.draft
        barcodeText = backup.code
        worthText = backup.worth
        stockText = backup.stock
        pendingImage = backup.image
        presetBackup = nil
        testPreset = false
    }

    private var detailsStep: some View {
            VStack(alignment: .leading, spacing: 16) {
                FieldGroup {
                    FieldRow(label: "Worth") { worthInput }
                    FieldRow(label: "Stock") { stockInput }
                    FieldRow(label: "Logged", divider: false) { loggingDateInput }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Notes")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.6))
                    descriptionField
                }
            }
    }

    // MARK: Code page

    private var codeStep: some View {
        VStack(spacing: 16) {
            codeInputs.presetLocked(testPreset)
            codePreview
        }
        .animation(.easeOut(duration: 0.2), value: draft.barcode == nil)
    }

    /// Camera, scanner and the typed code. Locked by the Test preset; the codes
    /// below it stay at full strength so they can be checked.
    private var codeInputs: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                sourceButton(title: "Camera", detail: "Scan with this device", symbol: "camera.viewfinder",
                             tint: theme) { scanningCode = true }
                sourceButton(title: "Scanner",
                             detail: scanner.isConnected ? "Ready. Scan now" : "Not connected. Pair",
                             symbol: "barcode.viewfinder",
                             tint: scanner.isConnected ? .green : .orange) {
                    if scanner.isConnected {
                        codeFocused = true   // keyboard-mode scanners type here
                    } else {
                        NotificationCenter.default.post(name: .showScannerPairing, object: nil)
                    }
                }
            }

            FieldGroup {
                HStack(spacing: 10) {
                    TextField("Or type the code", text: $barcodeText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 17, design: .monospaced))
                        .focused($codeFocused)
                        .onChange(of: barcodeText) { newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            draft.barcode = trimmed.isEmpty ? nil : trimmed
                        }
                    Picker("Type", selection: $draft.codeType) {
                        Text("Auto").tag(String?.none)
                        Divider()
                        ForEach(CodeKind.allCases) { Text($0.name).tag(String?.some($0.rawValue)) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .help("The kind of code to draw. Auto works it out from the value.")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    @ViewBuilder private var codePreview: some View {
            if testPreset, let code = draft.barcode {
                AllCodesGrid(code: code, columns: stacked ? 2 : 3, showsSpelledDigits: false)
            } else if let code = draft.barcode {
                // Drawn live as the code is typed or scanned.
                CodeView(code: code, kind: draft.codeKind, explicitKind: draft.codeType != nil, maxWidth: 360)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.fieldBackground))
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                if let other = store.item(withBarcode: code), other.id != draft.id,
                   !(Taxonomy.isTest(draft.classification) && Taxonomy.isTest(other.classification)) {
                    Label("\(other.name.isEmpty ? "Another item" : other.name) already uses this code.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.orange)
                }
            }
    }

    private func sourceButton(title: String, detail: String, symbol: String, tint: Color,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(tint))
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.fieldBackground))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title): \(detail)")
    }

    // MARK: Page text

    private var stepSymbol: String {
        switch step {
        case .photo: return "camera.fill"
        case .name: return "tag.fill"
        case .code: return "barcode.viewfinder"
        case .kind: return "square.grid.2x2.fill"
        case .details: return "list.bullet.rectangle.fill"
        }
    }

    private var stepTitle: String {
        switch step {
        case .photo: return "Add a Photo"
        case .name: return "What Is It?"
        case .code: return "Barcode or QR Code"
        case .kind: return "What Kind of Item?"
        case .details: return "A Few Details"
        }
    }

    private var stepSubtitle: String {
        switch step {
        case .photo:
            return Platform.isMac
                ? "Click the frame to choose a picture or take one with your iPhone."
                : "Tap the frame to take a picture or choose one from your library."
        case .name: return "Give it a name you'll recognize, and the brand if it has one."
        case .code:
            return draft.barcode == nil
                ? "Scan the code on the package, or type it in."
                : "Check the code below. Auto picks the type from the value."
        case .kind: return "Choose a category, then narrow it down. Matching fields appear below."
        case .details: return "Worth, stock and notes are all optional."
        }
    }

    private var isLastStep: Bool { step == Step.allCases.last }

    /// Whether the current page has nothing filled in. Continue stays off until it does.
    private var stepIsEmpty: Bool {
        switch step {
        case .photo: return pendingImage == nil
        case .name: return draft.name.isEmpty && draft.manufacturer.isEmpty
        case .code: return draft.barcode == nil
        case .kind: return draft.classification == nil
        case .details: return false
        }
    }

    private func advance() {
        if isLastStep { save() } else { skip() }
    }

    private func skip() {
        guard let next = Step(rawValue: step.rawValue + 1) else { return }
        forward = true
        codeFocused = false
        withAnimation(.easeInOut(duration: 0.25)) { step = next }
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
