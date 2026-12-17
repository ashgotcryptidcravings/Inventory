import CloudKit
import Combine
import SwiftUI
import UserNotifications

/// The owner writes to a private zone. Participants see that same zone in
/// their shared database. Only one destination is active on a device.
@MainActor
final class CloudSync: ObservableObject {
    static let containerID = "iCloud.com.Foundation.Inventory"

    enum Status: Equatable {
        case off(String)          // not configured / no entitlement
        case noAccount            // not signed in to iCloud
        case syncing
        case upToDate(Date)
        case failed(String)
    }

    @Published private(set) var status: Status = .off("Starting…")

    private let store: InventoryStore
    private(set) var container: CKContainer?
    var isParticipant: Bool { state.sharedOwner != nil }
    private var database: CKDatabase? {
        isParticipant ? container?.sharedCloudDatabase : container?.privateCloudDatabase
    }
    private var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "Inventory", ownerName: state.sharedOwner ?? CKCurrentUserDefaultName)
    }
    @Published var invitation: InventoryInvitation?
    @Published var sharingError: String?
    private var requestedJoin: InventoryInvitation?
    private static let recordType = "Item"

    var serverRoute: String { (state.account ?? "") + "/" + (state.sharedOwner ?? "") }

    private(set) var state = SyncState()
    private var running = false
    private var again = false
    private var timer: Timer?
    private var foreground = false
    private var retryAfter = Date.distantPast
    private var pushDebounce: DispatchWorkItem?
    private var observers: [AnyCancellable] = []
    /// Changes received from other devices in this run, announced once at its end.
    private(set) var notices: [InventoryNotice] = []

    // MARK: - Persistent sync state

    struct SyncState: Codable {
        var account: String?
        var sharedOwner: String?
        var changeToken: Data?
        var initialPullComplete: Bool?
        var zoneReady = false
        var subscribed = false
        /// Items with local changes to upload.
        var pending: Set<UUID> = []
        /// Items whose photo changed locally.
        var pendingPhotos: Set<UUID> = []
        /// Items deleted locally, to delete in iCloud.
        var pendingDeletes: Set<UUID> = []
        /// Server "system fields" of each record (lets updates go through cleanly).
        var systemFields: [UUID: Data] = [:]
    }

    private var stateURL: URL { store.folder.appendingPathComponent("CloudSyncState.json") }

    private func persist(_ value: SyncState) throws {
        try JSONEncoder().encode(value).write(to: stateURL, options: .atomic)
    }

    private func saveState() {
        do { try persist(state) }
        catch { status = .failed(error.localizedDescription) }
    }

    // MARK: - Setup

    init(store: InventoryStore, enableCloud: Bool = true) {
        self.store = store
        if FileManager.default.fileExists(atPath: stateURL.path) {
            do {
                state = try JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL))
                // Earlier builds persisted success even for failed subscription results.
                if state.account == nil {
                    state.subscribed = false
                    state.zoneReady = false
                }
            } catch {
                status = .off("Could not read the sync destination. Export a backup before resetting the app.")
                return
            }
        } else {
            state.enqueue(store.items)
            saveState()
        }

        store.onLocalChange = { [weak self] change in self?.record(change) }
        guard enableCloud else { return }
        guard Self.hasCloudKitEntitlement() else {
            status = .off("iCloud isn't set up for this build. Add the iCloud capability (CloudKit, container \(Self.containerID)) in Xcode › Signing & Capabilities.")
            return
        }
        container = CKContainer(identifier: Self.containerID)

        NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { [weak self] _ in Task { @MainActor in self?.syncNow() } }
            .store(in: &observers)
        // Fallback in case pushes aren't delivered.
        timer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                if self.foreground && !self.running { self.syncNow() }
            }
        }
        syncNow()
    }

    func phaseChanged(_ phase: ScenePhase) {
        foreground = phase == .active
        if foreground || (phase == .background && (!state.pending.isEmpty || !state.pendingDeletes.isEmpty)) {
            syncNow()
        }
    }

    /// Queues a local edit and uploads it shortly (edits often come in bursts).
    private func record(_ change: InventoryStore.LocalChange) {
        switch change {
        case .saved(let id, let photoChanged):
            // Test objects stay on this device.
            if let item = store.items.first(where: { $0.id == id }), Taxonomy.isTest(item.classification) {
                return
            }
            state.pending.insert(id)
            if photoChanged { state.pendingPhotos.insert(id) }
            state.pendingDeletes.remove(id)
        case .imported(let items):
            state.enqueue(items)
        case .updated(let ids):
            state.pending.formUnion(ids)
        case .deleted(let id):
            state.pending.remove(id)
            state.pendingPhotos.remove(id)
            state.pendingDeletes.insert(id)
        }
        saveState()
        guard container != nil else { return }
        pushDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in self?.syncNow() } }
        pushDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    // MARK: - Sync

    /// Pulls remote changes, then pushes local ones.
    func syncNow() {
        guard let container = container, Date() >= retryAfter else { return }
        pushDebounce?.cancel()
        if running { again = true; return }
        running = true
        status = .syncing
        let joining = requestedJoin
        requestedJoin = nil
        Task { @MainActor in
            do {
                guard try await container.accountStatus() == .available else {
                    status = .noAccount
                    if joining != nil { sharingError = "Sign in to iCloud and reopen the invitation." }
                    finishRun()
                    return
                }
                let account = try await checkedAccount(container)
                if let joining = joining {
                    try await join(joining, account: account, container: container)
                }
                try await prepare()
                try await pull()
                try await push()
                try await subscribe()
                try persist(state)
                status = .upToDate(Date())
            } catch {
                status = await handle(error)
                if joining != nil { sharingError = Self.userMessage(for: error) }
            }
            // Also after a failure: what was already saved here won't be received again.
            await announce()
            finishRun()
        }
    }

    #if os(iOS)
    private var backgroundRequests: [UUID: (UIBackgroundFetchResult) -> Void] = [:]

    func backgroundSync(_ completion: @escaping (UIBackgroundFetchResult) -> Void) {
        guard container != nil, Date() >= retryAfter else { completion(.failed); return }
        let id = UUID()
        backgroundRequests[id] = completion
        // A stalled network request must not outlive the background execution window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.backgroundRequests.removeValue(forKey: id)?(.failed)
        }
        syncNow()
    }
    #endif

    private func finishRun() {
        running = false
        if again { again = false; syncNow(); return }
        #if os(iOS)
        let result: UIBackgroundFetchResult
        if case .upToDate = status { result = .newData } else { result = .failed }
        let completions = backgroundRequests.values
        backgroundRequests.removeAll()
        completions.forEach { $0(result) }
        #endif
    }

    func checkedAccount(_ container: CKContainer) async throws -> String {
        let account = try await container.userRecordID().recordName
        guard state.account == nil || state.account == account else {
            throw SharingProblem("Sign back in to the original iCloud account to sync this inventory.")
        }
        state.account = account
        try persist(state)
        return account
    }

    func accept(_ invitation: InventoryInvitation) {
        guard container != nil else {
            sharingError = "CloudKit is unavailable in this build."
            return
        }
        requestedJoin = invitation
        syncNow()
    }

    /// Switch only between sync runs. Never replay private deletes, tokens or
    /// record change tags into another person's zone.
    private func join(_ invitation: InventoryInvitation, account: String, container: CKContainer) async throws {
        let owner = invitation.zone.ownerName
        guard invitation.zone.zoneName == "Inventory", owner != CKCurrentUserDefaultName,
              owner != account, state.sharedOwner == nil || state.sharedOwner == owner else {
            throw SharingProblem("This invitation cannot be used with the current inventory.")
        }
        if let metadata = invitation.metadata {
            guard metadata.containerIdentifier == Self.containerID,
                  metadata.share.recordID.recordName == CKRecordNameZoneWideShare,
                  metadata.participantPermission == .readWrite else {
                throw SharingProblem("Ask the owner for an editable Inventory invitation.")
            }
            if metadata.participantStatus != .accepted {
                let result = try await container.accept([metadata])
                guard let share = try result[metadata]?.get(), share.recordID.zoneID == invitation.zone else {
                    throw SharingProblem("Unable to accept this invitation. Reopen the link to retry.")
                }
            }
        }
        let shared = container.sharedCloudDatabase
        let share = try await shared.record(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: invitation.zone))
        guard (share as? CKShare)?.currentUserParticipant?.permission == .readWrite else {
            throw SharingProblem("The owner must allow editing before you can combine inventories.")
        }
        guard !isParticipant else { return }
        let next = SyncState.joining(owner: owner, account: account, items: store.items)
        try persist(next)
        state = next
    }

    private func prepare() async throws {
        guard let database = database else { return }
        if !state.zoneReady && !isParticipant {
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
            state.zoneReady = true
            saveState()
        }
    }

    private func subscribe() async throws {
        guard let database = database else { return }
        if !state.subscribed {
            let subscription = CKDatabaseSubscription(subscriptionID: isParticipant ? "inventory-shared-changes" : "inventory-changes")
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            subscription.notificationInfo = info
            _ = try await database.save(subscription)
            state.subscribed = true
            saveState()
        }
    }

    // MARK: Pull

    private func pull() async throws {
        guard let database = database else { return }
        var token = state.changeToken.flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        let notify = token != nil && state.initialPullComplete == true
        var more = true
        while more {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token, resultsLimit: 100)
            let records = try page.modificationResultsByID.values.map { try $0.get().record }
            for record in records { try receive(record, notify: notify) }
            for deletion in page.deletions {
                guard let id = UUID(uuidString: deletion.recordID.recordName) else { continue }
                try receiveDeletion(id, notify: notify)
            }
            token = page.changeToken
            state.initialPullComplete = !page.moreComing
            more = page.moreComing
            state.changeToken = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
            try persist(state)
        }
    }

    // MARK: Alerts

    /// Applies a record and notes what it changed here. Self-echoes, duplicate
    /// pushes and this device's own edits leave the item the same, so add nothing.
    func receive(_ record: CKRecord, notify: Bool) throws {
        let id = UUID(uuidString: record.recordID.recordName)
        func saved() -> InventoryItem? { store.items.first { $0.id == id } }
        let before = saved()
        try apply(record)
        if notify { notices += InventoryNotice.changes(from: before, to: saved()) }
    }

    func receiveDeletion(_ id: UUID, notify: Bool) throws {
        // The name is gone once the record is.
        let before = store.items.first { $0.id == id }
        try applyDeletion(id)
        if notify, let before = before, !Taxonomy.isTest(before.classification),
           !store.items.contains(where: { $0.id == id }) {
            notices.append(InventoryNotice(kind: .purged, name: before.name))
        }
    }

    /// The text for everything received in this run, or nil if muted or empty.
    /// Muted changes are dropped, so turning alerts on never replays them.
    func takeNotice(enabled: Bool) -> String? {
        defer { notices = [] }
        return enabled && !notices.isEmpty ? InventoryNotice.message(for: notices) : nil
    }

    private func announce() async {
        guard let body = takeNotice(enabled: UserDefaults.standard.bool(forKey: "newItemAlerts")) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Inventory"
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(request) }
        catch { sharingError = "Could not show an alert. Check notification settings." }
    }

    /// Another device deleted this record. Unsent work on an active item, or a
    /// backup import the server never saw, is kept and uploaded again. An
    /// archived copy has nothing left to protect, so it can't undo the deletion.
    func applyDeletion(_ id: UUID) throws {
        let known = state.systemFields.removeValue(forKey: id) != nil
        if state.pending.contains(id), let local = store.items.first(where: { $0.id == id }),
           !(known && local.isArchived) {
            state.pendingPhotos.insert(id)
            return
        }
        try store.applyRemoteDeletion(id)
        state.pending.remove(id)
        state.pendingPhotos.remove(id)
        state.pendingDeletes.remove(id)
    }

    /// Returns the item only when it was new to this device.
    @discardableResult
    func apply(_ record: CKRecord) throws -> InventoryItem? {
        guard record.recordType == Self.recordType,
              let id = UUID(uuidString: record.recordID.recordName),
              !state.pendingDeletes.contains(id) else { return nil }
        let existing = store.items.first(where: { $0.id == id })
        let received = try Self.item(from: record, id: id)
        var remote = try received.reconcilingOlderEdit(with: existing).checkedRemoteStock()
        let pending = state.pending.contains(id)
        if let local = existing {
            // Both label histories count, whichever edit is newer.
            let label = LabelRecord.merged(local.label, remote.label)
            let sameLock = local.stockLocked && remote.stockLocked && local.lockRevision == remote.lockRevision
            let frozen = InventoryItem.frozenAmount(local.stockAmount, remote.stockAmount)
            let keepLocal = pending && (local.modifiedAt ?? .distantPast) > (remote.modifiedAt ?? .distantPast)
            if keepLocal {
                // Keep newer pending metadata and photos, but accept a Missing,
                // Found, archive or restore the offline editor had not seen.
                var merged = local
                merged.label = label
                if sameLock { merged.stockAmount = frozen }
                if remote.lockRevision > local.lockRevision { merged.copyStock(from: remote) }
                if remote.archiveLevel > local.archiveLevel { merged.copyArchive(from: remote) }
                if merged != local { try store.applyRemote(merged, photo: nil, keepLocalPhoto: true) }
                state.systemFields[id] = Self.systemFields(of: record)
                return nil
            }
            let recount = sameLock && remote.stockAmount != frozen
            if local.lockRevision > remote.lockRevision || local.archiveLevel > remote.archiveLevel || label != remote.label || recount {
                remote.label = label
                if sameLock { remote.stockAmount = frozen }
                // A later timestamp alone is never proof of Mark Found or a restore.
                if local.lockRevision > remote.lockRevision { remote.copyStock(from: local) }
                if local.archiveLevel > remote.archiveLevel { remote.copyArchive(from: local) }
                try store.applyRemote(remote, photo: (record["photo"] as? CKAsset)?.fileURL)
                state.systemFields[id] = Self.systemFields(of: record)
                state.pendingPhotos.remove(id)
                // Repair a stale server snapshot once. Its matching echo clears pending.
                state.pending.insert(id)
                return nil
            }
        }
        try store.applyRemote(remote, photo: (record["photo"] as? CKAsset)?.fileURL)
        state.systemFields[id] = Self.systemFields(of: record)
        state.pending.remove(id)
        state.pendingPhotos.remove(id)
        // Put an older app's edit right on the server too.
        if (received.status, received.stockAmount, received.stockRevision) != (remote.status, remote.stockAmount, remote.stockRevision),
           received.stockRevision != nil { state.pending.insert(id) }
        return existing == nil ? remote : nil
    }

    // MARK: Push

    private func push() async throws {
        guard let database = database else { return }
        for _ in 0..<3 {
            let pending = Array(state.pending.union(state.pendingDeletes))
            if pending.isEmpty { return }
            for start in stride(from: 0, to: pending.count, by: 100) {
                let ids = Set(pending.dropFirst(start).prefix(100))
                // Test objects never upload; drop any that were queued earlier.
                for test in store.items where ids.contains(test.id) && Taxonomy.isTest(test.classification) {
                    state.pending.remove(test.id)
                    state.pendingPhotos.remove(test.id)
                }
                let items = store.items.filter {
                    ids.contains($0.id) && state.pending.contains($0.id) && !Taxonomy.isTest($0.classification)
                }
                let saving = items.map { makeRecord(for: $0, includePhoto: state.pendingPhotos.contains($0.id)) }
                let deleting = ids.intersection(state.pendingDeletes).map {
                    CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID)
                }
                guard !saving.isEmpty || !deleting.isEmpty else { continue }
                let result = try await database.modifyRecords(saving: saving, deleting: deleting,
                                                              savePolicy: .ifServerRecordUnchanged, atomically: false)
                var failure: Error?
                for (item, record) in zip(items, saving) {
                    do {
                        guard let saved = try result.saveResults[record.recordID]?.get() else {
                            throw SharingProblem("iCloud did not confirm a save.")
                        }
                        state.systemFields[item.id] = Self.systemFields(of: saved)
                        // Don't acknowledge an edit made during this request.
                        if store.items.first(where: { $0.id == item.id }) == item {
                            state.pending.remove(item.id)
                            state.pendingPhotos.remove(item.id)
                        }
                    } catch let error as CKError where error.code == .serverRecordChanged {
                        try receive(try await database.record(for: record.recordID), notify: state.initialPullComplete == true)
                    } catch { failure = error }
                }
                for recordID in deleting {
                    guard let id = UUID(uuidString: recordID.recordName) else { continue }
                    do {
                        guard let outcome = result.deleteResults[recordID] else {
                            throw SharingProblem("iCloud did not confirm a deletion.")
                        }
                        try outcome.get()
                    } catch let error as CKError where error.code == .unknownItem {
                        // Already deleted.
                    } catch { failure = error; continue }
                    state.pendingDeletes.remove(id)
                    state.systemFields.removeValue(forKey: id)
                }
                try persist(state)
                if let failure = failure { throw failure }
            }
        }
        if !state.pending.isEmpty || !state.pendingDeletes.isEmpty {
            throw SharingProblem("Some edits are still pending. Sync again to retry.")
        }
    }

    // MARK: - Records ⇄ items

    private func makeRecord(for item: InventoryItem, includePhoto: Bool) -> CKRecord {
        let record: CKRecord
        if let data = state.systemFields[item.id],
           let coder = try? NSKeyedUnarchiver(forReadingFrom: data),
           let restored = CKRecord(coder: coder) {
            coder.finishDecoding()
            record = restored
        } else {
            record = CKRecord(recordType: Self.recordType,
                              recordID: CKRecord.ID(recordName: item.id.uuidString, zoneID: zoneID))
        }
        Self.fill(record, from: item)
        if includePhoto {
            let file = store.imageURL(for: item.id)
            record["photo"] = item.hasImage && FileManager.default.fileExists(atPath: file.path)
                ? CKAsset(fileURL: file) : nil
        }
        return record
    }

    static func fill(_ record: CKRecord, from item: InventoryItem) {
        record["name"] = item.name
        record["loggingDate"] = item.loggingDate
        record["manufacturer"] = item.manufacturer
        record["averageWorth"] = item.averageWorth
        record["stockAmount"] = item.stockAmount
        record["details"] = item.details
        record["barcode"] = item.barcode
        record["codeType"] = item.codeType
        record["classification"] = item.classification
        record["attributes"] = item.attributes.flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
        record["modifiedAt"] = item.modifiedAt ?? Date()
        record["status"] = item.status
        if let revision = item.stockRevision { record["stockRevision"] = revision }
        if let label = item.label {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            record["labelState"] = (try? encoder.encode(label)).flatMap { String(data: $0, encoding: .utf8) }
        }
        // Never cleared once set (see Worth), so nil only means an older record.
        if let currency = item.currency { record["currency"] = currency }
        if let state = item.worthState { record["worthState"] = state }
        if let origin = item.codeOrigin { record["codeOrigin"] = origin }
        // Written only once an item has been archived. The revision is always
        // explicit, so a restore never depends on the date being cleared.
        if let revision = item.archiveRevision {
            record["archiveRevision"] = revision
            record["archivedAt"] = item.archivedAt
        }
    }

    private static func item(from record: CKRecord, id: UUID) throws -> InventoryItem {
        func integer(_ field: String) throws -> Int? {
            guard let raw = record[field] else { return nil }
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = Int(exactly: number) else { throw StockProblem.invalid }
            return count
        }
        var item = InventoryItem()
        item.id = id
        item.name = record["name"] as? String ?? ""
        item.loggingDate = record["loggingDate"] as? Date ?? Date()
        item.manufacturer = record["manufacturer"] as? String ?? ""
        item.averageWorth = record["averageWorth"] as? Double
        item.currency = record["currency"] as? String
        item.worthState = record["worthState"] as? String
        item.codeOrigin = record["codeOrigin"] as? String
        item.stockAmount = try integer("stockAmount")
        item.stockRevision = try integer("stockRevision")
        item.details = record["details"] as? String ?? ""
        item.barcode = record["barcode"] as? String
        item.codeType = record["codeType"] as? String
        item.classification = record["classification"] as? String
        item.attributes = (record["attributes"] as? String)
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        item.modifiedAt = record["modifiedAt"] as? Date
        item.label = (record["labelState"] as? String)
            .flatMap { try? JSONDecoder().decode(LabelRecord.self, from: Data($0.utf8)) }
        // The revision decides. A missing date must not bring an item back.
        if let revision = try integer("archiveRevision"), revision > 0 {
            item.archiveRevision = revision
            if revision % 2 == 1 {
                item.archivedAt = record["archivedAt"] as? Date ?? item.modifiedAt ?? Date()
            }
        }
        item.status = record["status"] as? String
        item.hasImage = record["photo"] != nil
        return item
    }

    private static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    #if DEBUG && os(macOS)
    /// Exercise every field, including optional ones, and CloudKit's system share
    /// type without touching the actual inventory or inviting anyone.
    static func schemaSample(zone: CKRecordZone.ID, photo: URL) -> CKRecord {
        let item = InventoryItem(name: "Schema sample", manufacturer: "Example", averageWorth: 1.5,
                                 stockAmount: 1, details: "Temporary", hasImage: true,
                                 barcode: "000123", codeType: "code128", classification: "other",
                                 attributes: ["location": "Sample"], modifiedAt: Date(),
                                 status: ItemStatus.missing.rawValue, stockRevision: 1,
                                 archivedAt: Date(), archiveRevision: 1, label: LabelRecord(),
                                 currency: "USD", worthState: Worth.unsetKey,
                                 codeOrigin: InventoryItem.generatedOrigin(1))
        let id = CKRecord.ID(recordName: item.id.uuidString, zoneID: zone)
        let record = CKRecord(recordType: recordType, recordID: id)
        fill(record, from: item)
        record["photo"] = CKAsset(fileURL: photo)
        return record
    }

    func prepareDevelopmentSchema() async throws {
        guard let database = container?.privateCloudDatabase else {
            throw SharingProblem("Run a signed Debug build with CloudKit enabled.")
        }
        let zone = CKRecordZone(zoneName: "InventorySchema-\(UUID().uuidString)")
        let photo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Temporary schema asset".utf8).write(to: photo)
        defer { try? FileManager.default.removeItem(at: photo) }

        _ = try await database.save(zone)
        do {
            _ = try await database.save(Self.schemaSample(zone: zone.zoneID, photo: photo))
            let share = CKShare(recordZoneID: zone.zoneID)
            share.publicPermission = .none
            share[CKShare.SystemFieldKey.title] = "Inventory"
            _ = try await database.save(share)
        } catch {
            _ = try? await database.deleteRecordZone(withID: zone.zoneID)
            throw error
        }
        _ = try await database.deleteRecordZone(withID: zone.zoneID)
    }
    #endif

    // MARK: - Errors

    nonisolated static func userMessage(for error: Error) -> String {
        let message = error.localizedDescription
        guard message.localizedCaseInsensitiveContains("production schema") else { return message }
        return "The app developer needs to deploy the Item and cloudkit.share record types in CloudKit. Your items remain on this device. Try Sync Now after deployment."
    }


    private func handle(_ error: Error) async -> Status {
        let message = Self.userMessage(for: error)
        guard message == error.localizedDescription, let ckError = error as? CKError else { return .failed(message) }
        switch ckError.code {
        case .notAuthenticated:
            return .noAccount
        case .zoneNotFound, .userDeletedZone:
            if isParticipant {
                return .failed("Shared inventory unavailable. Ask the owner to check access. Your local items are still available.")
            }
            // The zone was removed (e.g. iCloud data reset): start over and re-upload.
            state.zoneReady = false
            state.changeToken = nil
            state.systemFields = [:]
            state.pending = Set(store.items.map(\.id))
            state.pendingPhotos = Set(store.items.filter(\.hasImage).map(\.id))
            saveState()
            return .failed("Inventory zone unavailable. Sync again to recreate it.")
        case .changeTokenExpired:
            state.changeToken = nil
            saveState()
            again = true
            return .syncing
        case .networkUnavailable, .networkFailure:
            return .failed("Offline — changes will sync when you're back online.")
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            let wait = max(1, ckError.retryAfterSeconds ?? 30)
            retryAfter = Date().addingTimeInterval(wait)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.syncNow() }
            return .failed("iCloud is busy; retrying in \(Int(wait)) s.")
        case .quotaExceeded:
            return .failed("Your iCloud storage is full.")
        case .permissionFailure:
            return .failed("Check your iCloud access and editing permissions. \(ckError.localizedDescription)")
        case .missingEntitlement, .badContainer:
            return .off("iCloud container isn't set up for this app: \(ckError.localizedDescription)")
        default:
            return .failed(ckError.localizedDescription)
        }
    }

    // MARK: - Entitlement check

    /// True if this build is signed with the iCloud (CloudKit) entitlement.
    /// CloudKit throws an uncatchable exception without it, so check first. The
    /// signature (which holds the entitlements) is embedded in the executable.
    nonisolated static func hasCloudKitEntitlement() -> Bool {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        // Built at run time so the key itself never appears in the binary as a literal.
        let key = ["com", "apple", "developer", "icloud-services"].joined(separator: ".")
        return data.range(of: Data(key.utf8)) != nil
    }
}

extension CloudSync.SyncState {
    mutating func enqueue(_ items: [InventoryItem]) {
        // Test objects stay on this device.
        let items = items.filter { !Taxonomy.isTest($0.classification) }
        let ids = items.map(\.id)
        pending.formUnion(ids)
        pendingPhotos.formUnion(items.filter(\.hasImage).map(\.id))
        pendingDeletes.subtract(ids)
    }

    static func joining(owner: String, account: String, items: [InventoryItem]) -> Self {
        var next = Self(account: account, sharedOwner: owner)
        next.enqueue(items)
        return next
    }
}

/// One change another device made, worked out from the saved item before and
/// after. Steps that happened and reversed between syncs are not reported.
struct InventoryNotice: Equatable {
    enum Kind: CaseIterable {
        case unlabeled, missing, outOfStock, found, restocked, added, archived, restored, purged
    }
    let kind: Kind
    let name: String

    static func changes(from before: InventoryItem?, to after: InventoryItem?) -> [InventoryNotice] {
        guard let after = after, !Taxonomy.isTest(after.classification) else { return [] }
        var kinds = [Kind]()
        if let before = before {
            if after.isArchived {
                // An archived item has no stock or label news.
                if !before.isArchived { kinds = [.archived] }
            } else {
                if before.isArchived { kinds.append(.restored) }
                switch (before.itemStatus, after.itemStatus) {
                case (.missing, .missing), (.outOfStock, .outOfStock): break
                case (_, .missing): kinds.append(.missing)
                case (.missing, _) where after.status == nil || after.itemStatus == .outOfStock:
                    kinds.append(.found)   // alone, even when the count is zero
                case (_, .outOfStock): kinds.append(.outOfStock)
                case (.outOfStock, nil) where after.status == nil && (after.stockAmount ?? 0) > 0:
                    kinds.append(.restocked)
                default: break
                }
                // A report this device hasn't seen, still waiting for a new label.
                let known = Set(before.label?.events ?? [])
                if after.labelWarning, after.label?.events.contains(where: { $0.action == "unlabeled" && !known.contains($0) }) == true {
                    kinds.append(.unlabeled)
                }
            }
        } else if !after.isArchived {
            kinds = [.added]
        }
        return kinds.map { InventoryNotice(kind: $0, name: after.name) }
    }

    /// One line per kind of change, the most urgent first.
    static func message(for notices: [InventoryNotice]) -> String {
        Kind.allCases.compactMap { kind in
            let matches = notices.filter { $0.kind == kind }
            guard let first = matches.first else { return nil }
            let one = matches.count == 1
            let who = one ? (first.name.isEmpty ? "An item" : first.name) : "\(matches.count) items"
            let was = one ? "was" : "were", has = one ? "is" : "are"
            switch kind {
            case .unlabeled:
                return "\(who) \(one ? "has" : "have") no label. Print \(one ? "a replacement so it isn't" : "replacements so they aren't") misplaced, damaged or lost."
            case .missing: return "\(who) \(has) missing."
            case .outOfStock: return "\(who) \(has) out of stock."
            case .found: return "\(who) \(was) found."
            case .restocked: return "\(who) \(was) restocked."
            case .added: return "\(who) \(was) added."
            case .archived: return "\(who) \(was) moved to the Archive."
            case .restored: return "\(who) \(was) restored from the Archive."
            case .purged: return "\(who) \(was) permanently deleted."
            }
        }.joined(separator: "\n")
    }
}
