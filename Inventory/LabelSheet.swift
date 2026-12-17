import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Preview, print and export a 41.275 × 30.1625 mm sticker for one item.
struct LabelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var center: PrintCenter
    @EnvironmentObject private var store: InventoryStore
    let item: InventoryItem
    @AppStorage("labelStyle") private var savedStyle = LabelStyle.classic.rawValue
    private var style: LabelStyle { LabelStyle(saved: savedStyle) }
    @State private var showInventory = false
    @State private var printError: String?
    /// Whether the item was saved when this sheet opened.
    @State private var wasSaved: Bool?
    #if os(macOS)
    @State private var choosingPrinter = false
    #endif

    /// The label printer's resolution. Bars are sized in whole dots of it.
    static let printerDPI = 203
    private let dpi = LabelSheet.printerDPI

    private var preview: (image: CGImage, result: LabelRenderer.Result)? {
        // Render at 4× the printer resolution so the preview shows the real dot layout.
        guard let image = LabelRenderer.bitmap(for: item, dpi: CGFloat(dpi), scale: 4, style: style),
              let scratch = makeGrayContext(width: 1, height: 1) else { return nil }
        // Runs the layout once more just to read its notes.
        let result = LabelRenderer.draw(item, in: scratch, dpi: CGFloat(dpi), style: style)
        return (image, result)
    }

    var body: some View {
        #if os(macOS)
        content
            .padding(24)
            .frame(width: 520)
        #else
        NavigationStack {
            ScrollView { content.padding(20) }
                .navigationTitle("Print Label")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
        }
        #endif
    }

    /// Set if the item was archived or deleted while this sheet was open.
    private var blocked: String? { center.problem(for: item, wasSaved: wasSaved) }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                #if os(macOS)
                Text("Print Label")
                    .font(.system(size: 20, weight: .semibold))
                #endif
                Spacer()
                Text("1-5/8\" × 1-3/16\"")
                    .foregroundColor(.secondary)
            }

            Picker("Style", selection: Binding(get: { style }, set: { savedStyle = $0.rawValue })) {
                ForEach(LabelStyle.available) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)

            if let preview = preview {
                HStack {
                    Spacer()
                    Image(decorative: preview.image, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(LabelRenderer.size, contentMode: .fit)
                        .frame(maxWidth: LabelRenderer.size.width * 3.5)
                        .background(Color.white)
                        .cornerRadius(6)
                        .shadow(radius: 4)
                    Spacer()
                }
                ForEach(preview.result.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle")
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("Sized for your 203 dpi thermal printer: every bar is a whole number of printer dots, so it prints sharp.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                center.enqueue(LabelJob(item: item, store: store, style: style))
                dismiss()
            } label: {
                Label("Add to Queue", systemImage: "text.badge.plus")
            }
            .buttonStyle(.bordered)
            .disabled(blocked != nil)
            if let error = blocked ?? printError ?? center.error {
                Text(error).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .onAppear { if wasSaved == nil { wasSaved = store.items.contains { $0.id == item.id } } }
        .sheet(isPresented: $showInventory) { PrintSheet() }
    }

    // MARK: - Actions

    private var fileName: String {
        let name = item.name.isEmpty ? (item.barcode ?? "Item") : item.name
        return name.replacingOccurrences(of: "/", with: "-") + " label"
    }

    @ViewBuilder private var printOptions: some View {
        Button("Print through Inventory (SUPVAN)") {
            printError = nil
            let job = LabelJob(item: item, store: store, style: style)
            if !center.printFromCard(job) { showInventory = true }
        }
        #if os(macOS)
        Button("Print through macOS…", action: printLabel)
        #else
        Button("Print with AirPrint…", action: printLabel)
        #endif
    }

    #if os(macOS)
    private var actions: some View {
        HStack {
            Button("Save PDF…", action: savePDF)
            Button("Save PNG…", action: savePNG)
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(center.sending ? "Printing…" : "Print…") { choosingPrinter = true }
                .keyboardShortcut(.defaultAction)
                .disabled(center.sending || blocked != nil)
                .confirmationDialog("How would you like to print?", isPresented: $choosingPrinter,
                                    titleVisibility: .visible) {
                    printOptions
                    Button("Cancel", role: .cancel) {}
                }
        }
    }

    private func printLabel() {
        let info = NSPrintInfo()
        info.paperSize = LabelRenderer.size
        info.topMargin = 0; info.bottomMargin = 0; info.leftMargin = 0; info.rightMargin = 0
        info.horizontalPagination = .fit
        info.verticalPagination = .fit
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        let operation = NSPrintOperation(view: LabelPrintView(item: item, dpi: CGFloat(dpi), style: style), printInfo: info)
        operation.jobTitle = fileName
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        operation.printPanel.options.formUnion([.showsPaperSize, .showsOrientation, .showsScaling, .showsPreview])
        let job = LabelJob(item: item, store: store, style: style)
        if operation.run() { center.completed(job, on: operation.printInfo.printer.name, confirmed: false) }
    }

    private func savePDF() {
        guard let data = LabelRenderer.pdfData(for: item, dpi: CGFloat(dpi), style: style) else { return }
        save(data, type: .pdf, ext: "pdf")
    }

    private func savePNG() {
        guard let data = LabelRenderer.pngData(for: item, dpi: CGFloat(dpi), style: style) else { return }
        save(data, type: .png, ext: "png")
    }

    private func save(_ data: Data, type: UTType, ext: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = fileName + "." + ext
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }
    #else
    /// The label files, written to a temporary folder for sharing.
    private func exportURL(_ ext: String) -> URL? {
        let data = ext == "pdf" ? LabelRenderer.pdfData(for: item, dpi: CGFloat(dpi), style: style)
                                : LabelRenderer.pngData(for: item, dpi: CGFloat(dpi), style: style)
        guard let data = data else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName + "." + ext)
        return (try? data.write(to: url)).map { url }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Menu {
                printOptions
            } label: {
                Label(center.sending ? "Printing…" : "Print…", systemImage: "printer")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(center.sending || blocked != nil)
            HStack(spacing: 12) {
                if let pdf = exportURL("pdf") {
                    ShareLink(item: pdf) { Label("Share PDF", systemImage: "doc").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                }
                if let png = exportURL("png") {
                    ShareLink(item: png) { Label("Share PNG", systemImage: "photo").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(.top, 8)
    }

    /// AirPrint (or any iOS printer) with the label PDF; it carries the 41.275 × 30.1625 mm size.
    private func printLabel() {
        printError = nil
        guard let data = LabelRenderer.pdfData(for: item, dpi: CGFloat(dpi), style: style) else {
            printError = "Could not create the label PDF."
            return
        }
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .grayscale
        info.jobName = fileName
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info
        controller.printingItem = data
        let job = LabelJob(item: item, store: store, style: style)
        let presented = controller.present(animated: true) { _, completed, error in
            if let error = error { printError = error.localizedDescription; return }
            if completed { center.completed(job, on: "System Print", confirmed: false) }
        }
        if !presented { printError = "Could not open AirPrint." }
    }
    #endif
}
