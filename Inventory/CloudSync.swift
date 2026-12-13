import CloudKit
import Combine
import SwiftUI

/// Syncs the inventory through the user's private iCloud database (CloudKit).
///
/// * Each item is an "Item" record (record name = the item's UUID) in a custom
///   "Inventory" zone; its photo is a CKAsset. Fields: see `fill(_:from:)`.
/// * Local edits are queued (`pending`) and uploaded; only changed photos upload.
/// * Remote changes are fetched incrementally with a zone change token.
/// * Conflicts: the most recently modified version wins (`modifiedAt`).
/// * Triggers: launch, app becoming active, CloudKit silent pushes, and a timer.
///
/// Requires the iCloud capability with CloudKit and the container below. Without
/// it (e.g. unsigned builds) sync stays off and the app works locally.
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
    private var container: CKContainer?
    private var database: CKDatabase? { container?.privateCloudDatabase }
    private let zoneID = CKRecordZone.ID(zoneName: "Inventory", ownerName: CKCurrentUserDefaultName)
    private static let recordType = "Item"

    private var state = SyncState()
    private var running = false
    private var again = false
    private var timer: Timer?
    private var pushDebounce: DispatchWorkItem?
    private var observers: [AnyCancellable] = []

    // MARK: - Persistent sync state

    private struct SyncState: Codable {
        var changeToken: Data?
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

    private var stateURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Inventory/CloudSyncState.json")
    }

    private func saveState() {
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
    }

    // MARK: - Setup

    init(store: InventoryStore) {
        self.store = store
        let firstRun = !FileManager.default.fileExists(atPath: stateURL.path)
        if let data = try? Data(contentsOf: stateURL), let saved = try? JSONDecoder().decode(SyncState.self, from: data) {
            state = saved
        }
        if firstRun {
            // Upload everything this device already has; other devices merge in.
            state.pending = Set(store.items.map(\.id))
            state.pendingPhotos = Set(store.items.filter(\.hasImage).map(\.id))
            saveState()
        }

        store.onLocalChange = { [weak self] change in
            Task { @MainActor in self?.record(change) }
        }

        guard Self.hasCloudKitEntitlement() else {
            status = .off("iCloud isn't set up for this build. Add the iCloud capability (CloudKit, container \(Self.containerID)) in Xcode › Signing & Capabilities.")
            return
        }
        container = CKContainer(identifier: Self.containerID)

        NotificationCenter.default.publisher(for: .cloudKitChanged)
            .sink { [weak self] _ in Task { @MainActor in self?.syncNow() } }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { [weak self] _ in Task { @MainActor in self?.syncNow() } }
            .store(in: &observers)
        // Fallback in case pushes aren't delivered.
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in self.syncNow() }
        }
        syncNow()
    }

    /// Queues a local edit and uploads it shortly (edits often come in bursts).
    private func record(_ change: InventoryStore.LocalChange) {
        switch change {
        case .saved(let id, let photoChanged):
            state.pending.insert(id)
            if photoChanged { state.pendingPhotos.insert(id) }
            state.pendingDeletes.remove(id)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    // MARK: - Sync

    /// Pulls remote changes, then pushes local ones.
    func syncNow() {
        guard container != nil else { return }
        if running { again = true; return }
        running = true
        status = .syncing
        Task { @MainActor in
            do {
                if try await container!.accountStatus() == .available {
                    try await prepare()
                    try await pull()
                    try await push()
                    status = .upToDate(Date())
                } else {
                    status = .noAccount
                }
            } catch {
                status = await handle(error)
            }
            finishRun()
        }
    }

    private func finishRun() {
        running = false
        if again { again = false; syncNow() }
    }

    /// Creates the zone and the change subscription once.
    private func prepare() async throws {
        guard let database = database else { return }
        if !state.zoneReady {
            _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            state.zoneReady = true
            saveState()
        }
        if !state.subscribed {
            let subscription = CKDatabaseSubscription(subscriptionID: "inventory-changes")
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true   // silent push
            subscription.notificationInfo = info
            _ = try await database.modifySubscriptions(saving: [subscription], deleting: [])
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
        var moreComing = true
        while moreComing {
            let result = try await fetchChanges(database, since: token)
            apply(result.changed, deleted: result.deleted)
            token = result.token
            moreComing = result.moreComing
            state.changeToken = token.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
            saveState()
        }
    }

    private struct FetchResult {
        var changed: [CKRecord] = []
        var deleted: [CKRecord.ID] = []
        var token: CKServerChangeToken?
        var moreComing = false
    }

    private nonisolated func fetchChanges(_ database: CKDatabase, since token: CKServerChangeToken?) async throws -> FetchResult {
        let zoneID = CKRecordZone.ID(zoneName: "Inventory", ownerName: CKCurrentUserDefaultName)
        return try await withCheckedThrowingContinuation { continuation in
            var result = FetchResult()
            let config = CKFetchRecordZoneChangesOperation.ZoneConfiguration(previousServerChangeToken: token)
            let operation = CKFetchRecordZoneChangesOperation(recordZoneIDs: [zoneID],
                                                              configurationsByRecordZoneID: [zoneID: config])
            operation.recordWasChangedBlock = { _, recordResult in
                if case .success(let record) = recordResult { result.changed.append(record) }
            }
            operation.recordWithIDWasDeletedBlock = { id, _ in result.deleted.append(id) }
            operation.recordZoneChangeTokensUpdatedBlock = { _, newToken, _ in result.token = newToken }
            operation.recordZoneFetchResultBlock = { _, zoneResult in
                if case .success(let info) = zoneResult {
                    result.token = info.serverChangeToken
                    result.moreComing = info.moreComing
                }
            }
            operation.fetchRecordZoneChangesResultBlock = { outcome in
                switch outcome {
                case .success: continuation.resume(returning: result)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
            operation.qualityOfService = .userInitiated
            database.add(operation)
        }
    }

    /// Applies remote changes, keeping local edits that are newer.
    private func apply(_ records: [CKRecord], deleted: [CKRecord.ID]) {
        for record in records {
            guard let id = UUID(uuidString: record.recordID.recordName) else { continue }
            state.systemFields[id] = Self.systemFields(of: record)
            let remote = Self.item(from: record, id: id)
            if state.pending.contains(id),
               let local = store.items.first(where: { $0.id == id }),
               (local.modifiedAt ?? .distantPast) > (remote.modifiedAt ?? .distantPast) {
                continue   // our newer edit will be uploaded
            }
            state.pending.remove(id)
            state.pendingPhotos.remove(id)
            let photo: URL?? = (record["photo"] as? CKAsset)?.fileURL.map { .some($0) } ?? .some(nil)
            store.applyRemote(remote, photo: photo)
        }
        for recordID in deleted {
            guard let id = UUID(uuidString: recordID.recordName) else { continue }
            state.systemFields.removeValue(forKey: id)
            state.pending.remove(id)
            state.pendingPhotos.remove(id)
            store.applyRemoteDeletion(id)
        }
        saveState()
    }

    // MARK: Push

    private func push() async throws {
        guard let database = database else { return }
        // A couple of rounds: conflicts are resolved and retried in the next round.
        for _ in 0..<3 {
            let saving = state.pending.compactMap { id -> CKRecord? in
                guard let item = store.items.first(where: { $0.id == id }) else {
                    state.pending.remove(id)
                    return nil
                }
                return makeRecord(for: item, includePhoto: state.pendingPhotos.contains(id))
            }
            let deleting = state.pendingDeletes.map { CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID) }
            guard !saving.isEmpty || !deleting.isEmpty else { return }

            // CloudKit takes up to 400 records per request.
            var conflicts = false
            for start in stride(from: 0, to: max(saving.count, deleting.count), by: 200) {
                let saveChunk = Array(saving.dropFirst(start).prefix(200))
                let deleteChunk = Array(deleting.dropFirst(start).prefix(200))
                conflicts = try await modify(database, saving: saveChunk, deleting: deleteChunk) || conflicts
            }
            saveState()
            if !conflicts { return }
        }
    }

    /// Uploads one batch. Returns true if some records hit a conflict and need another round.
    private func modify(_ database: CKDatabase, saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> Bool {
        let outcome = try await runModify(database, saving: saving, deleting: deleting)
        var conflicts = false
        for record in outcome.saved {
            guard let id = UUID(uuidString: record.recordID.recordName) else { continue }
            state.systemFields[id] = Self.systemFields(of: record)
            state.pending.remove(id)
            state.pendingPhotos.remove(id)
        }
        for (recordID, error) in outcome.failedSaves {
            guard let id = UUID(uuidString: recordID.recordName) else { continue }
            if resolveConflict(error, id: id) { conflicts = true }
        }
        for recordID in outcome.deleted {
            guard let id = UUID(uuidString: recordID.recordName) else { continue }
            state.pendingDeletes.remove(id)
            state.systemFields.removeValue(forKey: id)
        }
        return conflicts
    }

    private struct ModifyOutcome {
        var saved: [CKRecord] = []
        var failedSaves: [(CKRecord.ID, Error)] = []
        var deleted: [CKRecord.ID] = []
    }

    /// Runs the operation, collecting every per-record result before returning.
    /// (The callbacks arrive one after another on the operation's queue.)
    private nonisolated func runModify(_ database: CKDatabase, saving: [CKRecord],
                                       deleting: [CKRecord.ID]) async throws -> ModifyOutcome {
        try await withCheckedThrowingContinuation { continuation in
            var outcome = ModifyOutcome()
            let operation = CKModifyRecordsOperation(recordsToSave: saving, recordIDsToDelete: deleting)
            operation.savePolicy = .changedKeys
            operation.isAtomic = false
            operation.perRecordSaveBlock = { recordID, result in
                switch result {
                case .success(let record): outcome.saved.append(record)
                case .failure(let error): outcome.failedSaves.append((recordID, error))
                }
            }
            operation.perRecordDeleteBlock = { recordID, result in
                // Already gone counts as deleted.
                if case .failure(let error) = result, (error as? CKError)?.code != .unknownItem { return }
                outcome.deleted.append(recordID)
            }
            operation.modifyRecordsResultBlock = { result in
                switch result {
                case .success:
                    continuation.resume(returning: outcome)
                case .failure(let error):
                    // Per-record failures were collected above.
                    if (error as? CKError)?.code == .partialFailure {
                        continuation.resume(returning: outcome)
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
            operation.qualityOfService = .userInitiated
            database.add(operation)
        }
    }

    /// A save conflict: the newer version wins. Returns true to retry the upload.
    private func resolveConflict(_ error: Error, id: UUID) -> Bool {
        guard let ckError = error as? CKError, ckError.code == .serverRecordChanged,
              let server = ckError.serverRecord else { return false }
        state.systemFields[id] = Self.systemFields(of: server)
        let remote = Self.item(from: server, id: id)
        let local = store.items.first { $0.id == id }
        if let local = local, (local.modifiedAt ?? .distantPast) > (remote.modifiedAt ?? .distantPast) {
            return true   // ours is newer: retry on top of the server's version
        }
        state.pending.remove(id)
        state.pendingPhotos.remove(id)
        let photo: URL?? = (server["photo"] as? CKAsset)?.fileURL.map { .some($0) } ?? .some(nil)
        store.applyRemote(remote, photo: photo)
        return false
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

    private static func fill(_ record: CKRecord, from item: InventoryItem) {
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
    }

    private static func item(from record: CKRecord, id: UUID) -> InventoryItem {
        var item = InventoryItem()
        item.id = id
        item.name = record["name"] as? String ?? ""
        item.loggingDate = record["loggingDate"] as? Date ?? Date()
        item.manufacturer = record["manufacturer"] as? String ?? ""
        item.averageWorth = record["averageWorth"] as? Double
        item.stockAmount = (record["stockAmount"] as? NSNumber)?.intValue
        item.details = record["details"] as? String ?? ""
        item.barcode = record["barcode"] as? String
        item.codeType = record["codeType"] as? String
        item.classification = record["classification"] as? String
        item.attributes = (record["attributes"] as? String)
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        item.modifiedAt = record["modifiedAt"] as? Date
        item.hasImage = record["photo"] != nil
        return item
    }

    private static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    // MARK: - Errors

    private func handle(_ error: Error) async -> Status {
        guard let ckError = error as? CKError else { return .failed(error.localizedDescription) }
        switch ckError.code {
        case .notAuthenticated:
            return .noAccount
        case .zoneNotFound, .userDeletedZone:
            // The zone was removed (e.g. iCloud data reset): start over and re-upload.
            state.zoneReady = false
            state.changeToken = nil
            state.systemFields = [:]
            state.pending = Set(store.items.map(\.id))
            state.pendingPhotos = Set(store.items.filter(\.hasImage).map(\.id))
            saveState()
            again = true
            return .syncing
        case .changeTokenExpired:
            state.changeToken = nil
            saveState()
            again = true
            return .syncing
        case .networkUnavailable, .networkFailure:
            return .failed("Offline — changes will sync when you're back online.")
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            let wait = ckError.retryAfterSeconds ?? 30
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.syncNow() }
            return .failed("iCloud is busy; retrying in \(Int(wait)) s.")
        case .quotaExceeded:
            return .failed("Your iCloud storage is full.")
        case .missingEntitlement, .badContainer, .permissionFailure:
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

extension Notification.Name {
    /// Posted when a CloudKit push says something changed.
    static let cloudKitChanged = Notification.Name("cloudKitChanged")
}

/// The sync state for the toolbar.
struct CloudStatusButton: View {
    @ObservedObject var sync: CloudSync

    var body: some View {
        Button { sync.syncNow() } label: {
            Image(systemName: symbol)
                .foregroundColor(color)
        }
        .help(text)
    }

    private var symbol: String {
        switch sync.status {
        case .off: return "icloud.slash"
        case .noAccount: return "person.crop.circle.badge.exclamationmark"
        case .syncing: return "arrow.triangle.2.circlepath.icloud"
        case .upToDate: return "checkmark.icloud"
        case .failed: return "exclamationmark.icloud"
        }
    }

    private var color: Color {
        switch sync.status {
        case .upToDate: return .primary
        case .syncing: return .accentColor
        case .failed, .noAccount: return .orange
        case .off: return .secondary
        }
    }

    private var text: String {
        switch sync.status {
        case .off(let reason): return "iCloud sync is off. \(reason)"
        case .noAccount: return "Sign in to iCloud to sync your inventory."
        case .syncing: return "Syncing with iCloud…"
        case .upToDate(let date):
            return "Synced with iCloud at \(date.formatted(date: .omitted, time: .shortened)). Click to sync now."
        case .failed(let reason): return "iCloud sync problem: \(reason) Click to retry."
        }
    }
}
