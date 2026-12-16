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
