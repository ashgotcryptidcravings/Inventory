import SwiftUI

final class InventoryStore: ObservableObject {
    @Published private(set) var items: [InventoryItem] = []
    private(set) var loadedSafely = false
    @Published var storageError: String?

    /// A change made on this device (not one that arrived from iCloud).
    enum LocalChange {
        case saved(UUID, photoChanged: Bool)
        case deleted(UUID)
        case imported([InventoryItem])
    }
    /// Told about local edits so they can be synced (see CloudSync).
    var onLocalChange: ((LocalChange) -> Void)?

    let folder: URL
    private let cache = NSCache<NSString, PlatformImage>()

    private var jsonURL: URL { folder.appendingPathComponent("items.json") }
    private var imagesFolder: URL { folder.appendingPathComponent("Images", isDirectory: true) }

    init(folder: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        self.folder = folder ?? base.appendingPathComponent("Inventory", isDirectory: true)
        try? FileManager.default.createDirectory(at: imagesFolder,
                                                 withIntermediateDirectories: true)
        load()
    }

    // MARK: - Items

    /// Adds a new item (at the top) or replaces an existing one.
    @discardableResult
    func upsert(_ item: InventoryItem, image: PlatformImage? = nil) -> Bool {
        var item = item
        item.modifiedAt = Date()
        do {
            if let image = image {
                guard let photo = StoredPhoto.data(for: image) else { throw CocoaError(.fileWriteUnknown) }
                let url = imageURL(for: item.id)
                try photo.write(to: url, options: .atomic)
                cache.setObject(PlatformImage.load(contentsOf: url) ?? image, forKey: item.id.uuidString as NSString)
                item.hasImage = true
            }
            try replace(item)
            onLocalChange?(.saved(item.id, photoChanged: image != nil))
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    /// The saved item with this barcode, if any.
    func item(withBarcode code: String) -> InventoryItem? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }
        return items.first { $0.barcode == code }
    }

    func delete(_ id: UUID) {
        do {
            try applyRemoteDeletion(id)
            onLocalChange?(.deleted(id))
        } catch {
            storageError = error.localizedDescription
        }
    }

    // MARK: - Changes from iCloud (these don't count as local edits)

    func applyRemote(_ item: InventoryItem, photo: URL?) throws {
        if let photo = photo {
            // Photos from older builds arrive full size. Shrinking the local copy
            // doesn't queue an upload.
            try StoredPhoto.compact(Data(contentsOf: photo)).write(to: imageURL(for: item.id), options: .atomic)
        } else if item.hasImage {
            throw CocoaError(.fileReadNoSuchFile)
        } else {
            try? FileManager.default.removeItem(at: imageURL(for: item.id))
        }
        cache.removeObject(forKey: item.id.uuidString as NSString)
        try replace(item)
    }

    private func replace(_ item: InventoryItem) throws {
        var updated = items
        if let index = updated.firstIndex(where: { $0.id == item.id }) {
            updated[index] = item
        } else {
            updated.insert(item, at: 0)
        }
        try commit(updated)
    }

    func applyRemoteDeletion(_ id: UUID) throws {
        guard items.contains(where: { $0.id == id }) else { return }
        try commit(items.filter { $0.id != id })
        try? FileManager.default.removeItem(at: imageURL(for: id))
        cache.removeObject(forKey: id.uuidString as NSString)
    }

    /// Only write images for new IDs. Publish one list and queue one sync batch.
    func restore(_ backup: InventoryBackup) throws -> Int {
        let additions = backup.missing(from: items)
        guard !additions.isEmpty else { return 0 }
        let imported = additions.map(\.item)
        var written: [URL] = []
        do {
            for entry in additions {
                if let photo = entry.photo {
                    let url = imageURL(for: entry.item.id)
                    try StoredPhoto.compact(photo).write(to: url, options: .atomic)
                    written.append(url)
                }
            }
            try commit(imported + items)
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        onLocalChange?(.imported(imported))
        return imported.count
    }

    // MARK: - Images

    func imageURL(for id: UUID) -> URL {
        imagesFolder.appendingPathComponent("\(id.uuidString).jpg")
    }

    func image(for item: InventoryItem) -> PlatformImage? {
        guard item.hasImage else { return nil }
        let key = item.id.uuidString as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = PlatformImage.load(contentsOf: imageURL(for: item.id)) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    // MARK: - Saving

    private func commit(_ updated: [InventoryItem]) throws {
        try JSONEncoder().encode(updated).write(to: jsonURL, options: .atomic)
        items = updated
        loadedSafely = true
    }

    private func load() {
        guard let data = try? Data(contentsOf: jsonURL),
              var decoded = try? JSONDecoder().decode([InventoryItem].self, from: data)
        else { return }
        loadedSafely = true
        // "Brand" used to be a separate classification field; it's the
        // Brand / Manufacturer field now.
        for index in decoded.indices {
            guard let brand = decoded[index].attributes?["brand"] else { continue }
            if decoded[index].manufacturer.isEmpty { decoded[index].manufacturer = brand }
            decoded[index].attributes?.removeValue(forKey: "brand")
            if decoded[index].attributes?.isEmpty == true { decoded[index].attributes = nil }
        }
        items = decoded
    }
}
