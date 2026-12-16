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

    init(store: InventoryStore) throws {
        version = 1
        entries = try store.items.map { item in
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
            guard !ids.contains(item.id) else { return false }
            if let code = item.barcode?.trimmingCharacters(in: .whitespacesAndNewlines),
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
