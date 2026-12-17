import SwiftUI
import UniformTypeIdentifiers

/// One self-contained document. CloudKit tokens and account details stay on-device.
struct InventoryBackup: Codable, FileDocument {
    struct Entry: Codable {
        let item: InventoryItem
        let photo: Data?
    }

    let version: Int
    let entries: [Entry]

    static var readableContentTypes: [UTType] { [.json] }

    /// Every saved item, archived ones included, except test objects, which
    /// stay on this device. The archive fields are optional, so this is still version 1.
    init(store: InventoryStore) throws {
        version = 1
        entries = try store.items.filter { !Taxonomy.isTest($0.classification) }.map { item in
            let photo = item.hasImage ? try Data(contentsOf: store.imageURL(for: item.id), options: .mappedIfSafe) : nil
            return Entry(item: item, photo: photo)
        }
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        try self.init(data: data)
    }

    init(contentsOf url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else {
            throw SharingProblem("Choose an Inventory backup ending in .json.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
        guard version == 1 else { throw CocoaError(.fileReadUnknown) }
        for entry in entries {
            try entry.item.validateSnapshot()
            guard entry.item.hasImage == (entry.photo != nil) else { throw CocoaError(.fileReadCorruptFile) }
            if let photo = entry.photo, PlatformImage(data: photo) == nil {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try JSONEncoder().encode(self))
    }

    func missing(from items: [InventoryItem]) -> [Entry] {
        var ids = Set(items.map(\.id))
        var codes = Set(items.compactMap(\.barcode))
        return entries.filter { entry in
            let item = entry.item
            // Test objects from an older backup are never imported.
            guard !ids.contains(item.id), !Taxonomy.isTest(item.classification) else { return false }
            // Archived entries may share a code. Restoring one checks for conflicts,
            // so skipping it here would only lose it.
            if !item.isArchived, let code = item.barcode?.trimmingCharacters(in: .whitespacesAndNewlines),
               !code.isEmpty, !codes.insert(code).inserted { return false }
            ids.insert(item.id)
            return true
        }
    }
}

#if os(macOS)
extension View {
    func backupDropTarget(receive: @escaping (Result<URL, Error>) -> Void) -> some View {
        modifier(BackupDropTarget(receive: receive))
    }
}

private struct BackupDropTarget: ViewModifier {
    let receive: (Result<URL, Error>) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
                        .background(Color.accentColor.opacity(0.12))
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
                guard providers.count == 1, let provider = providers.first else {
                    receive(.failure(SharingProblem("Drop one Inventory backup at a time.")))
                    return true
                }
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    DispatchQueue.main.async {
                        if let data = data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                            receive(.success(url))
                        } else {
                            receive(.failure(error ?? SharingProblem("Could not read the dropped file.")))
                        }
                    }
                }
                return true
            }
    }
}
#endif

// MARK: - Sharing

extension InventoryBackup {
    /// Private temporary folder for the file handed to AirDrop, Files or Mail.
    /// Cleared before each export and once sharing finishes.
    static var sharingFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Inventory Export", isDirectory: true)
    }

    /// Writes the backup as a dated JSON file that Import Backup accepts.
    func writeForSharing(on date: Date = Date()) throws -> URL {
        Self.removeSharedFiles()
        try FileManager.default.createDirectory(at: Self.sharingFolder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let url = Self.sharingFolder.appendingPathComponent("Inventory Backup \(formatter.string(from: date)).json")
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try JSONEncoder().encode(self).write(to: url, options: options)
        return url
    }

    static func removeSharedFiles() {
        try? FileManager.default.removeItem(at: sharingFolder)
    }
}

#if os(iOS)
import UIKit

/// The system share sheet: AirDrop, Save to Files, Mail and other apps.
enum BackupShareSheet {
    /// Main thread. `finished` is called once, with whether an activity completed.
    static func present(_ url: URL, finished: @escaping (Bool, Error?) -> Void) {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard var top = window?.rootViewController else {
            finished(false, SharingProblem("Could not open the share sheet. Try again."))
            return
        }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, error in finished(completed, error) }
        if let popover = controller.popoverPresentationController {   // iPad
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
    }
}
#else
import AppKit

/// The Mac share menu, anchored to the export button, with Save to File added
/// at the top because the system menu has no save option.
final class BackupSharePicker: NSObject, ObservableObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    enum Outcome { case shared, save, cancelled, failed(Error) }

    fileprivate weak var anchor: NSView?
    private var finished: ((Outcome) -> Void)?

    /// Main thread. `finished` is called once.
    func show(_ url: URL, finished: @escaping (Outcome) -> Void) {
        guard let anchor = anchor, anchor.window != nil else {
            finished(.failed(SharingProblem("Could not open the share menu. Try again.")))
            return
        }
        self.finished = finished
        let picker = NSSharingServicePicker(items: [url])
        picker.delegate = self
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    private func finish(_ outcome: Outcome) {
        let callback = finished
        finished = nil
        callback?(outcome)
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                              proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
        let image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil) ?? NSImage()
        let save = NSSharingService(title: "Save to File…", image: image, alternateImage: nil) { [weak self] in
            self?.finish(.save)
        }
        return [save] + proposed
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, delegateFor sharingService: NSSharingService) -> NSSharingServiceDelegate? {
        self
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        if service == nil { finish(.cancelled) }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        finish(.shared)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        if (error as? CocoaError)?.code == .userCancelled { finish(.cancelled) } else { finish(.failed(error)) }
    }

    /// Place behind the export button so the menu opens next to it.
    struct Anchor: NSViewRepresentable {
        let picker: BackupSharePicker
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            picker.anchor = view
            return view
        }
        func updateNSView(_ nsView: NSView, context: Context) { picker.anchor = nsView }
    }
}
#endif
