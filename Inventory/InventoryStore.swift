import SwiftUI

final class InventoryStore: ObservableObject {
    /// Everything saved, including the Archive. Use this for lookups by ID,
    /// duplicate checks, sync and backups, and `activeItems` for lists and jobs.
    @Published private(set) var items: [InventoryItem] = []
    var activeItems: [InventoryItem] { items.filter { !$0.isArchived } }
    /// Most recently archived first.
    var archivedItems: [InventoryItem] {
        items.filter(\.isArchived).sorted { ($0.archivedAt ?? .distantPast) > ($1.archivedAt ?? .distantPast) }
    }
    private(set) var loadedSafely = false
    @Published var storageError: String?

    /// A change made on this device (not one that arrived from iCloud).
    enum LocalChange {
        case saved(UUID, photoChanged: Bool)
        case deleted(UUID)
        /// Several items changed in one save. Photos didn't.
        case updated([UUID])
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
    func upsert(_ item: InventoryItem, image: PlatformImage? = nil,
                replacing original: InventoryItem? = nil, stock action: StockAction? = nil) -> Bool {
        var item = item
        do {
            let saved = items.first { $0.id == item.id }
            if let original = original, saved != original { throw StockProblem.stale }
            if let saved = saved {
                guard !Taxonomy.isTest(saved.classification) else { throw StockProblem.unsupported }
                // Only archive, unarchive and sync may change the archive state.
                guard !saved.isArchived else { throw ArchiveProblem.archived }
                guard item.archiveLevel == saved.archiveLevel, !item.isArchived else { throw StockProblem.stale }
                item.label = saved.label   // only updateLabel and sync change it
                // A full draft may change metadata, but only an explicit stock
                // action can enter or leave Missing or advance the revision.
                guard item.stockRevision == saved.stockRevision,
                      item.status == saved.status,
                      !saved.stockLocked || item.stockAmount == saved.stockAmount else {
                    throw saved.stockLocked ? StockProblem.locked : StockProblem.stale
                }
                if item.stockAmount != saved.stockAmount {
                    guard action == nil else { throw StockProblem.conflict }
                    item = try item.applyingStock(.amount(item.stockAmount))
                }
            } else if !Taxonomy.isTest(item.classification) {
                try item.validateSnapshot()
                if item.label == nil { item.label = LabelRecord() }   // known to be unprinted
                if item.itemStatus == .outOfStock { item = try item.applyingStock(.outOfStock) }
                else if item.status == nil { item = try item.applyingStock(.amount(item.stockAmount)) }
            }
            if let action = action { item = try item.applyingStock(action) }
            if saved == item && image == nil { return true }
            item.modifiedAt = Date()
            if let image = image {
                guard let photo = StoredPhoto.data(for: image) else { throw CocoaError(.fileWriteUnknown) }
                item.hasImage = true
                try replace(item, writing: photo)
            } else {
                try replace(item)
            }
            onLocalChange?(.saved(item.id, photoChanged: image != nil))
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func updateStock(_ action: StockAction, for original: InventoryItem) -> Bool {
        upsert(original, replacing: original, stock: action)
    }

    /// The saved item with this barcode, if any. An active item always wins;
    /// otherwise the match may be archived, and the caller offers to restore it.
    func item(withBarcode code: String, excluding id: UUID? = nil) -> InventoryItem? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }
        let matches = items.filter { $0.barcode == code && $0.id != id }
        return matches.first { !$0.isArchived } ?? matches.first
    }

    /// Records which currency older amounts are in. The numbers don't change.
    @discardableResult
    func assignCurrency(_ code: String) -> Int {
        var updated = items, ids = [UUID]()
        for index in updated.indices where updated[index].averageWorth != nil && updated[index].currency == nil
            && !updated[index].isArchived && !Taxonomy.isTest(updated[index].classification) {
            updated[index].currency = code
            updated[index].modifiedAt = Date()
            ids.append(updated[index].id)
        }
        guard !ids.isEmpty else { return 0 }
        do {
            try commit(updated)
            onLocalChange?(.updated(ids))
            return ids.count
        } catch {
            storageError = error.localizedDescription
            return 0
        }
    }

    // MARK: - Label

    /// Pass `code` when the action is about a particular printed or scanned
    /// label, so an old one can't change an item whose code has since changed.
    func updateLabel(_ action: LabelAction, for id: UUID, code: String? = nil) throws {
        guard let saved = items.first(where: { $0.id == id }), code == nil || saved.barcode == code else {
            throw LabelProblem.stale
        }
        var updated = try saved.applyingLabel(action)
        guard updated != saved else { return }
        updated.modifiedAt = Date()
        try replace(updated)
        onLocalChange?(.saved(id, photoChanged: false))
    }

    /// `expected` is the item as shown when the user confirmed the placement.
    /// A repeated callback carries the old label log and is rejected as stale.
    func verifyLabel(_ expected: InventoryItem, scanned: String, placed: Bool) throws {
        guard placed else { throw LabelProblem.placement }
        guard let saved = items.first(where: { $0.id == expected.id }),
              saved.barcode == expected.barcode, saved.label == expected.label else { throw LabelProblem.stale }
        guard saved.labelMatches(scanned) else { throw LabelProblem.mismatch }
        try updateLabel(.verified, for: saved.id, code: saved.barcode)
    }

    // MARK: - Archive

    /// The ordinary Delete. Test objects have no Archive and are removed outright.
    @discardableResult
    func delete(_ id: UUID) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        if Taxonomy.isTest(item.classification) { return remove(id) }
        return setArchived(true, id)
    }

    /// An active item that already uses this archived item's code, if any.
    func restoreConflict(for item: InventoryItem) -> InventoryItem? {
        guard let code = item.barcode, let other = self.item(withBarcode: code, excluding: item.id),
              !other.isArchived else { return nil }
        return other
    }

    /// Returns an archived item to the inventory under the same identity.
    @discardableResult
    func unarchive(_ id: UUID) -> Bool { setArchived(false, id) }

    private func setArchived(_ archive: Bool, _ id: UUID) -> Bool {
        do {
            guard let saved = items.first(where: { $0.id == id }) else { throw StockProblem.stale }
            var updated = try saved.archiving(archive)
            if !archive, let other = restoreConflict(for: saved) {
                throw ArchiveProblem.codeInUse(other.displayName)
            }
            updated.modifiedAt = Date()
            try replace(updated)
            onLocalChange?(.saved(id, photoChanged: false))
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    /// Permanently removes an archived item and its photo, here and in iCloud.
    @discardableResult
    func purge(_ id: UUID) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        guard item.isArchived else {
            storageError = ArchiveProblem.active.localizedDescription
            return false
        }
        return remove(id)
    }

    private func remove(_ id: UUID) -> Bool {
        do {
            try applyRemoteDeletion(id)
            onLocalChange?(.deleted(id))
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    // MARK: - Changes from iCloud (these don't count as local edits)

    func applyRemote(_ item: InventoryItem, photo: URL?, keepLocalPhoto: Bool = false) throws {
        let item = try item.checkedRemoteStock()
        if let saved = items.first(where: { $0.id == item.id }) {
            guard item.lockRevision >= saved.lockRevision,
                  item.archiveLevel >= saved.archiveLevel else { throw StockProblem.stale }
            if saved.stockLocked && item.lockRevision == saved.lockRevision
                && InventoryItem.frozenAmount(saved.stockAmount, item.stockAmount) != item.stockAmount {
                throw StockProblem.locked
            }
        }
        if keepLocalPhoto {
            try replace(item)
            return
        }
        if let photo = photo {
            try replace(item, writing: StoredPhoto.compact(Data(contentsOf: photo)))
        } else if item.hasImage {
            throw CocoaError(.fileReadNoSuchFile)
        } else {
            try replace(item)
            try? FileManager.default.removeItem(at: imageURL(for: item.id))
            cache.removeObject(forKey: item.id.uuidString as NSString)
        }
    }

    /// A full edit can change stock and photo together. Publish the cache
    /// change only after both files succeed, and roll back on a JSON failure.
    private func replace(_ item: InventoryItem, writing photo: Data) throws {
        let url = imageURL(for: item.id)
        let previous = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        try photo.write(to: url, options: .atomic)
        cache.removeObject(forKey: item.id.uuidString as NSString)
        do {
            try replace(item)
        } catch {
            if let previous = previous { try previous.write(to: url, options: .atomic) }
            else { try FileManager.default.removeItem(at: url) }
            throw error
        }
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
        for item in imported { try item.validateSnapshot() }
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
