import SwiftUI

final class InventoryStore: ObservableObject {
    @Published var items: [InventoryItem] = [] {
        didSet { save() }
    }

    /// A change made on this device (not one that arrived from iCloud).
    enum LocalChange {
        case saved(UUID, photoChanged: Bool)
        case deleted(UUID)
    }
    /// Told about local edits so they can be synced (see CloudSync).
    var onLocalChange: ((LocalChange) -> Void)?

    private let folder: URL
    private let cache = NSCache<NSString, PlatformImage>()

    private var jsonURL: URL { folder.appendingPathComponent("items.json") }
    private var imagesFolder: URL { folder.appendingPathComponent("Images", isDirectory: true) }

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        folder = base.appendingPathComponent("Inventory", isDirectory: true)
        try? FileManager.default.createDirectory(at: imagesFolder,
                                                 withIntermediateDirectories: true)
        load()
    }

    // MARK: - Items

    /// Adds a new item (at the top) or replaces an existing one.
    func upsert(_ item: InventoryItem) {
        var item = item
        item.modifiedAt = Date()
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.insert(item, at: 0)
        }
        onLocalChange?(.saved(item.id, photoChanged: false))
    }

    /// The saved item with this barcode, if any.
    func item(withBarcode code: String) -> InventoryItem? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }
        return items.first { $0.barcode == code }
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: imageURL(for: id))
        cache.removeObject(forKey: id.uuidString as NSString)
        items.removeAll { $0.id == id }
        onLocalChange?(.deleted(id))
    }

    // MARK: - Changes from iCloud (these don't count as local edits)

    /// Adds or replaces an item that arrived from another device. `photo`: a new
    /// photo file to use, `.some(nil)` to remove the photo, `nil` to leave it as is.
    func applyRemote(_ item: InventoryItem, photo: URL??) {
        var item = item
        switch photo {
        case .some(.some(let file)):
            try? FileManager.default.removeItem(at: imageURL(for: item.id))
            try? FileManager.default.copyItem(at: file, to: imageURL(for: item.id))
            cache.removeObject(forKey: item.id.uuidString as NSString)
            item.hasImage = true
        case .some(.none):
            try? FileManager.default.removeItem(at: imageURL(for: item.id))
            cache.removeObject(forKey: item.id.uuidString as NSString)
            item.hasImage = false
        case .none:
            item.hasImage = items.first { $0.id == item.id }?.hasImage ?? false
        }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.insert(item, at: 0)
        }
    }

    /// Removes an item that was deleted on another device.
    func applyRemoteDeletion(_ id: UUID) {
        guard items.contains(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: imageURL(for: id))
        cache.removeObject(forKey: id.uuidString as NSString)
        items.removeAll { $0.id == id }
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

    func saveImage(_ image: PlatformImage, for id: UUID) {
        guard let data = image.jpegData(quality: 0.85) else { return }

        try? data.write(to: imageURL(for: id))
        cache.setObject(image, forKey: id.uuidString as NSString)
        objectWillChange.send()
        onLocalChange?(.saved(id, photoChanged: true))
    }

    // MARK: - Saving

    private func save() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: jsonURL, options: .atomic)
        } catch {
            print("Save failed: \(error)")
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: jsonURL),
              var decoded = try? JSONDecoder().decode([InventoryItem].self, from: data)
        else { return }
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
