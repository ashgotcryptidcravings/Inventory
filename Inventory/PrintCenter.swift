import SwiftUI
import ImageIO
import CoreBluetooth

struct LabelJob: Identifiable, Codable {
    let id: UUID
    let item: InventoryItem
    let thumbnail: Data?
    var date: Date
    var destination: String?

    init(item: InventoryItem, store: InventoryStore) {
        id = UUID()
        self.item = item
        date = Date()
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 144]
        if item.hasImage, let source = CGImageSourceCreateWithURL(store.imageURL(for: item.id) as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            thumbnail = pngData(from: image, dpi: 72)
        } else { thumbnail = nil }
    }
}

@MainActor
final class PrintCenter: ObservableObject {
    struct Jobs: Codable {
        var queue = [LabelJob]()
        var history = [LabelJob]()
    }

    let printer = SupvanPrinter()
    @Published private(set) var jobs = Jobs()
    @Published private(set) var sending = false
    @Published var error: String?
    private let file: URL

    init(folder: URL? = nil) {
        let base = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Inventory")
        file = base.appendingPathComponent("PrintJobs.json")
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                jobs = try JSONDecoder().decode(Jobs.self, from: Data(contentsOf: file))
            }
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        do { try JSONEncoder().encode(jobs).write(to: file, options: .atomic) }
        catch { self.error = "Could not save print jobs. \(error.localizedDescription)" }
    }

    func enqueue(_ job: LabelJob) {
        // Test objects are never printed.
        guard !Taxonomy.isTest(job.item.classification) else { return }
        jobs.queue.append(job)
        save()
    }

    func remove(_ id: UUID) {
        guard !sending else { return }
        jobs.queue.removeAll { $0.id == id }
        save()
    }

    func completed(_ job: LabelJob, on destination: String) {
        var printed = job
        printed.destination = destination
        printed.date = Date()
        jobs.queue.removeAll { $0.id == job.id }
        jobs.history.insert(printed, at: 0)
        save()
    }

    static func printerRaster(_ image: CGImage) -> [UInt8] {
        var gray = [UInt8](repeating: 255, count: 320 * 240)
        gray.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress, width: 320, height: 240, bitsPerComponent: 8,
                                bytesPerRow: 320, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            ctx?.interpolationQuality = .none
            // Crop only white margins. Scaling 330 × 241 to the firmware raster distorts bars.
            let x = (320 - image.width) / 2
            let y = (240 - image.height) / 2
            ctx?.draw(image, in: CGRect(x: x, y: y, width: image.width, height: image.height))
        }
        return gray
    }

    /// Send only a fresh, first-in-line label. Otherwise show the queue so the
    /// user can connect, check an uncertain job, or print older labels in order.
    func printFromCard(_ job: LabelJob) -> Bool {
        guard !Taxonomy.isTest(job.item.classification) else { return false }
        guard !jobs.queue.contains(where: { $0.item == job.item }) else { return false }
        enqueue(job)
        guard jobs.queue.first?.id == job.id, !sending, !printer.busy,
              printer.connectedName != nil else { return false }
        printNext()
        return sending
    }

    func printNext() {
        guard !sending, !printer.busy, let job = jobs.queue.first, let name = printer.connectedName else { return }
        guard !Taxonomy.isTest(job.item.classification) else {
            remove(job.id)
            error = "Test items can't be printed. Removed it from the queue."
            return
        }
        guard let image = LabelRenderer.bitmap(for: job.item, dpi: CGFloat(LabelSheet.printerDPI)) else {
            error = "Could not render this label."
            return
        }
        let gray = Self.printerRaster(image)
        guard gray.contains(where: { $0 < 160 }) else { error = "Empty label."; return }
        sending = true
        error = nil
        Task {
            do {
                try await printer.printPage(gray)
                completed(job, on: name)
            } catch { self.error = error.localizedDescription }
            sending = false
        }
    }
}

struct PrintSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var center: PrintCenter

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Print").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            jobs
        }
        #if os(macOS)
        .frame(width: 540, height: 540)
        #endif
    }

    private var jobs: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                PrinterPanel(printer: center.printer)
                if let error = center.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundColor(.orange)
                }
                Text("Next in Queue (\(center.jobs.queue.count))").font(.headline)
                if center.jobs.queue.isEmpty {
                    Text("Open a saved item with a code, tap the printer, then choose Add to Queue.")
                        .foregroundColor(.secondary)
                }
                ForEach(center.jobs.queue) { job in
                    PrintJobRow(job: job) {
                        Button("Remove") { center.remove(job.id) }.disabled(center.sending)
                    }
                }
                Group {
                    Text("Last Printed").font(.headline)
                    if let last = center.jobs.history.first {
                        PrintJobRow(job: last) { }
                    } else {
                        Text("No completed labels on this device.").foregroundColor(.secondary)
                    }
                    Text("Print History • \(center.jobs.history.count) jobs").font(.headline)
                    ForEach(center.jobs.history.dropFirst()) { job in
                        PrintJobRow(job: job) { }
                    }
                }
                Text("Queue and history are stored on this device. System print jobs appear after the print service accepts them.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .padding(20)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(Color.appBackground.ignoresSafeArea())
    }
}

private struct PrinterPanel: View {
    @EnvironmentObject private var center: PrintCenter
    @ObservedObject var printer: SupvanPrinter

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("SUPVAN T50M Pro", systemImage: "printer").font(.title2.bold())
            Text("Bluetooth LE • 203 dpi • 1-5/8\" × 1-3/16\"").foregroundColor(.secondary)
            Picker("Edge that comes out first", selection: $printer.leadingEdge) {
                Text("Long edge").tag(SupvanProtocol.LeadingEdge.long)
                Text("Short edge").tag(SupvanProtocol.LeadingEdge.short)
            }
            .pickerStyle(.menu)
            .disabled(printer.busy || center.sending)
            if let name = printer.connectedName {
                Text(name).font(.headline)
                if let signal = printer.signal { Text("Signal \(signal) dBm") }
                if let status = printer.status {
                    Text(status.fault ?? (status.printing ? "Printing" : status.busy ? "Busy" : "Ready"))
                    if let volts = status.volts { Text(String(format: "Battery %.2f V", volts)) }
                    Text("Printer page counter  \(status.pages)")
                }
                HStack {
                    Button("Refresh") { printer.refresh() }
                    Button("Disconnect") { printer.disconnect() }
                }
                .disabled(printer.busy || center.sending)
                Button(center.sending ? "Printing…" : "Print Next") { center.printNext() }
                    .buttonStyle(.borderedProminent)
                    .disabled(printer.busy || center.sending || center.jobs.queue.isEmpty)
            } else {
                Button(printer.scanning ? "Stop Searching" : "Find Bluetooth Printer") {
                    if printer.scanning { printer.stopSearch() } else { printer.search() }
                }
                ForEach(printer.printers, id: \.identifier) { device in
                    Button("Connect to \(device.name ?? device.identifier.uuidString)") { printer.connect(device) }
                }
                Text("Select your T50M Pro only. It may appear as T0… Close other printer apps first.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if let message = printer.message { Text(message).foregroundColor(.orange) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inventoryFieldBox()
        .onDisappear { printer.stopSearch() }
    }
}

private struct PrintJobRow<Actions: View>: View {
    let job: LabelJob
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ItemPhoto(image: job.thumbnail.flatMap { PlatformImage(data: $0) })
                    .frame(width: 60, height: 60).clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading) {
                    Text(job.item.name.isEmpty ? "Untitled" : job.item.name).font(.headline)
                    Text(job.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    if let destination = job.destination { Text(destination).font(.caption).foregroundColor(.secondary) }
                }
                Spacer()
                actions()
            }
            if let label = LabelRenderer.bitmap(for: job.item, dpi: CGFloat(LabelSheet.printerDPI)) {
                Image(decorative: label, scale: 1).interpolation(.none).resizable().scaledToFit()
                    .frame(maxWidth: 210).cornerRadius(6)
            }
            Text(job.item.barcode ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inventoryFieldBox()
    }
}
